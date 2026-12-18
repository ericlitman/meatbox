use super::*;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use serve_config::{Mapping, Proposal, BACKEND, RECEIPT};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    net::TcpListener,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
};

#[derive(Subcommand)]
pub enum Setup {
    Inspect,
    Https {
        #[arg(long)]
        approve: String,
        #[arg(long)]
        account_id: String,
        #[arg(long)]
        key: String,
        #[arg(long)]
        current: String,
    },
    RemoveHttps,
    Server {
        #[arg(long)]
        approve: String,
        #[arg(long)]
        installation_id: String,
        #[arg(long)]
        claim_key: String,
        #[arg(long)]
        version: String,
    },
    Publisher {
        #[arg(long)]
        url: String,
        #[arg(long)]
        account_id: String,
        #[arg(long)]
        key: String,
        #[arg(long)]
        environment_id: String,
        #[arg(long)]
        workflow: bool,
    },
}

impl Setup {
    pub fn execute(self, client: &Client) -> Result<Value> {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&client.state)?;
        let state = client.state.canonicalize()?;
        let lock = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(state.join("setup.lock"))?;
        lock.try_lock()?;
        let receipt = state.join(RECEIPT);
        match self {
            Self::Inspect => {
                let plan = Proposal::discover()?;
                Ok(
                    json!({"url":plan.mapping.url(),"backend":BACKEND,"visibility":"tailnet only","reuse":plan.reuse}),
                )
            }
            Self::RemoveHttps => {
                if receipt.exists() {
                    let mapping: Mapping = serde_json::from_slice(&fs::read(&receipt)?)?;
                    serve_config::remove(&mapping)?;
                    fs::remove_file(receipt)?;
                }
                Ok(json!({"removed":true}))
            }
            Self::Https {
                approve,
                account_id,
                key,
                current,
            } => {
                let plan = Proposal::discover()?;
                apply(client, plan, &approve, &account_id, &key, &current)?;
                Ok(json!({"url":approve}))
            }
            Self::Server {
                approve,
                installation_id,
                claim_key,
                version,
            } => {
                if version != env!("CARGO_PKG_VERSION") {
                    return Err("wrong Meatbox version".into());
                }
                let unit = service::Unit::prepare(&state)?;
                let plan = Proposal::discover()?;
                if approve != plan.mapping.url() {
                    return Err("review the current Serve proposal".into());
                }
                let file = state.join("remote.json");
                if file.exists() {
                    let saved: Value = serde_json::from_slice(&fs::read(&file)?)?;
                    let claim = &saved["claim"];
                    if claim["installationId"] != installation_id
                        || claim["claimPublicKey"] != claim_key
                        || claim["publicUrl"] != approve
                    {
                        return Err("another installation owns the remote service".into());
                    }
                    let id = field(claim, "accountId")?;
                    let key = field(claim, "publicKeyEd25519")?;
                    if client.verify_backend(id, key, &approve).is_ok() {
                        let mut data = meatbox_server::bootstrap::resume_remote(
                            state.join("server"),
                            &approve,
                            &installation_id,
                            &claim_key,
                            id,
                            key,
                        )?;
                        data["service"] = json!(unit.status()?);
                        apply(client, plan, &approve, id, key, &approve)?;
                        client::save_file(&state, "remote.json", &serde_json::to_vec(&data)?)?;
                        return Ok(data);
                    }
                }
                let listener = TcpListener::bind(DEFAULT_BIND_ADDR)?;
                if plan.reuse && !file.exists() {
                    return Err("cannot verify an existing proxy for a new installation".into());
                }
                let mut data = meatbox_server::bootstrap::remote(
                    state.join("server"),
                    approve.clone(),
                    installation_id,
                    claim_key,
                )?;
                client::save_file(&state, "remote.json", &serde_json::to_vec(&data)?)?;
                drop(listener);
                data["service"] = json!(unit.start(&state)?);
                client::save_file(&state, "remote.json", &serde_json::to_vec(&data)?)?;
                let claim = &data["claim"];
                let expires = claim["expiresAt"].as_i64().ok_or("invalid claim")?;
                while std::net::TcpStream::connect(DEFAULT_BIND_ADDR).is_err() {
                    if time::OffsetDateTime::now_utc().unix_timestamp() >= expires {
                        return Err("service did not start before claim expired".into());
                    }
                    thread::sleep(Duration::from_millis(100));
                }
                apply(
                    client,
                    plan,
                    &approve,
                    field(claim, "accountId")?,
                    field(claim, "publicKeyEd25519")?,
                    &approve,
                )?;
                Ok(data)
            }
            Self::Publisher {
                url,
                account_id,
                key,
                environment_id,
                workflow,
            } => enroll(client, &url, &account_id, &key, &environment_id, workflow),
        }
    }
}

