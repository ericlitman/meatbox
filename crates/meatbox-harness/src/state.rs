use crate::{
    digest, invalid, random_id, AckEligibility, DeliveryDisposition, DeliveryReceipt,
    HarnessAdapter, ReconcileResolution, RouteRecord, SendError, WakeEnvelope,
};
use meatbox_core::{
    AccountId, AttemptId, ConsumerId, ConversationId, DeliveryState, EventAcknowledgement,
    EventEnvelope, EventId, RequestId, Transport,
};
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Error, ErrorKind, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const ROUTES: &str = "routes.json";
const HANDLED: &str = "handled-events.jsonl";

pub struct AccountStore {
    dir: PathBuf,
    account: AccountId,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RouteTable {
    routes: Vec<RouteRecord>,
    handoffs: Vec<PendingHandoff>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingHandoff {
    pub handoff_id: String,
    previous: RouteRecord,
    pub current: RouteRecord,
}

impl PendingHandoff {
    pub fn retarget(&self, event: &mut EventEnvelope) -> io::Result<()> {
        self.previous.validate_consumer_ownership(event)?;
        pending(event)?;
        event.owner_consumer_id = self.current.route.owner_consumer_id.clone();
        Ok(())
    }
}

fn pending(event: &EventEnvelope) -> io::Result<()> {
    if matches!(
        event.delivery,
        DeliveryState::Retired | DeliveryState::Acknowledged
    ) {
        return Err(invalid("event is no longer pending"));
    }
    Ok(())
}

fn thread_webhook_conflict(routes: &[RouteRecord], record: &RouteRecord) -> io::Result<()> {
    if record.route.transport != Transport::T3Thread {
        return Ok(());
    }
    let Some(url) = record.webhook()? else {
        return Ok(());
    };
    for other in routes
        .iter()
        .filter(|r| r.route.transport == Transport::T3Thread)
    {
        if other.webhook()?.as_ref() == Some(&url)
            && other.route.verified_conversation_link != record.route.verified_conversation_link
        {
            return Err(Error::new(
                ErrorKind::AlreadyExists,
                "webhook is bound to another T3 thread",
            ));
        }
    }
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Handled {
    conversation_id: ConversationId,
    event_id: EventId,
    owner_consumer_id: ConsumerId,
    completed: bool,
}

impl Handled {
    fn records(&self, event: &EventEnvelope) -> bool {
        self.conversation_id == event.conversation_id
            && self.event_id == event.event_id
            && self.owner_consumer_id == event.owner_consumer_id
    }
}

fn read(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

fn replace(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().unwrap();
    let tmp = dir.join(random_id()?);
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&tmp, path)?;
        File::open(dir)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

impl AccountStore {
    pub fn open(state_dir: &Path, account: AccountId) -> io::Result<Self> {
        let dir = state_dir.join("accounts").join(digest(account.as_str()));
        fs::create_dir_all(&dir)?;
        Ok(Self { dir, account })
    }

    pub fn new_attempt(&self) -> io::Result<AttemptId> {
        let attempts = self.dir.join("attempts");
        fs::create_dir_all(&attempts)?;
        let id = random_id()?;
        replace(&attempts.join(&id), &serde_json::to_vec(&id)?)?;
        Ok(id.parse().unwrap())
    }

    fn lock(&self) -> io::Result<File> {
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(self.dir.join("state.lock"))?;
        file.lock()?;
        Ok(file)
    }

    fn table(&self) -> io::Result<RouteTable> {
        let Some(bytes) = read(&self.dir.join(ROUTES))? else {
            return Ok(RouteTable::default());
        };
        let table = serde_json::from_slice::<RouteTable>(&bytes)?;
        for record in &table.routes {
            self.validate(record)?;
        }
        Ok(table)
    }

    fn save_table(&self, table: &RouteTable) -> io::Result<()> {
        replace(&self.dir.join(ROUTES), &serde_json::to_vec(table)?)
    }

    fn validate(&self, record: &RouteRecord) -> io::Result<()> {
        if record.account_scope != self.account {
            return Err(invalid("wrong account"));
        }
        record.validate()
    }

    pub fn route(&self, conversation: &ConversationId) -> io::Result<Option<RouteRecord>> {
        Ok(self
            .table()?
            .routes
            .into_iter()
            .find(|r| &r.conversation_id == conversation))
    }

    pub fn register(&self, record: &RouteRecord) -> io::Result<()> {
        self.validate(record)?;
        let _lock = self.lock()?;
        let mut table = self.table()?;
        if let Some(current) = table
            .routes
            .iter()
            .find(|r| r.conversation_id == record.conversation_id)
        {
            if current == record {
                return Ok(());
            }
            return Err(Error::new(ErrorKind::AlreadyExists, "handoff required"));
        }
        if record.route_version() != 1 {
            return Err(invalid("initial route revision must be one"));
        }
        thread_webhook_conflict(&table.routes, record)?;
        table.routes.push(record.clone());
        self.save_table(&table)
    }

    /// The route change and its pending handoff are saved together. Retarget the previous
    /// owner's pending events, then call `complete_handoff`.
    pub fn handoff(
        &self,
        previous: &RouteRecord,
        mut next: RouteRecord,
    ) -> io::Result<PendingHandoff> {
        self.validate(&next)?;
        if previous.conversation_id != next.conversation_id {
            return Err(invalid("conversation mismatch"));
        }
        let _lock = self.lock()?;
        let mut table = self.table()?;
        let index = table
            .routes
            .iter()
            .position(|r| r == previous)
            .ok_or_else(|| invalid("stale route"))?;
        thread_webhook_conflict(&table.routes, &next)?;
        next.route.route_revision = previous
            .route_version()
            .checked_add(1)
            .ok_or_else(|| invalid("route revision overflow"))?;
        let handoff = PendingHandoff {
            handoff_id: random_id()?,
            previous: previous.clone(),
            current: next.clone(),
        };
        table.routes[index] = next;
        table.handoffs.push(handoff.clone());
        self.save_table(&table)?;
        Ok(handoff)
    }

    pub fn pending_handoffs(&self) -> io::Result<Vec<PendingHandoff>> {
        Ok(self.table()?.handoffs)
    }

    pub fn complete_handoff(&self, handoff_id: &str) -> io::Result<()> {
        let _lock = self.lock()?;
        let mut table = self.table()?;
        table.handoffs.retain(|h| h.handoff_id != handoff_id);
        self.save_table(&table)
    }

    fn handled(&self) -> io::Result<Vec<Handled>> {
        let bytes = read(&self.dir.join(HANDLED))?.unwrap_or_default();
        Ok(serde_json::Deserializer::from_slice(&bytes)
            .into_iter()
            .collect::<Result<_, _>>()?)
    }

    fn save_handled(&self, log: &[Handled]) -> io::Result<()> {
        let mut bytes = Vec::new();
        for row in log {
            serde_json::to_writer(&mut bytes, row)?;
            bytes.push(b'\n');
        }
        replace(&self.dir.join(HANDLED), &bytes)
    }

    /// Sends the wake at most once per conversation, event and owner. The attempt is durable
    /// before `send` runs, and a handoff waits until the send finishes. A crash during the send
    /// or a `SendError::Uncertain` blocks automatic replay until `reconcile_interrupted`.
    pub fn deliver(
        &self,
        adapter: &dyn HarnessAdapter,
        record: &RouteRecord,
        request: &RequestId,
        event: &EventEnvelope,
        question: Option<&EventEnvelope>,
        send: impl FnOnce(&WakeEnvelope) -> Result<(), SendError>,
    ) -> io::Result<DeliveryReceipt> {
        pending(event)?;
        adapter.validate_consumer_ownership(record, event)?;
        let wake = adapter.format_wake(request, event, question)?;
        let _lock = self.lock()?;
        if self.route(&record.conversation_id)?.as_ref() != Some(record) {
            return Err(invalid("stale route"));
        }
        let mut log = self.handled()?;
        let disposition = match log.iter().find(|row| row.records(event)) {
            Some(row) if row.completed => DeliveryDisposition::Duplicate,
            Some(_) => return Err(Error::other("delivery outcome uncertain; reconcile it")),
            None => {
                log.push(Handled {
                    conversation_id: event.conversation_id.clone(),
                    event_id: event.event_id.clone(),
                    owner_consumer_id: event.owner_consumer_id.clone(),
                    completed: false,
                });
                self.save_handled(&log)?;
                match send(&wake) {
                    Ok(()) => log.last_mut().unwrap().completed = true,
                    Err(SendError::PreSend(e)) => {
                        log.pop();
                        self.save_handled(&log)?;
                        return Err(e);
                    }
                    Err(SendError::Uncertain(e)) => {
                        return Err(Error::other(format!("delivery outcome uncertain: {e}")))
                    }
                }
                self.save_handled(&log)?;
                DeliveryDisposition::Delivered
            }
        };
        Ok(DeliveryReceipt {
            disposition,
            account: self.account.clone(),
            version: record.route_version(),
            acknowledgement: EventAcknowledgement {
                event_id: event.event_id.clone(),
                owner_consumer_id: event.owner_consumer_id.clone(),
                conversation_id: event.conversation_id.clone(),
            },
        })
    }

    pub fn reconcile_interrupted(
        &self,
        adapter: &dyn HarnessAdapter,
        record: &RouteRecord,
        event: &EventEnvelope,
        resolution: ReconcileResolution,
    ) -> io::Result<()> {
        adapter.validate_consumer_ownership(record, event)?;
        let _lock = self.lock()?;
        let mut log = self.handled()?;
        let index = log
            .iter()
            .position(|row| !row.completed && row.records(event))
            .ok_or_else(|| invalid("no uncertain delivery"))?;
        match resolution {
            ReconcileResolution::ConfirmedNotDelivered => {
                log.remove(index);
            }
            ReconcileResolution::ConfirmedDelivered => log[index].completed = true,
        }
        self.save_handled(&log)
    }

    pub fn ack_eligibility(&self, receipt: &DeliveryReceipt) -> io::Result<AckEligibility> {
        let ack = &receipt.acknowledgement;
        if receipt.account == self.account
            && self.route(&ack.conversation_id)?.is_some_and(|r| {
                r.route_version() == receipt.version
                    && r.route.owner_consumer_id == ack.owner_consumer_id
            })
        {
            Ok(AckEligibility::Eligible(ack.clone()))
        } else {
            Ok(AckEligibility::StaleOwner)
        }
    }
}
