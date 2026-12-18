use super::*;
use ed25519_dalek::{Signature, Signer, VerifyingKey};
use meatbox_core::migration::Migration;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use url::{Host, Url};

pub fn normalize(endpoint: &str) -> Option<String> {
    let url = Url::parse(endpoint).ok()?;
    if !matches!(url.scheme(), "https" | "http")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
        || url.query().is_some()
    {
        return None;
    }
    Some(url.as_str().trim_end_matches('/').to_owned())
}

pub fn inferred(mut addr: SocketAddr) -> String {
    if addr.ip().is_unspecified() {
        addr.set_ip(match addr.ip() {
            IpAddr::V4(_) => Ipv4Addr::LOCALHOST.into(),
            IpAddr::V6(_) => Ipv6Addr::LOCALHOST.into(),
        });
    }
    format!("http://{addr}")
}

fn valid_move(from: &str, to: &str) -> bool {
    valid_target(to)
        && Url::parse(from)
            .is_ok_and(|from| Url::parse(to).is_ok_and(|to| from.origin() != to.origin()))
}

pub fn valid_target(to: &str) -> bool {
    if normalize(to).as_deref() != Some(to) {
        return false;
    }
    if to.starts_with("http://") {
        let Ok(url) = Url::parse(to) else {
            return false;
        };
        return match url.host() {
            Some(Host::Domain("localhost")) => true,
            Some(Host::Ipv4(ip)) => ip == Ipv4Addr::LOCALHOST,
            Some(Host::Ipv6(ip)) => ip.is_loopback(),
            _ => false,
        };
    }
    true
}

pub fn verify(
    header: &str,
    key: &str,
    account_id: &str,
    current: &str,
    last_seq: u64,
    now: OffsetDateTime,
) -> Option<Migration> {
    let key = VerifyingKey::from_bytes(&B64.decode(key).ok()?.try_into().ok()?).ok()?;
    Migration::verify(
        header,
        account_id,
        &normalize(current)?,
        last_seq,
        now,
        |body, sig| {
            let bytes = B64.decode(body).ok()?;
            let signature = Signature::from_slice(&B64.decode(sig).ok()?).ok()?;
            key.verify_strict(&Migration::message(&bytes), &signature)
                .ok()?;
            Some(bytes)
        },
        valid_move,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Move {
    expected_public_url: String,
    migration_seq: i64,
    to_endpoint: String,
    ttl_seconds: u64,
}

#[derive(Deserialize, Serialize)]
pub(super) struct Record {
    pub from_endpoint: String,
    pub to_endpoint: String,
    pub expires_at: i64,
    pub header: String,
    #[serde(default)]
    pub ttl_seconds: u64,
}

#[derive(Clone)]
pub(super) struct Origin {
    scheme: Option<String>,
    authority: Option<String>,
}

impl Origin {
    pub fn of(parts: &Parts) -> Self {
        let header = |name| parts.headers.get(name).and_then(|h| h.to_str().ok());
        let forwarded = |name| {
            header(name)
                .and_then(|value| value.split(',').next())
                .map(str::trim)
                .filter(|value| !value.is_empty())
        };
        Self {
            scheme: forwarded("x-forwarded-proto")
                .map(str::to_ascii_lowercase)
                .or_else(|| parts.uri.scheme_str().map(Into::into)),
            authority: forwarded("x-forwarded-host")
                .or_else(|| parts.uri.authority().map(|a| a.as_str()))
                .or_else(|| header("host"))
                .map(Into::into),
        }
    }

    pub fn serves(&self, endpoint: &str, public_url: &str) -> bool {
        let Some(authority) = &self.authority else {
            return endpoint == public_url;
        };
        let Ok(url) = Url::parse(endpoint) else {
            return false;
        };
        let scheme = self.scheme.as_deref().unwrap_or("http");
        Url::parse(&format!("{scheme}://{authority}"))
            .is_ok_and(|request| request.origin() == url.origin())
    }
}

impl Record {
    fn receipt(&self, seq: i64) -> Result<Json<Value>> {
        Ok(Json(json!({
            "seq": seq,
            "fromEndpoint": self.from_endpoint,
            "toEndpoint": self.to_endpoint,
            "expiresAt": timestamp(self.expires_at)?,
            "signedHeaderValue": self.header
        })))
    }
}

fn resume(conn: &Connection, account: &Account, input: &Move, target: &str) -> Result<Response> {
    let prior: Option<String> = conn.query_row(
        "SELECT endpoint_migration_json FROM accounts WHERE account_id=?",
        [&account.account_id],
        |r| r.get(0),
    )?;
    if let Some(prior) = prior {
        let record: Record = serde_json::from_str(&prior)?;
        if input.migration_seq.checked_add(1) == Some(account.migration_seq)
            && record.from_endpoint == input.expected_public_url
            && record.to_endpoint == target
            && account.public_url == target
            && record.ttl_seconds == input.ttl_seconds
            && record.expires_at > now()
        {
            return Ok(record.receipt(account.migration_seq)?.into_response());
        }
    }
    Err(Error::new(StatusCode::CONFLICT, "stale_endpoint"))
}

pub(super) async fn migrate(auth: Auth, Json(input): Json<Move>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let to_endpoint = normalize(&input.to_endpoint).ok_or(INVALID)?;
        if account.public_url != input.expected_public_url
            || account.migration_seq != input.migration_seq
        {
            return resume(conn, account, &input, &to_endpoint);
        }
        if !valid_move(&account.public_url, &to_endpoint) {
            return Err(INVALID);
        }
        let issued = now();
        let expires = expires_at(issued, input.ttl_seconds)?;
        let seq = account.migration_seq.checked_add(1).ok_or(INTERNAL)?;
        let migration = Migration {
            account_id: account.account_id.clone(),
            from_endpoint: account.public_url.clone(),
            to_endpoint,
            seq: seq.try_into().map_err(|_| INTERNAL)?,
            issued_at: timestamp(issued)?.parse().map_err(|_| INVALID)?,
            expires_at: timestamp(expires)?.parse().map_err(|_| INVALID)?,
        };
        let canonical = migration.canonical();
        let sig = account.key.sign(&Migration::message(canonical.as_bytes()));
        let record = Record {
            ttl_seconds: input.ttl_seconds,
            from_endpoint: migration.from_endpoint,
            to_endpoint: migration.to_endpoint,
            expires_at: expires,
            header: format!("{}.{}", B64.encode(canonical), B64.encode(sig.to_bytes())),
        };
        conn.execute(
            "UPDATE accounts SET public_url=?,public_url_explicit=1,migration_seq=?,
             config_version=config_version+1,endpoint_migration_json=? WHERE account_id=?",
            params![
                record.to_endpoint,
                seq,
                serde_json::to_string(&record)?,
                account.account_id
            ],
        )?;
        Ok((StatusCode::CREATED, record.receipt(seq)?).into_response())
    })
    .await
}