fn apply(
    client: &Client,
    plan: Proposal,
    url: &str,
    id: &str,
    key: &str,
    current: &str,
) -> Result<()> {
    let owned = !plan.reuse;
    let file = client.state.join(RECEIPT);
    if owned && file.exists() {
        return Err("reconcile the previous Serve receipt first".into());
    }
    client.verify_backend(id, key, current)?;
    let mapping = plan.apply(url, &client.state)?;
    if let Err(error) = client.identity(url, id, key, current) {
        if owned {
            serve_config::remove(&mapping)?;
            fs::remove_file(file)?;
        }
        return Err(error);
    }
    Ok(())
}

fn enroll(
    client: &Client,
    url: &str,
    id: &str,
    key: &str,
    environment: &str,
    workflow: bool,
) -> Result<Value> {
    if !url.starts_with("https://") {
        return Err(invalid("publisher enrollment requires HTTPS"));
    }
    client.identity(url, id, key, url)?;
    let (_, dir) = client::account_dir(&client.state, id)?;
    if dir.join("profile.json").exists() {
        return Err("profile exists, use a separate --state-dir".into());
    }
    let purpose = if workflow {
        "workflow_publisher"
    } else {
        "publisher"
    };
    let credential = format!(
        "cred_{}",
        B64.encode(secret_bytes::<16>().map_err(|_| "credential generation failed")?)
    );
    let secret = || {
        secret_bytes::<32>()
            .map(|bytes| B64.encode(bytes))
            .map_err(|_| "secret generation failed")
    };
    let token = format!("mbx_publisher_{credential}.{}", secret()?);
    let hash = hex::encode(Sha256::digest(&token));
    let poll = secret()?;
    let request = client.public_post(
        url,
        "/v1/pair/requests",
        json!({
            "deviceName": format!("T3 {environment}"),
            "purpose": purpose,
            "environmentId": environment,
            "proposedCredentialId": credential,
            "proposedTokenHash": hash,
            "pollSecretHash": hex::encode(Sha256::digest(&poll))
        }),
    )?;
    let code = comparison(
        &request,
        [id, key, url],
        &credential,
        &hash,
        purpose,
        environment,
    )?;
    println!(
        "{}",
        json!({"requestId":request["requestId"],"code":code,"purpose":purpose,"environmentId":environment})
    );
    io::stdout().flush()?;
    let path = format!(
        "/v1/pair/requests/{}/status",
        segment(field(&request, "requestId")?)
    );
    loop {
        let result = client.public_post(url, &path, json!({"pollSecret":poll,"waitSeconds":25}))?;
        match field(&result, "status")? {
            "pending" => continue,
            "approved" => break,
            _ => return Err("publisher enrollment denied".into()),
        }
    }
    client.identity(url, id, key, url)?;
    let completion =
        client.public_post(url, &path, json!({"pollSecret":poll,"proposedToken":token}));
    if completion.is_ok_and(|v| v["status"] != "completed") {
        return Err("publisher enrollment incomplete".into());
    }
    let session = client.destination_session(url, &token, id, key)?;
    if session["credentialId"] != credential
        || session["credentialKind"] != "publisher"
        || session["allowAllProjects"] != false
        || session["allowedProjectIds"]
            .as_array()
            .is_none_or(Vec::is_empty)
        || session["workflowEnvironmentId"] != json!(workflow.then_some(environment))
    {
        return Err("publisher grant mismatch".into());
    }
    client.save_publisher(session, token)?;
    if !workflow {
        install::apply(false)?;
    }
    Ok(json!({"enrolled":true,"environmentId":environment,"purpose":purpose}))
}

fn comparison(
    request: &Value,
    pins: [&str; 3],
    credential: &str,
    hash: &str,
    purpose: &str,
    environment: &str,
) -> Result<String> {
    let code = meatbox_server::request_code(
        field(request, "requestId")?,
        pins,
        credential,
        hash,
        purpose,
        Some(environment),
    );
    if request["code"] != code {
        return Err("publisher comparison code mismatch".into());
    }
    Ok(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn comparison_code_is_derived_from_the_local_proposal() {
        let pins = ["acct_example", "key", "https://example.invalid"];
        let hash = "0".repeat(64);
        let code = meatbox_server::request_code(
            "pair_example",
            pins,
            "cred_example",
            &hash,
            "publisher",
            Some("env"),
        );
        for (served, accepted) in [(code.as_str(), true), ("RFR9G7QM", false)] {
            let request = json!({"requestId":"pair_example","code":served});
            let result = comparison(&request, pins, "cred_example", &hash, "publisher", "env");
            assert_eq!(result.ok(), accepted.then(|| code.clone()));
        }
    }
}
