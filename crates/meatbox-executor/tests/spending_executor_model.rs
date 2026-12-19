use meatbox_core::{canonical_digest, Approval, GrantDecision, MoneyAmount, Timestamp};
use meatbox_executor::*;
use serde_json::json;
use std::{
    os::unix::fs::MetadataExt,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Barrier,
    },
    thread,
    time::Duration,
};

struct LedgerPath(PathBuf);
impl LedgerPath {
    fn new() -> Self {
        Self::named("ledger.wal")
    }
    fn named(file_name: &str) -> Self {
        static NUMBER: AtomicUsize = AtomicUsize::new(0);
        let directory = std::env::temp_dir().join(format!(
            "meatbox-{}-{}",
            std::process::id(),
            NUMBER.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&directory).unwrap();
        Self(directory.join(file_name))
    }
    fn open(&self) -> SpendingExecutor {
        SpendingExecutor::open(&self.0).unwrap()
    }
}
impl Drop for LedgerPath {
    fn drop(&mut self) {
        let lock = self.open().execution_lock_path(&"cleanup".parse().unwrap());
        let metadata = std::fs::metadata(&self.0).unwrap();
        let prefix = format!(".mbx-{:016x}-{:016x}-", metadata.dev(), metadata.ino());
        for entry in std::fs::read_dir(lock.parent().unwrap()).unwrap() {
            let entry = entry.unwrap();
            if entry.file_name().to_string_lossy().starts_with(&prefix) {
                std::fs::remove_file(entry.path()).unwrap();
            }
        }
        std::fs::remove_dir_all(self.0.parent().unwrap()).unwrap();
    }
}

fn money(amount: &str) -> MoneyAmount {
    serde_json::from_value(json!({"currency":"USD", "amount":amount})).unwrap()
}
fn now() -> Timestamp {
    "2026-06-10T12:00:00Z".parse().unwrap()
}
fn batch() -> ExecutorBatchManifest {
    ExecutorBatchManifest {
        executor_id: "recorder".into(),
        project_id: "atelier".parse().unwrap(),
        batch_id: "takes".into(),
        batch_revision: 3,
        payer: "Atelier".into(),
        vendor: "Studio".into(),
        action: "Record eight takes".into(),
        unit: "take".into(),
        quantity: 8,
        immutable_inputs: (0..8).map(|n| canonical_digest(&json!(n))).collect(),
        per_item_cap: Some(money("1.25")),
        total_cap: money("10.00"),
        fees_included: true,
        max_retries: 0,
        refusal_outcome: "Skip recording.".into(),
        expires_at: "2026-06-11T12:00:00Z".parse().unwrap(),
    }
}
fn approve(batch: &ExecutorBatchManifest) -> Grant {
    Grant {
        event_id: "grant".parse().unwrap(),
        decision: GrantDecision::Approve(Approval {
            batch_id: batch.batch_id.clone(),
            batch_revision: batch.batch_revision,
            batch_digest: batch.batch_digest(),
            total_cap: batch.total_cap.clone(),
            expires_at: batch.expires_at,
        }),
        explicit_project_confirmed: true,
        revoked: false,
    }
}
fn vendor(responses: Vec<Charge>) -> InstrumentedFakeVendor {
    InstrumentedFakeVendor::new(
        "Studio",
        Quote {
            item_cost: money("1.2"),
            fee: money("0.05"),
        },
        responses,
    )
}
fn check_history(vendor: &InstrumentedFakeVendor, expected: usize) {
    let history = vendor.history.lock().unwrap();
    assert_eq!(history.calls, expected);
    assert!(history.calls <= 8);
    assert_eq!(history.paid.len(), history.calls);
    let total: i64 = history
        .paid
        .values()
        .map(|quote| quote.item_cost.amount.unscaled() * 10 + quote.fee.amount.unscaled())
        .sum();
    assert!(total <= 1000);
}

#[tear_pbt::test]
fn execution_model(actions: Vec<u8>, lost_at: u8) {
    let path = LedgerPath::new();
    let mut executor = path.open();
    let original = batch();
    let lost = usize::from(lost_at % 9);
    let mut responses = vec![Charge::Paid; lost];
    responses.push(Charge::LostResponse);
    let vendor = vendor(responses);
    let mut consumed = false;
    let mut calls = 0;
    for (step, action) in actions.into_iter().chain([0, 7, 0]).enumerate() {
        let mut batch = original.clone();
        let mut grant = approve(&original);
        let mut time = now();
        let rejection = match action % 9 {
            1 => {
                grant.decision = GrantDecision::Decline;
                Some(Rejected::Declined)
            }
            2 if !consumed => {
                time = batch.expires_at;
                Some(Rejected::Expired)
            }
            3 => {
                batch.payer.push('x');
                Some(Rejected::Mismatch)
            }
            4 => {
                batch.immutable_inputs[3] = canonical_digest(&json!("changed"));
                Some(Rejected::Mismatch)
            }
            5 => {
                grant.revoked = true;
                Some(Rejected::Revoked)
            }
            6 => {
                grant.explicit_project_confirmed = false;
                Some(Rejected::Unconfirmed)
            }
            7 => {
                executor = path.open();
                continue;
            }
            8 if consumed => {
                grant.event_id = "other".parse().unwrap();
                Some(Rejected::AlreadyConsumed)
            }
            _ if consumed => Some(Rejected::AlreadyConsumed),
            _ => None,
        };
        if rejection.is_some() && rejection != Some(Rejected::AlreadyConsumed) {
            grant.event_id = format!("refusal-{step}").parse().unwrap();
        }
        let result = executor.execute(&grant, &batch, &vendor, || time);
        if let Some(reason) = rejection {
            assert_eq!(result, Err(reason));
        } else {
            let receipt = result.unwrap();
            consumed = true;
            calls = (lost + 1).min(8);
            assert_eq!(receipt.paid as usize, lost);
            assert_eq!(
                receipt.state,
                if lost == 8 {
                    State::Completed
                } else {
                    State::UnknownVendorOutcome
                }
            );
        }
        check_history(&vendor, calls);
    }
}

struct PausedVendor<'a> {
    inner: &'a InstrumentedFakeVendor,
    entered: Barrier,
    release: Barrier,
}

