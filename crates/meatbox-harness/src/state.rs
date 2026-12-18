use crate::{
    digest, invalid, random_id, AckEligibility, DeliveryDisposition, DeliveryReceipt,
    HarnessAdapter, RouteRecord, WakeEnvelope,
};
use meatbox_core::{
    AccountId, ConsumerId, ConversationId, DeliveryState, EventAcknowledgement, EventEnvelope,
    EventId, RequestId, Transport,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Error, ErrorKind, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const ROUTES: &str = "routes.json";
const T3_WEBHOOKS: &str = "t3-webhooks.json";
const T3_WEBHOOKS_LOCK: &str = "t3-webhooks.lock";

#[derive(Debug, Clone, PartialEq)]
pub struct AccountEvent {
    pub account: AccountId,
    pub event: EventEnvelope,
}

pub struct AccountStore {
    root: PathBuf,
    dir: PathBuf,
    account: AccountId,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RouteTable {
    routes: Vec<RouteRecord>,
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

#[derive(PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Handled {
    event_id: EventId,
    owner_consumer_id: ConsumerId,
    route_revision: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    signal: Option<Signal>,
}

#[derive(PartialEq, Serialize, Deserialize)]
struct Signal {
    input: serde_json::Value,
    first_attempt: i64,
    delivered: Option<bool>,
}

impl Handled {
    fn new(receipt: &DeliveryReceipt) -> Self {
        Self {
            event_id: receipt.acknowledgement.event_id.clone(),
            owner_consumer_id: receipt.acknowledgement.owner_consumer_id.clone(),
            route_revision: receipt.version,
            signal: None,
        }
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

    fn owns(&self, fetched: &AccountEvent) -> io::Result<()> {
        if fetched.account != self.account {
            return Err(invalid("event account mismatch"));
        }
        Ok(())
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
        let mut table = serde_json::from_slice::<RouteTable>(&bytes)?;
        table.routes.retain(|r| {
            !(r.harness_kind == "t3"
                && r.route.transport == Transport::T3Thread
                && r.webhook_url.is_none())
        });
        for record in &mut table.routes {
            if record.harness_kind == "t3"
                && record.route.transport == Transport::T3Thread
                && record.webhook_url.is_some()
            {
                record.route.transport = Transport::Webhook;
            }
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

    /// Binds the webhook of a T3 `record` to its thread, so that a caller can claim the webhook
    /// before any server write and no other T3 thread can claim it concurrently. Fails with
    /// `AlreadyExists` when `record` would reuse a webhook that another T3 thread owns. A binding
    /// stays with its thread.
    pub fn reserve_t3_webhook(&self, record: &RouteRecord) -> io::Result<()> {
        let Some(url) = record.webhook()? else {
            return Ok(());
        };
        let _lock = lock(&self.root.join(T3_WEBHOOKS_LOCK))?;
        self.validate(record)?;
        let link = if record.harness_kind == "t3" {
            record.route.verified_conversation_link.as_ref()
        } else {
            None
        };
        let mut bindings: BTreeMap<String, String> = match read(&self.root.join(T3_WEBHOOKS))? {
            Some(bytes) => serde_json::from_slice(&bytes)?,
            None => BTreeMap::new(),
        };
        match (bindings.get(url.as_str()), link) {
            (Some(bound), Some(link)) if bound == link => Ok(()),
            (Some(_), _) => Err(Error::new(
                ErrorKind::AlreadyExists,
                "webhook is bound to a T3 thread",
            )),
            (None, Some(link)) => {
                bindings.insert(url.into(), link.clone());
                replace(
                    &self.root.join(T3_WEBHOOKS),
                    &serde_json::to_vec(&bindings)?,
                )
            }
            (None, None) => Ok(()),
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
        self.reserve_t3_webhook(record)?;
        table.routes.push(record.clone());
        self.save_table(&table)
    }

    pub fn handoff(
        &self,
        previous: &RouteRecord,
        mut next: RouteRecord,
    ) -> io::Result<RouteRecord> {
        self.validate(&next)?;
        if previous.conversation_id != next.conversation_id {
            return Err(invalid("conversation mismatch"));
        }
        let _conversation = self.lock_conversation(&next.conversation_id)?;
        let _lock = self.lock()?;
        let mut table = self.table()?;
        let index = table
            .routes
            .iter()
            .position(|r| r == previous)
            .ok_or_else(|| invalid("stale route"))?;
        self.reserve_t3_webhook(&next)?;
        next.route.route_revision = previous
            .route_version()
            .checked_add(1)
            .ok_or_else(|| invalid("route revision overflow"))?;
        table.routes[index] = next.clone();
        self.save_table(&table)?;
        Ok(next)
    }

    pub fn retarget(&self, fetched: &mut AccountEvent) -> io::Result<()> {
        self.owns(fetched)?;
        let event = &mut fetched.event;
        let _lock = self.lock_conversation(&event.conversation_id)?;
        let current = self
            .route(&event.conversation_id)?
            .ok_or_else(|| invalid("no route for this conversation"))?;
        pending(event)?;
        event.owner_consumer_id = current.route.owner_consumer_id;
        Ok(())
    }

    pub fn workflow_signal(
        &self,
        record: &RouteRecord,
        event: &EventEnvelope,
        input: serde_json::Value,
        now: i64,
        send: impl FnOnce(&serde_json::Value) -> io::Result<bool>,
    ) -> io::Result<bool> {
        self.validate(record)?;
        let cid = &record.conversation_id;
        let _lock = self.lock_conversation(cid)?;
        if self.route(cid)?.as_ref() != Some(record)
            || record.t3_workflow.is_none()
            || event.conversation_id != *cid
            || record.route.owner_consumer_id != event.owner_consumer_id
        {
            return Err(invalid("stale workflow route"));
        }
        let mut log = self.handled(cid)?;
        let index = match log.iter().position(|row| row.event_id == event.event_id) {
            Some(index) => index,
            None => {
                log.push(Handled {
                    event_id: event.event_id.clone(),
                    owner_consumer_id: event.owner_consumer_id.clone(),
                    route_revision: record.route_version(),
                    signal: Some(Signal {
                        input: input.clone(),
                        first_attempt: now,
                        delivered: None,
                    }),
                });
                self.save_handled(cid, &log)?;
                log.len() - 1
            }
        };
        let row = &mut log[index];
        if row.route_revision != record.route_version()
            || row.owner_consumer_id != event.owner_consumer_id
        {
            return Err(invalid("workflow route changed"));
        }
        let signal = row
            .signal
            .as_mut()
            .ok_or_else(|| invalid("missing signal attempt"))?;
        if signal.input != input {
            return Err(invalid("signal changed"));
        }
        if let Some(delivered) = signal.delivered {
            return Ok(delivered);
        }
        if now < signal.first_attempt || now.saturating_sub(signal.first_attempt) >= 7 * 86400 {
            return Err(invalid("reconcile signal outside T3 retention"));
        }
        let delivered = send(&signal.input)?;
        signal.delivered = Some(delivered);
        self.save_handled(cid, &log)?;
        Ok(delivered)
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

    /// Sends the wake on every call until `acknowledge` records the event as handled for its
    /// owner and route revision. `send` runs without the conversation lock.
    pub fn deliver(
        &self,
        adapter: &dyn HarnessAdapter,
        record: &RouteRecord,
        request: &RequestId,
        fetched: &AccountEvent,
        question: Option<&AccountEvent>,
        send: impl FnOnce(&WakeEnvelope) -> io::Result<()>,
    ) -> io::Result<DeliveryReceipt> {
        self.owns(fetched)?;
        if let Some(question) = question {
            self.owns(question)?;
        }
        let event = &fetched.event;
        pending(event)?;
        adapter.validate_consumer_ownership(record, event)?;
        let mut wake = adapter.format_wake(
            &self.account,
            request,
            event,
            question.map(|question| &question.event),
        )?;
        wake.t3_workflow = record.t3_workflow.clone();
        let conversation = &record.conversation_id;
        let receipt = |disposition| DeliveryReceipt {
            disposition,
            account: self.account.clone(),
            version: record.route_version(),
            acknowledgement: EventAcknowledgement {
                event_id: event.event_id.clone(),
                owner_consumer_id: event.owner_consumer_id.clone(),
                conversation_id: event.conversation_id.clone(),
            },
        };
        {
            let _lock = self.lock_conversation(conversation)?;
            if self.route(conversation)?.as_ref() != Some(record) {
                return Err(invalid("stale route"));
            }
            let duplicate = receipt(DeliveryDisposition::Duplicate);
            if self
                .handled(conversation)?
                .contains(&Handled::new(&duplicate))
            {
                return Ok(duplicate);
            }
        }
        send(&wake)?;
        Ok(receipt(DeliveryDisposition::Delivered))
    }

    /// Applies the receipt's acknowledgement to `event` only while the receipt's owner still
    /// holds the route revision that the receipt was delivered under, and records the event as
    /// handled for that owner and route revision.
    pub fn acknowledge(
        &self,
        receipt: &DeliveryReceipt,
        fetched: &mut AccountEvent,
    ) -> io::Result<AckEligibility> {
        self.owns(fetched)?;
        let event = &mut fetched.event;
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
        if !owns_route {
            return Ok(AckEligibility::StaleOwner);
        }
        let mut acknowledged = event.clone();
        acknowledged
            .acknowledge(ack)
            .map_err(|_| invalid("receipt does not match the event"))?;
        let row = Handled::new(receipt);
        let mut log = self.handled(&ack.conversation_id)?;
        if !log.contains(&row) {
            log.push(row);
            self.save_handled(&ack.conversation_id, &log)?;
        }
        *event = acknowledged;
        Ok(AckEligibility::Eligible(ack.clone()))
    }
}
