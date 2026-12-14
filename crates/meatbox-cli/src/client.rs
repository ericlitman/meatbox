use super::*;
use meatbox_core::{migration::Migration, routing::Directory};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{fs, io::Write, os::unix::fs::DirBuilderExt, path::Path, time::Duration};
use time::OffsetDateTime;
use ureq::{
    http::Request,
    tls::{RootCerts, TlsConfig},
    Agent,
};
use url::Url;

pub fn field<'a>(data: &'a Value, key: &str) -> Result<&'a str> {
    data[key]
        .as_str()
        .ok_or_else(|| format!("missing {key}").into())
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Profile {
    account_id: String,
    public_key_ed25519: String,
    public_url: String,
    credential_kind: String,
    token: String,
    config: Value,
    #[serde(default)]
    last_migration_seq: u64,
}

fn account_dir(state: &Path, account_id: &str) -> Result<(String, PathBuf)> {
    let hash = hex::encode(Sha256::digest(account_id));
    let dir = state.join("accounts").join(&hash);
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    Ok((hash, dir))
}

impl Profile {
    fn save(&self, state: &Path) -> Result<String> {
        let (hash, dir) = account_dir(state, &self.account_id)?;
        save_file(&dir, "profile.json", &serde_json::to_vec(self)?)?;
        Ok(hash)
    }

    fn load(state: &Path) -> Result<Self> {
        let hash = fs::read_to_string(state.join("active"))
            .map_err(|_| "use meatbox join or set MEATBOX_URL and MEATBOX_TOKEN")?;
        if hash.len() != 64 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
            return Err("invalid active account".into());
        }
        Self::read(&state.join("accounts").join(&hash), &hash)
    }

    fn read(dir: &Path, hash: &str) -> Result<Self> {
        let profile: Self = serde_json::from_slice(&fs::read(dir.join("profile.json"))?)?;
        if hex::encode(Sha256::digest(&profile.account_id)) != hash {
            return Err("account mismatch".into());
        }
        Ok(profile)
    }

    fn locked(state: &Path, account_id: &str) -> Result<(fs::File, Option<Self>)> {
        let (hash, dir) = account_dir(state, account_id)?;
        let lock = fs::File::create(dir.join("profile.lock"))?;
        lock.lock()?;
        let saved = if dir.join("profile.json").exists() {
            Some(Self::read(&dir, &hash)?)
        } else {
            None
        };
        Ok((lock, saved))
    }

    fn migrate(&self, state: &Path, moved: Migration) -> Result<()> {
        let (_lock, saved) = Self::locked(state, &self.account_id)?;
        let mut latest = saved.ok_or("missing profile")?;
        if moved.seq > latest.last_migration_seq {
            latest.public_url = moved.to_endpoint;
            latest.last_migration_seq = moved.seq;
            latest.config["publicUrl"] = json!(latest.public_url);
            latest.save(state)?;
        }
        Ok(())
    }
}

fn short_code(input: &str) -> Option<String> {
    let code: String = input
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .collect();
    (input.len() != 43
        && (8..=16).contains(&code.len())
        && code
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() && !b"ILOUilou".contains(&b)))
    .then_some(code)
}

fn save_file(dir: &Path, name: &str, data: &[u8]) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(data)?;
    file.persist(dir.join(name))?;
    Ok(())
}

pub struct Client {
    state: PathBuf,
    agent: Agent,
}

impl Client {
    pub fn new(state: PathBuf) -> Self {
        let config = Agent::config_builder()
            .tls_config(
                TlsConfig::builder()
                    .root_certs(RootCerts::PlatformVerifier)
                    .build(),
            )
            .http_status_as_error(false)
            .max_redirects(0)
            .timeout_connect(Some(Duration::from_secs(5)))
            .timeout_recv_response(Some(Duration::from_secs(30)))
            .timeout_recv_body(Some(Duration::from_secs(30)))
            .build();
        Self {
            state,
            agent: Agent::new_with_config(config),
        }
    }

    pub fn directory(&self) -> Result<Directory> {
        Ok(serde_json::from_value(self.get("/v1/projects")?)?)
    }

    pub fn get(&self, path: &str) -> Result<Value> {
        self.authenticated(path, None)
    }

    pub fn post(&self, path: &str, body: Value) -> Result<Value> {
        self.authenticated(path, Some(body))
    }