impl FakeVendor for PausedVendor<'_> {
    fn vendor_name(&self) -> &str {
        self.inner.vendor_name()
    }
    fn quote(&self, index: usize) -> Quote {
        self.inner.quote(index)
    }
    fn charge(&self, key: &meatbox_core::ContentDigest, quote: &Quote) -> Charge {
        let result = self.inner.charge(key, quote);
        if self.inner.history.lock().unwrap().calls == 1 {
            self.entered.wait();
            self.release.wait();
        }
        result
    }
    fn status(&self, key: &meatbox_core::ContentDigest) -> Option<bool> {
        self.inner.status(key)
    }
}

#[test]
fn concurrent_workers_wait_for_owner_then_see_consumed_grant() {
    let path = LedgerPath::new();
    let executor = path.open();
    let reopened = path.open();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = PausedVendor {
        inner: &vendor(vec![]),
        entered: Barrier::new(2),
        release: Barrier::new(2),
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, now));
        vendor.entered.wait();
        let mut peers: Vec<_> = (0..8)
            .map(|_| scope.spawn(|| executor.execute(&grant, &batch, &vendor, now)))
            .collect();
        peers.push(scope.spawn(|| reopened.execute(&grant, &batch, &vendor, now)));
        assert_eq!(
            executor
                .ledger
                .receipt(&grant.event_id)
                .unwrap()
                .unwrap()
                .state,
            State::Reserved
        );
        vendor.release.wait();
        assert_eq!(worker.join().unwrap().unwrap().state, State::Completed);
        for peer in peers {
            assert_eq!(peer.join().unwrap(), Err(Rejected::AlreadyConsumed));
        }
    });
    check_history(vendor.inner, 8);
}

#[test]
fn restart_after_crash_and_lost_response() {
    for crash in [true, false] {
        let path = LedgerPath::new();
        let batch = batch();
        let grant = approve(&batch);
        let vendor = vendor(vec![Charge::LostResponse]);
        let checks = AtomicUsize::new(0);
        let result = std::panic::catch_unwind(|| {
            path.open().execute(&grant, &batch, &vendor, || {
                assert!(
                    !crash || checks.fetch_add(1, Ordering::Relaxed) == 0,
                    "simulated crash"
                );
                now()
            })
        });
        assert_eq!(result.is_err(), crash);
        let executor = path.open();
        let receipt = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
        assert_eq!(
            receipt.last_key,
            (!crash).then(|| canonical_digest(&json!([grant.event_id, 0, batch.batch_digest()])))
        );
        let rejection = if crash {
            Rejected::AlreadyReserved
        } else {
            Rejected::AlreadyConsumed
        };
        assert_eq!(
            executor.execute(&grant, &batch, &vendor, now),
            Err(rejection)
        );
        if !crash {
            assert_eq!(receipt.state, State::UnknownVendorOutcome);
            assert_eq!(
                executor.reconcile(&grant.event_id, &vendor).unwrap().paid,
                1
            );
            assert_eq!(
                executor.reconcile(&grant.event_id, &vendor),
                Err(Rejected::NotUnknown)
            );
            assert_eq!(
                path.open().execute(&grant, &batch, &vendor, now),
                Err(Rejected::AlreadyConsumed)
            );
        }
        check_history(&vendor, usize::from(!crash));
    }
}

