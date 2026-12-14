use crate::{Charge, ExecutorBatchManifest, FakeVendor, Quote};
use meatbox_core::{
    canonical_digest, ContentDigest, DecimalAmount, EventId, GrantDecision, MoneyAmount, Timestamp,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    fs::{File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Rejected {
    InvalidManifest,
    Declined,
    Unconfirmed,
    Revoked,
    Expired,
    Mismatch,
    AlreadyReserved,
    AlreadyConsumed,
    Ledger,
    NotUnknown,
    InProgress,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum State {
    Refused(Rejected),
    Reserved,
    Completed,
    Failed,
    UnknownVendorOutcome,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ExecutionReceipt {
    pub grant_event_id: EventId,
    pub batch_digest: ContentDigest,
    pub vendor: String,
    pub total_cap: MoneyAmount,
    pub per_item_cap: Option<MoneyAmount>,
    pub quantity: u32,
    pub paid: u32,
    pub last_key: Option<ContentDigest>,
    pub state: State,
}

pub struct Grant {
    pub event_id: EventId,
    pub decision: GrantDecision,
    pub explicit_project_confirmed: bool,
    pub revoked: bool,
}

impl Grant {
    fn verify(
        &self,
        batch: &ExecutorBatchManifest,
        digest: &ContentDigest,
    ) -> Result<(), Rejected> {
        let GrantDecision::Approve(approval) = &self.decision else {
            return Err(Rejected::Declined);
        };
        if self.revoked {
            return Err(Rejected::Revoked);
        }
        if !self.explicit_project_confirmed {
            return Err(Rejected::Unconfirmed);
        }
        if approval.batch_id != batch.batch_id
            || approval.batch_revision != batch.batch_revision
            || &approval.batch_digest != digest
            || approval.total_cap != batch.total_cap
            || approval.total_cap.amount.scale() != batch.total_cap.amount.scale()
            || approval.expires_at != batch.expires_at
        {
            return Err(Rejected::Mismatch);
        }
        Ok(())
    }
}

pub struct GrantLedger(Mutex<File>);

struct LockedFile<'a>(MutexGuard<'a, File>);

impl Drop for LockedFile<'_> {
    fn drop(&mut self) {
        _ = self.0.unlock();
    }
}

impl GrantLedger {
    pub fn open(path: &Path) -> io::Result<Self> {
        let file = OpenOptions::new()
            .read(true)
            .append(true)
            .create(true)
            .open(path)?;
        File::open(
            path.canonicalize()?
                .parent()
                .ok_or(io::ErrorKind::InvalidInput)?,
        )?
        .sync_all()?;
        Ok(Self(Mutex::new(file)))
    }

    fn transaction<T>(
        &self,
        operation: impl FnOnce(&mut File) -> Result<T, Rejected>,
    ) -> Result<T, Rejected> {
        let file = self.0.lock().map_err(|_| Rejected::Ledger)?;
        file.lock().map_err(|_| Rejected::Ledger)?;
        operation(&mut LockedFile(file).0)
    }

    fn latest(
        file: &mut File,
        id: &EventId,
        digest: Option<&ContentDigest>,
    ) -> Result<Option<ExecutionReceipt>, Rejected> {
        file.rewind().map_err(|_| Rejected::Ledger)?;
        let mut latest = None;
        let mut reader = BufReader::new(file);
        let mut line = Vec::new();
        while reader
            .read_until(b'\n', &mut line)
            .map_err(|_| Rejected::Ledger)?
            > 0
        {
            if line.pop() != Some(b'\n') {
                break;
            }
            let receipt: ExecutionReceipt =
                serde_json::from_slice(&line).map_err(|_| Rejected::Ledger)?;
            let reserved_batch = !matches!(receipt.state, State::Refused(_))
                && Some(&receipt.batch_digest) == digest;
            if receipt.grant_event_id == *id || reserved_batch {
                latest = Some(receipt);
            }
            line.clear();
        }
        Ok(latest)
    }

    fn truncate_torn_tail(file: &mut File) -> io::Result<()> {
        let mut end = file.seek(SeekFrom::End(0))?;
        let mut last = [0];
        if end == 0 || {
            file.seek(SeekFrom::End(-1))?;
            file.read_exact(&mut last)?;
            last == [b'\n']
        } {
            return Ok(());
        }
        let mut chunk = [0; 4096];
        while end > 0 {
            let start = end.saturating_sub(chunk.len() as u64);
            let part = &mut chunk[..(end - start) as usize];
            file.seek(SeekFrom::Start(start))?;
            file.read_exact(part)?;
            if let Some(newline) = part.iter().rposition(|&b| b == b'\n') {
                return file.set_len(start + newline as u64 + 1);
            }
            end = start;
        }
        file.set_len(0)
    }

    fn append(file: &mut File, receipt: &ExecutionReceipt) -> Result<(), Rejected> {
        let mut bytes = serde_json::to_vec(receipt).map_err(|_| Rejected::Ledger)?;
        bytes.push(b'\n');
        Self::truncate_torn_tail(file)
            .and_then(|()| file.write_all(&bytes))
            .and_then(|()| file.sync_all())
            .map_err(|_| Rejected::Ledger)
    }

    fn persist(&self, receipt: &ExecutionReceipt) -> Result<(), Rejected> {
        self.transaction(|file| Self::append(file, receipt))
    }

    pub fn receipt(&self, id: &EventId) -> Result<Option<ExecutionReceipt>, Rejected> {
        self.transaction(|file| Self::latest(file, id, None))
    }
}

pub struct SpendingExecutor {
    pub ledger: GrantLedger,
    path: PathBuf,
}

impl SpendingExecutor {
    pub fn open(path: &Path) -> io::Result<Self> {
        Ok(Self {
            ledger: GrantLedger::open(path)?,
            path: path.to_path_buf(),
        })
    }

    fn execution_lock_path(&self, id: &EventId) -> PathBuf {
        let digest = canonical_digest(&json!(id));
        let mut name = self.path.clone().into_os_string();
        name.push(format!(
            ".exec.{}.lock",
            digest.as_str().trim_start_matches("sha256:")
        ));
        name.into()
    }

    fn execution_lock(&self, id: &EventId) -> Result<File, Rejected> {
        OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.execution_lock_path(id))
            .map_err(|_| Rejected::Ledger)
    }

    fn reserve(
        &self,
        grant: &Grant,
        batch: &ExecutorBatchManifest,
        vendor: &str,
        time: Timestamp,
    ) -> Result<ExecutionReceipt, Rejected> {
        self.ledger.transaction(|file| {
            batch.validate()?;
            let digest = batch.batch_digest();
            let verification = grant.verify(batch, &digest);
            if let Some(previous) = GrantLedger::latest(file, &grant.event_id, Some(&digest))? {
                if verification.is_ok()
                    || GrantLedger::latest(file, &grant.event_id, None)?.is_some()
                {
                    verification?;
                    return Err(if previous.state == State::Reserved {
                        Rejected::AlreadyReserved
                    } else {
                        Rejected::AlreadyConsumed
                    });
                }
            }
            let authorized = verification.and_then(|()| {
                if time >= batch.expires_at {
                    Err(Rejected::Expired)
                } else {
                    Ok(())
                }
            });
            if authorized.is_ok() && vendor != batch.vendor {
                return Err(Rejected::Mismatch);
            }
            let receipt = ExecutionReceipt {
                grant_event_id: grant.event_id.clone(),
                batch_digest: digest,
                vendor: batch.vendor.clone(),
                total_cap: batch.total_cap.clone(),
                per_item_cap: batch.per_item_cap.clone(),
                quantity: batch.quantity,
                paid: 0,
                last_key: None,
                state: authorized.map_or_else(State::Refused, |()| State::Reserved),
            };
            GrantLedger::append(file, &receipt)?;
            authorized?;
            Ok(receipt)
        })
    }

    pub fn execute(
        &self,
        grant: &Grant,
        batch: &ExecutorBatchManifest,
        vendor: &impl FakeVendor,
        now: impl Fn() -> Timestamp,
    ) -> Result<ExecutionReceipt, Rejected> {
        let mut receipt = self.reserve(grant, batch, vendor.vendor_name(), now())?;
        let lock = self.execution_lock(&grant.event_id)?;
        lock.lock().map_err(|_| Rejected::Ledger)?;
        let mut spent = Amount::default();
        for (index, input) in batch.immutable_inputs.iter().enumerate() {
            let quote = vendor.quote(index);
            if !spent.allow(&quote, batch) {
                receipt.state = State::Failed;
                break;
            }
            let key = canonical_digest(&json!([grant.event_id, index, input]));
            receipt.last_key = Some(key.clone());
            self.ledger.persist(&receipt)?;
            let mut retries = 0;
            loop {
                if now() >= batch.expires_at {
                    receipt.state = State::Failed;
                    break;
                }
                match vendor.charge(&key, &quote) {
                    Charge::Paid => receipt.paid += 1,
                    Charge::LostResponse => receipt.state = State::UnknownVendorOutcome,
                    Charge::TransientError if retries < batch.max_retries => {
                        retries += 1;
                        continue;
                    }
                    Charge::TransientError => receipt.state = State::Failed,
                }
                break;
            }
            if receipt.state != State::Reserved {
                break;
            }
        }
        if receipt.paid == receipt.quantity {
            receipt.state = State::Completed;
        }
        self.ledger.persist(&receipt)?;
        Ok(receipt)
    }

    pub fn reconcile(
        &self,
        id: &EventId,
        vendor: &impl FakeVendor,
    ) -> Result<ExecutionReceipt, Rejected> {
        let lock = self.execution_lock(id)?;
        lock.try_lock().map_err(|error| match error {
            std::fs::TryLockError::WouldBlock => Rejected::InProgress,
            std::fs::TryLockError::Error(_) => Rejected::Ledger,
        })?;
        let mut receipt = self
            .ledger
            .receipt(id)?
            .filter(|r| {
                r.state == State::UnknownVendorOutcome
                    || (r.state == State::Reserved && r.last_key.is_some())
            })
            .ok_or(Rejected::NotUnknown)?;
        if vendor.vendor_name() != receipt.vendor {
            return Err(Rejected::Mismatch);
        }
        let key = receipt.last_key.as_ref().ok_or(Rejected::Ledger)?;
        if let Some(paid) = vendor.status(key) {
            self.ledger.transaction(|file| {
                if GrantLedger::latest(file, id, None)?.as_ref() != Some(&receipt) {
                    return Err(Rejected::NotUnknown);
                }
                receipt.paid += u32::from(paid);
                receipt.state = if receipt.paid == receipt.quantity {
                    State::Completed
                } else {
                    State::Failed
                };
                GrantLedger::append(file, &receipt)
            })?;
        }
        Ok(receipt)
    }
}

#[derive(Default)]
struct Amount(Vec<u8>);

impl Amount {
    fn add(&mut self, value: DecimalAmount) {
        let mut carry = value.unscaled().unsigned_abs();
        let mut index = usize::from(u8::MAX - value.scale());
        while carry > 0 {
            if self.0.len() <= index {
                self.0.resize(index + 1, 0);
            }
            carry += u64::from(self.0[index]);
            self.0[index] = (carry % 10) as u8;
            carry /= 10;
            index += 1;
        }
    }

    fn within(&self, cap: DecimalAmount) -> bool {
        let mut limit = Amount::default();
        limit.add(cap);
        self.0
            .len()
            .cmp(&limit.0.len())
            .then_with(|| self.0.iter().rev().cmp(limit.0.iter().rev()))
            .is_le()
    }

    fn allow(&mut self, quote: &Quote, batch: &ExecutorBatchManifest) -> bool {
        if !batch.fees_included && quote.fee.amount.unscaled() != 0 {
            return false;
        }
        let mut item = Amount::default();
        for cost in [&quote.item_cost, &quote.fee] {
            if cost.currency != batch.total_cap.currency || cost.amount.unscaled() < 0 {
                return false;
            }
            item.add(cost.amount);
            self.add(cost.amount);
        }
        batch
            .per_item_cap
            .as_ref()
            .is_none_or(|cap| item.within(cap.amount))
            && self.within(batch.total_cap.amount)
    }
}
