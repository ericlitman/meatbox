use super::*;
use meatbox_harness::T3HarnessAdapter;
use meatbox_server::{t3_credentials, verify_t3_grant};
use rusqlite::{Connection, OpenFlags};
use std::{path::Path, process::Command};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

pub fn print() -> Result<Value> {
    if io::stdout().is_terminal() {
        return Err(invalid(
            "pipe --stdout into the server's secret store, not a terminal",
        ));
    }
    issue(|_| Ok(()))
}

pub fn install(state: &Path) -> Result<Value> {
    let account: String = Connection::open_with_flags(
        state.join("server/meatbox.sqlite3"),
        OpenFlags::SQLITE_OPEN_READ_ONLY,
    )?
    .query_row("SELECT account_id FROM accounts", [], |row| row.get(0))?;
    let grant = issue(|grant| store(state, &account, &grant.to_string()))?;
    Ok(
        json!({"configured":true,"environmentId":grant["environmentId"],
        "expiresAt":grant["expiresAt"]}),
    )
}

fn store(state: &Path, account: &str, grant: &str) -> Result<()> {
    if !cfg!(target_os = "macos") {
        return service::Unit::prepare(state)?.store_t3_grant(state, grant);
    }
    let service = t3_credentials::KEYCHAIN_SERVICE;
    let secret = hex::encode(grant);
    service::pipe(
        Command::new("/usr/bin/security").arg("-i"),
        &format!("add-generic-password -U -s \"{service}\" -a \"{account}\" -X {secret}\n"),
    )
}

fn t3(args: &[&str]) -> Result<Vec<u8>> {
    let output = Command::new("t3")
        .args(["auth", "session"])
        .args(args)
        .output()?;
    if !output.status.success() {
        return Err("T3 Code could not change its sessions".into());
    }
    Ok(output.stdout)
}

fn issue(save: impl FnOnce(&Value) -> Result<()>) -> Result<Value> {
    let environment = T3HarnessAdapter::home_environment();
    let endpoint = T3HarnessAdapter::home_mcp_endpoint();
    let (Some(environment), Some(endpoint)) = (environment, endpoint) else {
        return Err("open T3 Code on this host and try again".into());
    };
    let session: Value = serde_json::from_slice(&t3(&[
        "issue",
        "--subject",
        "mcp-client",
        "--label",
        "Meatbox server",
        "--scope",
        "orchestration:read",
        "--scope",
        "orchestration:operate",
        "--ttl",
        "30d",
        "--json",
    ])?)?;
    let id = field(&session, "sessionId")?;
    let result = grant(&session, &environment, &endpoint).and_then(|grant| {
        save(&grant)?;
        Ok(grant)
    });
    if result.is_err() {
        let _ = t3(&["revoke", id]);
    }
    result
}

fn grant(session: &Value, environment: &str, endpoint: &str) -> Result<Value> {
    let expires = OffsetDateTime::parse(field(session, "expiresAt")?, &Rfc3339)?;
    let mut uuid = secret_bytes::<16>().map_err(|_| "grant generation failed")?;
    uuid[6] = uuid[6] & 0x0f | 0x40;
    uuid[8] = uuid[8] & 0x3f | 0x80;
    let id = hex::encode(uuid);
    let generation = [&id[..8], &id[8..12], &id[12..16], &id[16..20], &id[20..]].join("-");
    let grant = json!({
        "environmentId": environment, "endpoint": endpoint,
        "token": field(session, "token")?, "expiresAt": expires.unix_timestamp(),
        "grantGeneration": generation,
    });
    let parsed =
        t3_credentials::Grant::read(grant.to_string().as_bytes()).ok_or("invalid T3 grant")?;
    verify_t3_grant(parsed)?;
    Ok(grant)
}