#[test]
fn expiry_and_caps_checked_before_every_charge() {
    for (cap, fee, expires, expected) in [
        ("10.00", "0.05", true, 1),
        ("10.00", "0.06", false, 0),
        ("2.49", "0.05", false, 1),
    ] {
        let path = LedgerPath::new();
        let mut batch = batch();
        batch.total_cap = money(cap);
        let mut vendor = vendor(vec![]);
        vendor.price.fee = money(fee);
        let receipt = path
            .open()
            .execute(&approve(&batch), &batch, &vendor, || {
                if expires && vendor.history.lock().unwrap().calls > 0 {
                    batch.expires_at
                } else {
                    now()
                }
            })
            .unwrap();
        assert_eq!(receipt.state, State::Failed);
        check_history(&vendor, expected);
    }
}

#[test]
fn contradictions_and_retries() {
    let original = batch();
    let mut sample = original.clone();
    sample.quantity = 1;
    sample.immutable_inputs.truncate(1);
    sample.total_cap = money("1.25");
    assert_eq!(
        sample.validate_sample(&original),
        Err(Rejected::InvalidManifest)
    );
    sample.batch_id = "sample".into();
    sample.validate_sample(&original).unwrap();
    for change in 0..6 {
        let mut invalid = original.clone();
        match change {
            0 => invalid.immutable_inputs.clear(),
            1 => invalid.total_cap = money("10.001"),
            2 => invalid.total_cap.currency = "EUR".parse().unwrap(),
            3 => invalid.vendor.clear(),
            4 => invalid.refusal_outcome.clear(),
            _ => invalid.payer.clear(),
        }
        assert_eq!(invalid.validate(), Err(Rejected::InvalidManifest));
    }
    for retries in [0, 1] {
        let path = LedgerPath::new();
        sample.max_retries = retries;
        let vendor = vendor(vec![Charge::TransientError]);
        let receipt = path
            .open()
            .execute(&approve(&sample), &sample, &vendor, now)
            .unwrap();
        assert_eq!(receipt.paid, retries);
        assert_eq!(vendor.history.lock().unwrap().calls, 1 + retries as usize);
    }
}

#[test]
fn refused_grants_leave_durable_receipts() {
    let path = LedgerPath::new();
    let mut batch = batch();
    let mut grant = approve(&batch);
    let vendor = vendor(vec![]);
    batch.payer = "other".into();
    for reason in [Rejected::Mismatch, Rejected::Revoked, Rejected::Declined] {
        grant.event_id = format!("event-{reason:?}").parse().unwrap();
        if reason == Rejected::Revoked {
            grant.revoked = true;
        }
        if reason == Rejected::Declined {
            grant.decision = GrantDecision::Decline;
        }
        assert_eq!(
            path.open().execute(&grant, &batch, &vendor, now),
            Err(reason)
        );
        let receipt = path
            .open()
            .ledger
            .receipt(&grant.event_id)
            .unwrap()
            .unwrap();
        assert_eq!(receipt.state, State::Refused(reason));
        assert_eq!(receipt.paid, 0);
        let mut replay = approve(&batch);
        replay.event_id = grant.event_id.clone();
        assert_eq!(
            path.open().execute(&replay, &batch, &vendor, now),
            Err(Rejected::AlreadyConsumed)
        );
        check_history(&vendor, 0);
    }
}

#[test]
fn excluded_fees_never_expand_authority() {
    let path = LedgerPath::new();
    let mut batch = batch();
    batch.fees_included = false;
    let vendor = vendor(vec![]);
    let receipt = path
        .open()
        .execute(&approve(&batch), &batch, &vendor, now)
        .unwrap();
    assert_eq!(receipt.state, State::Failed);
    check_history(&vendor, 0);
}

