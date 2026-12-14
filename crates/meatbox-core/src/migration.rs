use crate::{canonical_json, Timestamp};
use serde::{Deserialize, Serialize};
use serde_json::json;
use time::{Duration, OffsetDateTime};

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Migration {
    pub account_id: String,
    pub expires_at: Timestamp,
    pub from_endpoint: String,
    pub issued_at: Timestamp,
    pub seq: u64,
    pub to_endpoint: String,
}

impl Migration {
    pub fn canonical(&self) -> String {
        canonical_json(&json!(self))
    }

    pub fn message(payload: &[u8]) -> Vec<u8> {
        [b"meatbox-endpoint-migration-v1\n".as_slice(), payload].concat()
    }

    pub fn verify(
        header: &str,
        account_id: &str,
        current_endpoint: &str,
        last_seq: u64,
        now: OffsetDateTime,
        authenticate: impl FnOnce(&str, &str) -> Option<Vec<u8>>,
        valid_move: impl FnOnce(&str, &str) -> bool,
    ) -> Option<Self> {
        let (body, signature) = header.split_once('.')?;
        let payload = authenticate(body, signature)?;
        let migration: Self = serde_json::from_slice(&payload).ok()?;
        let timestamp = |time: OffsetDateTime| {
            time.format(&time::format_description::well_known::Rfc3339)
                .ok()?
                .parse::<Timestamp>()
                .ok()
        };
        if migration.canonical().as_bytes() != payload
            || migration.account_id != account_id
            || migration.from_endpoint != current_endpoint
            || migration.seq <= last_seq
            || migration.issued_at > timestamp(now.checked_add(Duration::seconds(300))?)?
            || migration.expires_at <= timestamp(now)?
            || migration.expires_at <= migration.issued_at
            || !valid_move(current_endpoint, &migration.to_endpoint)
        {
            return None;
        }
        Some(migration)
    }
}
