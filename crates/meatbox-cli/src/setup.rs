use super::*;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use meatbox_harness::T3HarnessAdapter;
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
    #[command(about = "Give this host's Meatbox server its own T3 Code grant")]
    T3 {
        #[arg(
            long,
            help = "Pipe the grant to your own secret store instead of saving it"
        )]
        stdout: bool,
    },
    Server {
        #[arg(long)]
        approve: String,
        #[arg(long)]
        installation_id: String,
        #[arg(long)]
        claim_key: String,
    },
    #[command(about = "Bring an installed Meatbox and the server it runs to this release")]
    Update {
        #[arg(long, help = "Path of the installed executable")]
        binary: PathBuf,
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
        #[arg(long, conflicts_with = "workflow")]
        grant: Option<String>,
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
            Self::T3 { stdout: true } => t3_grant::print(),
            Self::T3 { stdout: false } => t3_grant::install(&state),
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
            } => {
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
                    {
                        return Err("another installation owns the remote service".into());
                    }
                    let from = field(claim, "publicUrl")?;
                    if from != approve && receipt.exists() {
                        return Err("reconcile the previous Serve receipt first".into());
                    }
                    let id = field(claim, "accountId")?;
                    let key = field(claim, "publicKeyEd25519")?;
                    if client.verify_backend(id, key, from).is_ok() {
                        let mut data = meatbox_server::bootstrap::resume_remote(
                            state.join("server"),
                            from,
                            &approve,
                            &installation_id,
                            &claim_key,
                            id,
                            key,
                        )?;
                        data["service"] = json!(unit.status()?);
                        client::save_file(&state, "remote.json", &serde_json::to_vec(&data)?)?;
                        apply(client, plan, &approve, id, key, &approve)?;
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
                let _ = t3_grant::install(&state);
                Ok(data)
            }
            Self::Update { binary } => update::run(client, &state, &binary),
            Self::Publisher {
                url,
                account_id,
                key,
                environment_id,
                workflow,
                grant,
            } => enroll(
                client,
                &url,
                &account_id,
                &key,
                &environment_id,
                workflow,
                grant.as_deref(),
            ),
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
    grant: Option<&str>,
) -> Result<Value> {
    if !url.starts_with("https://") {
        return Err(invalid("publisher enrollment requires HTTPS"));
    }
    check_environment(environment, T3HarnessAdapter::home_environment().as_deref())?;
    let result = enroll_at(client, url, id, key, environment, workflow, grant)?;
    if !workflow {
        install::apply(false)?;
    }
    Ok(result)
}

fn check_environment(requested: &str, local: Option<&str>) -> Result<()> {
    match local {
        Some(local) if local != requested => Err(invalid(format!(
            "this command is for T3 environment {requested}, but this host is {local}; \
             run it on the host it was copied for"
        ))),
        _ => Ok(()),
    }
}

fn granted(session: &Value, environment: &str, workflow: bool) -> bool {
    session["credentialKind"] == "publisher"
        && session["allowedProjectIds"]
            .as_array()
            .is_some_and(|ids| session["allowAllProjects"] == ids.is_empty())
        && session["workflowEnvironmentId"] == json!(workflow.then_some(environment))
}

fn current_publisher(
    client: &Client,
    url: &str,
    id: &str,
    key: &str,
    environment: &str,
    workflow: bool,
) -> Result<bool> {
    let Some(token) = client.saved_publisher_token(id, key)? else {
        return Ok(false);
    };
    let session = match client.destination_session(url, &token, id, key, url) {
        Ok(session) => session,
        Err(error)
            if error
                .downcast_ref::<Failure>()
                .is_some_and(|Failure(_, body)| {
                    matches!(body["status"].as_u64(), Some(401 | 403))
                }) =>
        {
            return Ok(false);
        }
        Err(error) => return Err(error),
    };
    if !granted(&session, environment, workflow) {
        return Ok(false);
    }
    client.refresh_publisher(&session, &token)?;
    Ok(true)
}