#[test]
fn permission_fixture_batch_digest_matches_manifest() {
    let filename = format!(
        "{}/../../fixtures/synthetic/contract/v1/permission-verified-batch.json",
        env!("CARGO_MANIFEST_DIR")
    );
    let rows: serde_json::Value =
        serde_json::from_slice(&std::fs::read(filename).unwrap()).unwrap();
    let examples = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../skills/meatbox/references/examples");
    let read = |file: &str| -> serde_json::Value {
        serde_json::from_slice(&std::fs::read(examples.join(file)).unwrap()).unwrap()
    };
    for request in [
        &rows[0]["request"],
        &read("permission.json"),
        &read("create/permission.json"),
    ] {
        assert_batch_digest(request);
    }
}

fn assert_batch_digest(request: &serde_json::Value) {
    let mut manifest = request["interaction"].clone();
    let fields = manifest.as_object_mut().unwrap();
    let expected = fields.remove("batchDigest").unwrap();
    fields.remove("kind");
    fields.insert(
        "projectId".into(),
        request
            .get("project")
            .unwrap_or(&request["identity"]["projectId"])
            .clone(),
    );
    fields.insert(
        "expiresAt".into(),
        request
            .get("expiresAt")
            .unwrap_or(&request["revision"]["expiresAt"])
            .clone(),
    );
    let manifest: ExecutorBatchManifest = serde_json::from_value(manifest).unwrap();
    assert_eq!(json!(manifest.batch_digest()), expected);
}

struct CrashAfterCharge<'a>(&'a InstrumentedFakeVendor);

impl FakeVendor for CrashAfterCharge<'_> {
    fn vendor_name(&self) -> &str {
        self.0.vendor_name()
    }
    fn quote(&self, index: usize) -> Quote {
        self.0.quote(index)
    }
    fn charge(&self, key: &meatbox_core::ContentDigest, quote: &Quote) -> Charge {
        self.0.charge(key, quote);
        panic!("simulated crash");
    }
    fn status(&self, key: &meatbox_core::ContentDigest) -> Option<bool> {
        self.0.status(key)
    }
}

#[test]
fn reconcile_charge_interrupted_before_final_write() {
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let crash = std::panic::catch_unwind(|| {
        path.open()
            .execute(&grant, &batch, &CrashAfterCharge(&vendor), now)
    });
    assert!(crash.is_err());
    let executor = path.open();
    assert_eq!(
        executor
            .ledger
            .receipt(&grant.event_id)
            .unwrap()
            .unwrap()
            .state,
        State::Reserved
    );
    let receipt = executor.reconcile(&grant.event_id, &vendor).unwrap();
    assert_eq!((receipt.paid, receipt.state), (1, State::Failed));
    check_history(&vendor, 1);
}

#[test]
fn caught_clock_panic_leaves_executor_usable() {
    let path = LedgerPath::new();
    let executor = path.open();
    let batch = batch();
    let vendor = vendor(vec![]);
    let crash = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        executor.execute(&approve(&batch), &batch, &vendor, || {
            panic!("simulated crash")
        })
    }));
    assert!(crash.is_err());
    std::fs::File::open(&path.0).unwrap().try_lock().unwrap();
    assert_eq!(executor.ledger.receipt(&approve(&batch).event_id), Ok(None));
    let receipt = executor
        .execute(&approve(&batch), &batch, &vendor, now)
        .unwrap();
    assert_eq!(receipt.state, State::Completed);
    check_history(&vendor, 8);
}

#[test]
fn refusal_of_known_batch_leaves_receipt() {
    let path = LedgerPath::new();
    let batch = batch();
    let vendor = vendor(vec![]);
    path.open()
        .execute(&approve(&batch), &batch, &vendor, now)
        .unwrap();
    let mut revoked = approve(&batch);
    revoked.event_id = "revoked".parse().unwrap();
    revoked.revoked = true;
    assert_eq!(
        path.open().execute(&revoked, &batch, &vendor, now),
        Err(Rejected::Revoked)
    );
    let receipt = path.open().ledger.receipt(&revoked.event_id).unwrap();
    assert_eq!(receipt.unwrap().state, State::Refused(Rejected::Revoked));
}