    fn authenticated(&self, path: &str, body: Option<Value>) -> Result<Value> {
        let (url, token, profile) = match (env::var("MEATBOX_URL"), env::var("MEATBOX_TOKEN")) {
            (Ok(url), Ok(token)) => (
                endpoint::normalize(&url).ok_or("invalid MEATBOX_URL")?,
                token,
                None,
            ),
            (Err(_), Err(_)) => {
                let profile = Profile::load(&self.state)?;
                (
                    profile.public_url.clone(),
                    profile.token.clone(),
                    Some(profile),
                )
            }
            _ => return Err("set both MEATBOX_URL and MEATBOX_TOKEN".into()),
        };
        let request = Request::builder()
            .uri(format!("{url}{path}"))
            .header("x-meatbox-schema-version", "1")
            .header("authorization", format!("Bearer {token}"));
        let mut response = match body {
            None => self.agent.run(request.method("GET").body(())?)?,
            Some(body) => self.agent.run(
                request
                    .method("POST")
                    .header("content-type", "application/json")
                    .body(body.to_string())?,
            )?,
        };
        let data = read(&mut response);
        if let Some(saved) = &profile {
            let headers = response.headers();
            match headers.get("x-meatbox-account-id") {
                None if data.is_err() => {}
                Some(id) if id.to_str().ok() == Some(saved.account_id.as_str()) => {
                    if let Some(header) = headers.get("x-meatbox-endpoint-moved") {
                        let moved = endpoint::verify(
                            header.to_str()?,
                            &saved.public_key_ed25519,
                            &saved.account_id,
                            &url,
                            saved.last_migration_seq,
                            OffsetDateTime::now_utc(),
                        )
                        .ok_or("invalid endpoint migration")?;
                        saved.migrate(&self.state, moved)?;
                    }
                }
                _ => return Err("account mismatch".into()),
            }
        }
        data
    }

    pub fn pair(&self, input: &str, device: Option<String>) -> Result<Value> {
        let (url, mut proof) = if input.starts_with("meatbox:") {
            let uri = Url::parse(input)?;
            if uri.host_str() != Some("pair") {
                return Err("invalid pairing URI".into());
            }
            let mut pairs = uri.query_pairs();
            let url = pairs
                .clone()
                .find(|(k, _)| k == "url")
                .ok_or("missing URL")?
                .1;
            let token = pairs.find(|(k, _)| k == "token").ok_or("missing token")?.1;
            (url.into_owned(), json!({"token":token}))
        } else {
            (
                env::var("MEATBOX_URL").unwrap_or_else(|_| format!("http://{DEFAULT_BIND_ADDR}")),
                short_code(input)
                    .map_or_else(|| json!({"token":input}), |code| json!({"shortCode":code})),
            )
        };
        let url = endpoint::normalize(&url).ok_or("invalid pairing URL")?;
        let mut response = self
            .agent
            .post(format!("{url}/v1/pair/inspect"))
            .send_json(&proof)?;
        let offered = read(&mut response)?;
        let Some(device) = device else {
            return Ok(offered);
        };
        if endpoint::normalize(field(&offered, "publicUrl")?).as_deref() != Some(url.as_str()) {
            return Err("pairing endpoint mismatch".into());
        }
        let (_lock, saved) = Profile::locked(&self.state, field(&offered, "accountId")?)?;
        tempfile::NamedTempFile::new_in(&self.state)?;
        if saved
            .as_ref()
            .is_some_and(|saved| saved.credential_kind == "owner_device")
            && field(&offered, "credentialKind")? != "owner_device"
        {
            return Err(
                "account already has a saved owner credential in this state directory; \
                 use a separate --state-dir for non-owner credentials"
                    .into(),
            );
        }
        proof["deviceName"] = json!(device);
        let mut response = self
            .agent
            .post(format!("{url}/v1/pair/exchange"))
            .send_json(&proof)?;
        let mut joined = read(&mut response)?;
        for key in [
            "accountId",
            "publicUrl",
            "publicKeyEd25519",
            "credentialKind",
        ] {
            if field(&joined, key)? != field(&offered, key)? {
                return Err("pairing mismatch".into());
            }
        }
        let mut profile: Profile = serde_json::from_value(joined.clone())?;
        if let Some(saved) = saved.filter(|saved| {
            saved.public_key_ed25519 == profile.public_key_ed25519
                && saved.last_migration_seq > profile.last_migration_seq
        }) {
            profile.public_url = saved.public_url;
            profile.last_migration_seq = saved.last_migration_seq;
            profile.config["publicUrl"] = json!(profile.public_url);
        }
        let hash = profile.save(&self.state)?;
        save_file(&self.state, "active", hash.as_bytes())?;
        joined
            .as_object_mut()
            .ok_or("invalid exchange")?
            .remove("token");
        Ok(joined)
    }
}

fn read(response: &mut ureq::http::Response<ureq::Body>) -> Result<Value> {
    let status = response.status();
    if !status.is_success() {
        let body = response
            .body_mut()
            .read_json::<Value>()
            .unwrap_or(Value::Null);
        return Err(json!({"status":status.as_u16(),"code":body["code"]})
            .to_string()
            .into());
    }
    Ok(response.body_mut().read_json()?)
}
