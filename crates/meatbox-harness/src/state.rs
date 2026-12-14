use crate::{
    digest, invalid, random_id, AckEligibility, DeliveryDisposition, DeliveryReceipt,
    HarnessAdapter, ReconcileResolution, RouteRecord, SendError, UncertainAttempt, WakeEnvelope,
};
use meatbox_core::{
    AccountId, AttemptId, ConsumerId, ConversationId, DeliveryState, EventAcknowledgement,
    EventEnvelope, EventId, RequestId, Transport,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Error, ErrorKind, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const ROUTES: &str = "routes.json";
const T3_WEBHOOKS: &str = "t3-webhooks.json";

pub struct AccountStore {
    root: PathBuf,
    dir: PathBuf,
    account: AccountId,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RouteTable {
    routes: Vec<RouteRecord>,
    handoffs: Vec<PendingHandoff>,
}

impl RouteTable {
    fn handoff_pending(&self, conversation: &ConversationId) -> bool {
        self.handoffs
            .iter()
            .any(|h| &h.current.conversation_id == conversation)
    }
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

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Handled {
    event_id: EventId,
    owner_consumer_id: ConsumerId,
    attempt_id: AttemptId,
    completed: bool,
}

impl Handled {
    fn records(&self, event: &EventEnvelope) -> bool {
        self.event_id == event.event_id && self.owner_consumer_id == event.owner_consumer_id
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

fn lock(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(path)?;
    file.lock()?;
    Ok(file)
}

fn uncertain(attempt_id: &AttemptId, cause: Option<io::Error>) -> Error {
    Error::other(UncertainAttempt {
        attempt_id: attempt_id.clone(),
        cause,
    })
}

impl AccountStore {
    pub fn open(state_dir: &Path, account: AccountId) -> io::Result<Self> {
        let dir = state_dir.join("accounts").join(digest(account.as_str()));
        fs::create_dir_all(dir.join("conversations"))?;
        Ok(Self {
            root: state_dir.to_owned(),
            dir,
            account,
        })
    }

    fn lock(&self) -> io::Result<File> {
        lock(&self.dir.join("state.lock"))
    }

    fn conversation_file(&self, conversation: &ConversationId, extension: &str) -> PathBuf {
        self.dir
            .join("conversations")
            .join(format!("{}.{extension}", digest(conversation.as_str())))
    }

    fn lock_conversation(&self, conversation: &ConversationId) -> io::Result<File> {
        lock(&self.conversation_file(conversation, "lock"))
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

    fn bind_t3_webhook(&self, record: &RouteRecord) -> io::Result<()> {
        let (Transport::T3Thread, Some(url), Some(link)) = (
            record.route.transport,
            record.webhook()?,
            &record.route.verified_conversation_link,
        ) else {
            return Ok(());
        };
        let _lock = lock(&self.root.join("t3-webhooks.lock"))?;
        let path = self.root.join(T3_WEBHOOKS);
        let mut bindings: BTreeMap<String, String> = match read(&path)? {
            Some(bytes) => serde_json::from_slice(&bytes)?,
            None => BTreeMap::new(),
        };
        match bindings.get(url.as_str()) {
            Some(bound) if bound == link => Ok(()),
            Some(_) => Err(Error::new(
                ErrorKind::AlreadyExists,
                "webhook is bound to another T3 thread",
            )),
            None => {
                bindings.insert(url.into(), link.clone());
                replace(&path, &serde_json::to_vec(&bindings)?)
            }
        }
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
        self.bind_t3_webhook(record)?;
        table.routes.push(record.clone());
        self.save_table(&table)
    }

    /// The route change and its pending handoff are saved together. Retarget the previous
    /// owner's pending events, then call `complete_handoff` before the next handoff of the
    /// same conversation.
    pub fn handoff(
        &self,
        previous: &RouteRecord,
        mut next: RouteRecord,
    ) -> io::Result<PendingHandoff> {
        self.validate(&next)?;
        if previous.conversation_id != next.conversation_id {
            return Err(invalid("conversation mismatch"));
        }
        let _conversation = self.lock_conversation(&next.conversation_id)?;
        let _lock = self.lock()?;
        let mut table = self.table()?;
        if table.handoff_pending(&next.conversation_id) {
            return Err(Error::new(
                ErrorKind::ResourceBusy,
                "complete the pending handoff first",
            ));
        }
        let index = table
            .routes
            .iter()
            .position(|r| r == previous)
            .ok_or_else(|| invalid("stale route"))?;
        self.bind_t3_webhook(&next)?;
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

    fn handled(&self, conversation: &ConversationId) -> io::Result<Vec<Handled>> {
        let bytes = read(&self.conversation_file(conversation, "jsonl"))?.unwrap_or_default();
        Ok(serde_json::Deserializer::from_slice(&bytes)
            .into_iter()
            .collect::<Result<_, _>>()?)
    }

    fn save_handled(&self, conversation: &ConversationId, log: &[Handled]) -> io::Result<()> {
        let mut bytes = Vec::new();
        for row in log {
            serde_json::to_writer(&mut bytes, row)?;
            bytes.push(b'\n');
        }
        replace(&self.conversation_file(conversation, "jsonl"), &bytes)
    }

    /// Sends the wake at most once per conversation, event and owner. The attempt is durable
    /// before `send` runs, and a handoff of the same conversation waits until the send
    /// finishes. A crash during the send or a `SendError::Uncertain` blocks automatic replay
    /// until `reconcile_interrupted` resolves the `UncertainAttempt` this method reports.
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
        let conversation = &record.conversation_id;
        let _lock = self.lock_conversation(conversation)?;
        if self.route(conversation)?.as_ref() != Some(record) {
            return Err(invalid("stale route"));
        }
        let mut log = self.handled(conversation)?;
        let disposition = match log.iter().find(|row| row.records(event)) {
            Some(row) if row.completed => DeliveryDisposition::Duplicate,
            Some(row) => return Err(uncertain(&row.attempt_id, None)),
            None => {
                let attempt_id: AttemptId = random_id()?.parse().unwrap();
                log.push(Handled {
                    event_id: event.event_id.clone(),
                    owner_consumer_id: event.owner_consumer_id.clone(),
                    attempt_id: attempt_id.clone(),
                    completed: false,
                });
                self.save_handled(conversation, &log)?;
                match send(&wake) {
                    Ok(()) => log.last_mut().unwrap().completed = true,
                    Err(SendError::PreSend(e)) => {
                        log.pop();
                        self.save_handled(conversation, &log)?;
                        return Err(e);
                    }
                    Err(SendError::Uncertain(e)) => return Err(uncertain(&attempt_id, Some(e))),
                }
                self.save_handled(conversation, &log)?;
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
        attempt: &AttemptId,
        resolution: ReconcileResolution,
    ) -> io::Result<()> {
        self.validate(record)?;
        adapter.validate_consumer_ownership(record, event)?;
        let conversation = &record.conversation_id;
        let _lock = self.lock_conversation(conversation)?;
        let mut log = self.handled(conversation)?;
        let index = log
            .iter()
            .position(|row| !row.completed && row.records(event) && &row.attempt_id == attempt)
            .ok_or_else(|| invalid("no uncertain delivery for this attempt"))?;
        match resolution {
            ReconcileResolution::ConfirmedNotDelivered => {
                log.remove(index);
            }
            ReconcileResolution::ConfirmedDelivered => log[index].completed = true,
        }
        self.save_handled(conversation, &log)
    }

    /// Applies the receipt's acknowledgement to `event` only while the receipt's owner still
    /// holds the current route and no handoff of the conversation is pending.
    pub fn acknowledge(
        &self,
        receipt: &DeliveryReceipt,
        event: &mut EventEnvelope,
    ) -> io::Result<AckEligibility> {
        let ack = &receipt.acknowledgement;
        if receipt.account != self.account || event.owner_consumer_id != ack.owner_consumer_id {
            return Ok(AckEligibility::StaleOwner);
        }
        let _lock = self.lock_conversation(&ack.conversation_id)?;
        let table = self.table()?;
        let owns_route = table.routes.iter().any(|r| {
            r.conversation_id == ack.conversation_id
                && r.route_version() == receipt.version
                && r.route.owner_consumer_id == ack.owner_consumer_id
        });
        if !owns_route || table.handoff_pending(&ack.conversation_id) {
            return Ok(AckEligibility::StaleOwner);
        }
        event
            .acknowledge(ack)
            .map_err(|_| invalid("receipt does not match the event"))?;
        Ok(AckEligibility::Eligible(ack.clone()))
    }
}