#[test]
fn charges_and_reconciliation_bound_to_authorized_vendor() {
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let mut other = vendor(vec![]);
    other.name = "Elsewhere".into();
    assert_eq!(
        path.open().execute(&grant, &batch, &other, now),
        Err(Rejected::Mismatch)
    );
    assert_eq!(path.open().ledger.receipt(&grant.event_id), Ok(None));
    check_history(&other, 0);
    let studio = vendor(vec![Charge::LostResponse]);
    let lost = path.open().execute(&grant, &batch, &studio, now).unwrap();
    assert_eq!(lost.state, State::UnknownVendorOutcome);
    assert_eq!(
        path.open().reconcile(&grant.event_id, &other),
        Err(Rejected::Mismatch)
    );
    assert_eq!(
        path.open()
            .reconcile(&grant.event_id, &UnreachableStatus(&vendor(vec![]))),
        Ok(lost)
    );
    let settled = path.open().reconcile(&grant.event_id, &studio).unwrap();
    assert_eq!((settled.paid, settled.state), (1, State::Failed));
}

#[test]
fn torn_append_keeps_durable_receipts() {
    use std::io::Write;
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![Charge::LostResponse]);
    let lost = path.open().execute(&grant, &batch, &vendor, now).unwrap();
    let torn = b"{\"grant_event_id\":\"gra";
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&path.0)
        .unwrap();
    file.write_all(torn).unwrap();
    let executor = path.open();
    assert_eq!(executor.ledger.receipt(&grant.event_id), Ok(Some(lost)));
    assert_eq!(
        executor.reconcile(&grant.event_id, &vendor).unwrap().paid,
        1
    );
    assert_eq!(
        path.open()
            .ledger
            .receipt(&grant.event_id)
            .unwrap()
            .unwrap()
            .state,
        State::Failed
    );
    file.write_all(b"{}\n").unwrap();
    file.write_all(&std::fs::read(&path.0).unwrap()).unwrap();
    assert_eq!(
        path.open().ledger.receipt(&grant.event_id),
        Err(Rejected::Ledger)
    );
}

#[test]
fn vendor_tampered_manifest_leaves_refused_receipt() {
    let path = LedgerPath::new();
    let original = batch();
    let mut grant = approve(&original);
    let mut tampered = original.clone();
    tampered.vendor = "Elsewhere".into();
    let studio = vendor(vec![]);
    let mut elsewhere = vendor(vec![]);
    elsewhere.name = "Elsewhere".into();
    for (id, adapter) in [
        ("studio-adapter", &studio),
        ("elsewhere-adapter", &elsewhere),
    ] {
        grant.event_id = id.parse().unwrap();
        assert_eq!(
            path.open().execute(&grant, &tampered, adapter, now),
            Err(Rejected::Mismatch)
        );
        let receipt = path.open().ledger.receipt(&grant.event_id).unwrap();
        assert_eq!(receipt.unwrap().state, State::Refused(Rejected::Mismatch));
    }
    check_history(&studio, 0);
    check_history(&elsewhere, 0);
}

#[test]
fn reconcile_refuses_while_worker_retries() {
    let path = LedgerPath::new();
    let executor = path.open();
    let mut batch = batch();
    batch.max_retries = 1;
    let grant = approve(&batch);
    let vendor = PausedVendor {
        inner: &vendor(vec![Charge::TransientError]),
        entered: Barrier::new(2),
        release: Barrier::new(2),
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, now));
        vendor.entered.wait();
        let pending = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
        let attempts = [
            executor.reconcile(&grant.event_id, vendor.inner),
            path.open().reconcile(&grant.event_id, vendor.inner),
        ];
        let untouched = executor.ledger.receipt(&grant.event_id).unwrap();
        vendor.release.wait();
        let receipt = worker.join().unwrap().unwrap();
        assert_eq!(pending.state, State::Reserved);
        assert!(pending.last_key.is_some());
        assert_eq!(
            attempts,
            [Err(Rejected::InProgress), Err(Rejected::InProgress)]
        );
        assert_eq!(untouched, Some(pending));
        assert_eq!((receipt.paid, receipt.state), (8, State::Completed));
    });
    assert_eq!(
        executor.reconcile(&grant.event_id, vendor.inner),
        Err(Rejected::NotUnknown)
    );
    let history = vendor.inner.history.lock().unwrap();
    assert_eq!((history.calls, history.paid.len()), (9, 8));
}