fn enroll_at(
    client: &Client,
    url: &str,
    id: &str,
    key: &str,
    environment: &str,
    workflow: bool,
    grant: Option<&str>,
) -> Result<Value> {
    client.identity(url, id, key, url)?;
    let purpose = if workflow {
        "workflow_publisher"
    } else {
        "publisher"
    };
    let result = json!({"enrolled":true,"environmentId":environment,"purpose":purpose});
    if grant.is_some() {
        client.saved_publisher_token(id, key)?;
    } else if current_publisher(client, url, id, key, environment, workflow)? {
        return Ok(result);
    }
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
    if let Some(grant) = grant {
        let response = client.public_post(
            url,
            "/v1/pair/grants/exchange",
            json!({
                "grant": grant, "environmentId": environment,
                "proposedCredentialId": credential, "proposedTokenHash": hash
            }),
        )?;
        if response["status"] != "completed" {
            return Err("publisher enrollment incomplete".into());
        }
    } else {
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
            let result =
                client.public_post(url, &path, json!({"pollSecret":poll,"waitSeconds":25}))?;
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
    }
    let session = client.destination_session(url, &token, id, key, url)?;
    if session["credentialId"] != credential
        || !granted(&session, environment, workflow)
        || grant.is_some() && session["allowedOperations"] != json!(["publish"])
    {
        return Err("publisher grant mismatch".into());
    }
    client.save_publisher(session, token)?;
    Ok(result)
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

    struct Owner {
        url: String,
        token: String,
    }

    impl Owner {
        fn call(&self, path: &str, body: Option<Value>) -> Value {
            let url = format!("{}{path}", self.url);
            let auth = format!("Bearer {}", self.token);
            let response = match body {
                Some(body) => ureq::post(url)
                    .header("x-meatbox-schema-version", "1")
                    .header("authorization", auth)
                    .send_json(body),
                None => ureq::get(url)
                    .header("x-meatbox-schema-version", "1")
                    .header("authorization", auth)
                    .call(),
            };
            response.unwrap().body_mut().read_json().unwrap()
        }

        fn pending(&self, wait: u64) -> Vec<Value> {
            let path = format!("/v1/pair/requests?waitSeconds={wait}");
            self.call(&path, None)["requests"]
                .as_array()
                .unwrap()
                .clone()
        }
    }

    fn profile_path(state: &std::path::Path, id: &str) -> PathBuf {
        client::account_dir(state, id)
            .unwrap()
            .1
            .join("profile.json")
    }

    fn edit_profile(state: &std::path::Path, id: &str, change: impl FnOnce(&mut Value)) {
        let path = profile_path(state, id);
        let mut saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        change(&mut saved);
        client::save_file(
            path.parent().unwrap(),
            "profile.json",
            &serde_json::to_vec(&saved).unwrap(),
        )
        .unwrap();
    }

    async fn start_server(
        dir: &tempfile::TempDir,
    ) -> (
        Owner,
        tokio::task::JoinHandle<std::result::Result<(), meatbox_server::ServiceError>>,
    ) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let service = meatbox_server::Service::open(
            dir.path().join("server"),
            url.clone(),
            true,
            meatbox_server::Webhooks::AllowPrivate,
        )
        .await
        .unwrap();
        let owner = Owner {
            url: url.clone(),
            token: service.bootstrap_token.clone().unwrap(),
        };
        let server = tokio::spawn(service.serve(listener, std::future::pending()));
        (owner, server)
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn grant_enrolls_once_without_a_pair_request_or_secret_output() {
        let dir = tempfile::tempdir().unwrap();
        let (owner, server) = start_server(&dir).await;
        let session = owner.call("/v1/session", None);
        let id = session["accountId"].as_str().unwrap();
        let key = session["publicKeyEd25519"].as_str().unwrap();
        let state = dir.path().join("cli");
        let client = Client::new(state, None, Default::default());
        let grant = owner.call(
            "/v1/pair/grants",
            Some(json!({
                "environmentId":"demo","allowAllProjects":true,"approvedProjectIds":[]
            })),
        );
        let enroll = || {
            enroll_at(
                &client,
                &owner.url,
                id,
                key,
                "demo",
                false,
                grant["grant"].as_str(),
            )
        };
        let output = enroll().unwrap();
        assert_eq!(
            output,
            json!({"enrolled":true,"environmentId":"demo","purpose":"publisher"})
        );
        let token = client.saved_publisher_token(id, key).unwrap().unwrap();
        assert!(!output.to_string().contains(&token));
        let session = client
            .destination_session(&owner.url, &token, id, key, &owner.url)
            .unwrap();
        assert!(granted(&session, "demo", false));
        assert!(enroll().is_err());
        assert!(owner.pending(0).is_empty());
        server.abort();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn publisher_setup_refreshes_a_moved_profile_and_reenrolls_a_revoked_one() {
        let dir = tempfile::tempdir().unwrap();
        let (owner, server) = start_server(&dir).await;
        let url = owner.url.clone();
        let session = owner.call("/v1/session", None);
        let id = session["accountId"].as_str().unwrap();
        let key = session["publicKeyEd25519"].as_str().unwrap();
        let project = owner.call("/v1/projects", Some(json!({"slug":"demo"})))["projectId"].clone();
        let state = dir.path().join("cli");
        let client = Client::new(state.clone(), None, Default::default());
        let enroll = || enroll_at(&client, &url, id, key, "env-demo", true, None);
        let approved = || {
            std::thread::scope(|scope| {
                let enrolling = scope.spawn(enroll);
                let request = owner.pending(30).remove(0);
                let code = meatbox_server::request_code(
                    request["requestId"].as_str().unwrap(),
                    [id, key, &url],
                    request["proposedCredentialId"].as_str().unwrap(),
                    request["proposedTokenHash"].as_str().unwrap(),
                    "workflow_publisher",
                    Some("env-demo"),
                );
                let decision = format!(
                    "/v1/pair/requests/{}/decision",
                    request["requestId"].as_str().unwrap()
                );
                owner.call(
                    &decision,
                    Some(json!({"approve":true,"code":code,"approvedProjectIds":[project]})),
                );
                enrolling.join().unwrap().unwrap();
            });
            let saved: Value =
                serde_json::from_slice(&fs::read(profile_path(&state, id)).unwrap()).unwrap();
            saved
        };
        let first = approved();
        assert_eq!(first["publicUrl"], url);

        edit_profile(&state, id, |saved| {
            saved["publicUrl"] = json!("http://127.0.0.1:1");
        });
        assert_eq!(enroll().unwrap()["purpose"], "workflow_publisher");
        assert!(owner.pending(0).is_empty());
        let moved: Value =
            serde_json::from_slice(&fs::read(profile_path(&state, id)).unwrap()).unwrap();
        assert_eq!(moved["publicUrl"], url);
        assert_eq!(moved["token"], first["token"]);

        let revoke = format!(
            "/v1/credentials/{}/revoke",
            first["credentialId"].as_str().unwrap()
        );
        owner.call(&revoke, Some(json!({})));
        let replaced = approved();
        assert_ne!(replaced["token"], first["token"]);
        assert_eq!(replaced["credentialKind"], "publisher");

        for (field, value) in [
            ("publicKeyEd25519", json!("other")),
            ("credentialKind", json!("owner_device")),
            ("manages", json!(true)),
        ] {
            let original = replaced[field].clone();
            edit_profile(&state, id, |saved| saved[field] = value);
            assert!(enroll().is_err());
            assert!(owner.pending(0).is_empty());
            edit_profile(&state, id, |saved| saved[field] = original);
        }
        server.abort();
    }

    #[test]
    fn publisher_environment_must_match_this_host() {
        for (local, accepted) in [(Some("demo"), true), (None, true), (Some("other"), false)] {
            let result = check_environment("demo", local);
            assert_eq!(result.is_ok(), accepted, "{local:?}");
            if let Err(error) = result {
                let Failure(_, body) = error.downcast_ref::<Failure>().unwrap();
                let message = body["message"].as_str().unwrap();
                assert!(message.contains("demo") && message.contains("other"));
            }
        }
    }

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