#[test]
fn torn_tail_longer_than_scan_chunk_is_truncated() {
    use std::io::Write;
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![Charge::LostResponse]);
    path.open().execute(&grant, &batch, &vendor, now).unwrap();
    let intact = std::fs::read(&path.0).unwrap();
    let mut file = std::fs::OpenOptions::new()
        .append(true)
        .open(&path.0)
        .unwrap();
    file.write_all(&[b'x'; 10_000]).unwrap();
    let settled = path.open().reconcile(&grant.event_id, &vendor).unwrap();
    assert_eq!((settled.paid, settled.state), (1, State::Failed));
    let after = std::fs::read(&path.0).unwrap();
    assert!(after.starts_with(&intact));
    assert_eq!(
        after[intact.len()..]
            .iter()
            .filter(|&&b| b == b'\n')
            .count(),
        1
    );
    assert_eq!(after.last(), Some(&b'\n'));
    assert_eq!(
        path.open().ledger.receipt(&grant.event_id),
        Ok(Some(settled))
    );
}

#[test]
fn torn_first_record_is_discarded() {
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    std::fs::write(&path.0, b"{\"grant_event_id\":\"gra").unwrap();
    let receipt = path
        .open()
        .execute(&grant, &batch, &vendor(vec![]), now)
        .unwrap();
    assert_eq!(receipt.state, State::Completed);
    let contents = std::fs::read(&path.0).unwrap();
    assert!(contents.starts_with(b"{\"grant_event_id\":\"grant\""));
}

const CAPLESS_BATCH_DIGEST: &str =
    "sha256:72711f518811e42004c265c3ff632a33468dd74d32e655130b7628d1ffcb804b";

#[test]
fn capless_manifest_digest_matches_permission_review() {
    let filename = format!(
        "{}/../../fixtures/synthetic/contract/v1/permission-verified-batch.json",
        env!("CARGO_MANIFEST_DIR")
    );
    let rows: serde_json::Value =
        serde_json::from_slice(&std::fs::read(filename).unwrap()).unwrap();
    let request = &rows[0]["request"];
    let mut manifest = request["interaction"].clone();
    let fields = manifest.as_object_mut().unwrap();
    fields.remove("batchDigest");
    fields.remove("kind");
    fields.remove("perItemCap");
    fields.insert("projectId".into(), request["identity"]["projectId"].clone());
    fields.insert("expiresAt".into(), request["revision"]["expiresAt"].clone());
    let manifest: ExecutorBatchManifest = serde_json::from_value(manifest).unwrap();
    assert_eq!(manifest.per_item_cap, None);
    assert!(json!(manifest).get("perItemCap").is_none());
    assert_eq!(manifest.batch_digest().as_str(), CAPLESS_BATCH_DIGEST);
}

#[test]
fn per_item_cap_is_optional_and_enforced_when_present() {
    let mut capless = batch();
    capless.per_item_cap = None;
    capless.total_cap = money("10.00");
    let path = LedgerPath::new();
    let vendor = vendor(vec![]);
    let receipt = path
        .open()
        .execute(&approve(&capless), &capless, &vendor, now)
        .unwrap();
    assert_eq!((receipt.paid, receipt.state), (8, State::Completed));
    assert_eq!(receipt.per_item_cap, None);
    check_history(&vendor, 8);
    let mut capped = batch();
    capped.per_item_cap = Some(money("1.24"));
    capped.total_cap = money("9.92");
    let path = LedgerPath::new();
    let vendor = self::vendor(vec![]);
    let receipt = path
        .open()
        .execute(&approve(&capped), &capped, &vendor, now)
        .unwrap();
    assert_eq!(receipt.state, State::Failed);
    check_history(&vendor, 0);
}

#[test]
fn reconcile_through_symlinked_wal_sees_worker_in_progress() {
    let path = LedgerPath::new();
    let executor = path.open();
    let alias_directory = path.0.parent().unwrap().join("alias");
    std::fs::create_dir(&alias_directory).unwrap();
    let alias = alias_directory.join("link.wal");
    std::os::unix::fs::symlink(&path.0, &alias).unwrap();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = PausedVendor {
        inner: &vendor(vec![]),
        entered: Barrier::new(2),
        release: Barrier::new(2),
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, now));
        vendor.entered.wait();
        let attempt = SpendingExecutor::open(&alias)
            .unwrap()
            .reconcile(&grant.event_id, vendor.inner);
        vendor.release.wait();
        assert_eq!(attempt, Err(Rejected::InProgress));
        assert_eq!(worker.join().unwrap().unwrap().state, State::Completed);
    });
}

#[test]
fn long_wal_file_name_executes() {
    let path = LedgerPath::named(&format!("{}.wal", "w".repeat(196)));
    assert_eq!(path.0.file_name().unwrap().len(), 200);
    let receipt = path
        .open()
        .execute(&approve(&batch()), &batch(), &vendor(vec![]), now)
        .unwrap();
    assert_eq!(receipt.state, State::Completed);
}

#[test]
fn execution_lock_failure_persists_nothing() {
    let path = LedgerPath::new();
    let executor = path.open();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let obstacle = executor.execution_lock_path(&grant.event_id);
    std::fs::create_dir(&obstacle).unwrap();
    let blocked = executor.execute(&grant, &batch, &vendor, now);
    let untouched = executor.ledger.receipt(&grant.event_id);
    std::fs::remove_dir(&obstacle).unwrap();
    assert_eq!(blocked, Err(Rejected::Ledger));
    assert_eq!(untouched, Ok(None));
    check_history(&vendor, 0);
    let receipt = executor.execute(&grant, &batch, &vendor, now).unwrap();
    assert_eq!(receipt.state, State::Completed);
}

#[test]
fn expiry_while_waiting_on_ledger_lock_refuses_grant() {
    let path = LedgerPath::new();
    let executor = path.open();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let crossed = AtomicBool::new(false);
    let holder = std::fs::File::open(&path.0).unwrap();
    holder.lock().unwrap();
    let clock = || {
        if crossed.load(Ordering::SeqCst) {
            batch.expires_at
        } else {
            now()
        }
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, clock));
        thread::sleep(Duration::from_millis(100));
        crossed.store(true, Ordering::SeqCst);
        holder.unlock().unwrap();
        assert_eq!(worker.join().unwrap(), Err(Rejected::Expired));
    });
    let receipt = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
    assert_eq!(receipt.state, State::Refused(Rejected::Expired));
    check_history(&vendor, 0);
}

#[test]
fn expiry_while_persisting_charge_key_skips_charge() {
    let path = LedgerPath::new();
    let executor = path.open();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let readings = AtomicUsize::new(0);
    let crossed = AtomicBool::new(false);
    let persisting = Barrier::new(2);
    let locked = Barrier::new(2);
    let holder = std::fs::File::open(&path.0).unwrap();
    let clock = || {
        if readings.fetch_add(1, Ordering::SeqCst) == 1 {
            persisting.wait();
            locked.wait();
        }
        if crossed.load(Ordering::SeqCst) {
            batch.expires_at
        } else {
            now()
        }
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, clock));
        persisting.wait();
        holder.lock().unwrap();
        locked.wait();
        thread::sleep(Duration::from_millis(100));
        crossed.store(true, Ordering::SeqCst);
        holder.unlock().unwrap();
        assert_eq!(worker.join().unwrap().unwrap().state, State::Failed);
    });
    let receipt = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
    assert_eq!(receipt.state, State::Failed);
    assert!(receipt.last_key.is_some());
    check_history(&vendor, 0);
}

struct CrashBeforeCharge<'a>(&'a InstrumentedFakeVendor);

impl FakeVendor for CrashBeforeCharge<'_> {
    fn vendor_name(&self) -> &str {
        self.0.vendor_name()
    }
    fn quote(&self, _: usize) -> Quote {
        panic!("simulated crash")
    }
    fn charge(&self, key: &meatbox_core::ContentDigest, quote: &Quote) -> Charge {
        self.0.charge(key, quote)
    }
    fn status(&self, key: &meatbox_core::ContentDigest) -> Option<bool> {
        self.0.status(key)
    }
}

#[test]
fn reconcile_fails_reservation_that_never_charged() {
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let crash = std::panic::catch_unwind(|| {
        path.open()
            .execute(&grant, &batch, &CrashBeforeCharge(&vendor), now)
    });
    assert!(crash.is_err());
    let executor = path.open();
    let pending = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
    assert_eq!((pending.state, pending.last_key), (State::Reserved, None));
    let settled = executor.reconcile(&grant.event_id, &vendor).unwrap();
    assert_eq!((settled.paid, settled.state), (0, State::Failed));
    assert_eq!(executor.ledger.receipt(&grant.event_id), Ok(Some(settled)));
    assert_eq!(
        executor.reconcile(&grant.event_id, &vendor),
        Err(Rejected::NotUnknown)
    );
    check_history(&vendor, 0);
}

struct UnreachableStatus<'a>(&'a InstrumentedFakeVendor);

impl FakeVendor for UnreachableStatus<'_> {
    fn vendor_name(&self) -> &str {
        self.0.vendor_name()
    }
    fn quote(&self, index: usize) -> Quote {
        self.0.quote(index)
    }
    fn charge(&self, key: &meatbox_core::ContentDigest, quote: &Quote) -> Charge {
        self.0.charge(key, quote)
    }
    fn status(&self, _: &meatbox_core::ContentDigest) -> Option<bool> {
        None
    }
}

struct CrashAtCharge<'a>(&'a InstrumentedFakeVendor);

impl FakeVendor for CrashAtCharge<'_> {
    fn vendor_name(&self) -> &str {
        self.0.vendor_name()
    }
    fn quote(&self, index: usize) -> Quote {
        self.0.quote(index)
    }
    fn charge(&self, _: &meatbox_core::ContentDigest, _: &Quote) -> Charge {
        panic!("simulated crash")
    }
    fn status(&self, key: &meatbox_core::ContentDigest) -> Option<bool> {
        self.0.status(key)
    }
}

#[test]
fn reconcile_fails_keyed_reservation_that_never_reached_vendor() {
    let path = LedgerPath::new();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let crash = std::panic::catch_unwind(|| {
        path.open()
            .execute(&grant, &batch, &CrashAtCharge(&vendor), now)
    });
    assert!(crash.is_err());
    let executor = path.open();
    let pending = executor.ledger.receipt(&grant.event_id).unwrap().unwrap();
    assert_eq!(pending.state, State::Reserved);
    assert!(pending.last_key.is_some());
    let settled = executor.reconcile(&grant.event_id, &vendor).unwrap();
    assert_eq!((settled.paid, settled.state), (0, State::Failed));
    assert_eq!(executor.ledger.receipt(&grant.event_id), Ok(Some(settled)));
    check_history(&vendor, 0);
}

#[test]
fn reconcile_through_hard_link_in_other_directory_sees_worker_in_progress() {
    let path = LedgerPath::new();
    let executor = path.open();
    let other_directory = path.0.parent().unwrap().join("other");
    std::fs::create_dir(&other_directory).unwrap();
    let hard_link = other_directory.join("hardlink.wal");
    std::fs::hard_link(&path.0, &hard_link).unwrap();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = PausedVendor {
        inner: &vendor(vec![]),
        entered: Barrier::new(2),
        release: Barrier::new(2),
    };
    thread::scope(|scope| {
        let worker = scope.spawn(|| executor.execute(&grant, &batch, &vendor, now));
        vendor.entered.wait();
        let linked = SpendingExecutor::open(&hard_link).unwrap();
        let attempt = linked.reconcile(&grant.event_id, vendor.inner);
        vendor.release.wait();
        assert_eq!(
            linked.execution_lock_path(&grant.event_id),
            executor.execution_lock_path(&grant.event_id)
        );
        assert_eq!(attempt, Err(Rejected::InProgress));
        assert_eq!(worker.join().unwrap().unwrap().state, State::Completed);
    });
}

#[test]
fn clock_reading_own_receipt_does_not_deadlock() {
    let path = LedgerPath::new();
    let executor = path.open();
    let batch = batch();
    let grant = approve(&batch);
    let vendor = vendor(vec![]);
    let receipt = executor
        .execute(&grant, &batch, &vendor, || {
            executor.ledger.receipt(&grant.event_id).unwrap();
            now()
        })
        .unwrap();
    assert_eq!(receipt.state, State::Completed);
    check_history(&vendor, 8);
}

#[test]
fn units_share_one_immutable_input() {
    let mut shared = batch();
    shared.quantity = 2;
    shared.immutable_inputs.truncate(1);
    shared.total_cap = money("2.50");
    shared.validate().unwrap();
    let path = LedgerPath::new();
    let vendor = vendor(vec![]);
    let receipt = path
        .open()
        .execute(&approve(&shared), &shared, &vendor, now)
        .unwrap();
    assert_eq!((receipt.paid, receipt.state), (2, State::Completed));
    check_history(&vendor, 2);
}
