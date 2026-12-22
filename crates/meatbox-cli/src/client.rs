use super::*;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use ed25519_dalek::{Signature, VerifyingKey};
use meatbox_core::{migration::Migration, routing::Directory, IdempotencyKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    time::{Duration, Instant},
};
use time::OffsetDateTime;
use ureq::{
    http::{Request, Response},
    tls::{RootCerts, TlsConfig},
    Agent, AsSendBody, Body,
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
    manages: bool,
    token: String,
    config: Value,
    #[serde(default)]
    etag: Option<String>,
    #[serde(default)]
    stale: bool,
    #[serde(skip)]
    env_cache: Option<String>,
    #[serde(skip)]
    revalidated: bool,
    #[serde(default)]
    last_migration_seq: u64,
    #[serde(default)]
    credential_id: String,
}

const LOCK_POLL: Duration = Duration::from_millis(10);

fn acquire(lock: &fs::File, deadline: Option<Instant>) -> Result<()> {
    let Some(deadline) = deadline else {
        return Ok(lock.lock()?);
    };
    loop {
        match lock.try_lock() {
            Ok(()) => return Ok(()),
            Err(fs::TryLockError::WouldBlock) if Instant::now() < deadline => {
                std::thread::sleep(LOCK_POLL)
            }
            Err(fs::TryLockError::WouldBlock) => return Err("deadline exceeded".into()),
            Err(fs::TryLockError::Error(error)) => return Err(error.into()),
        }
    }
}

pub(super) fn account_dir(state: &Path, account_id: &str) -> Result<(String, PathBuf)> {
    let hash = hex::encode(Sha256::digest(account_id));
    let dir = state.join("accounts").join(&hash);
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    Ok((hash, dir))
}

impl Profile {
    fn request(&self, method: &str, path: &str) -> ureq::http::request::Builder {
        Request::builder()
            .method(method)
            .uri(format!("{}{path}", self.public_url))
            .header("x-meatbox-schema-version", "1")
            .header("authorization", format!("Bearer {}", self.token))
    }

    fn save(&self, state: &Path) -> Result<String> {
        let (hash, dir) = account_dir(state, &self.account_id)?;
        if let Some(cache) = &self.env_cache {
            let mut data = json!(self);
            data["token"] = json!("");
            save_file(&dir, cache, &serde_json::to_vec(&data)?)?;
        } else {
            save_file(&dir, "profile.json", &serde_json::to_vec(self)?)?;
        }
        Ok(hash)
    }

    fn load(state: &Path, account: Option<&AccountId>) -> Result<Self> {
        if let Some(account) = account {
            let hash = hex::encode(Sha256::digest(account.as_str()));
            let dir = state.join("accounts").join(&hash);
            if dir.join("profile.json").exists() {
                return Self::read(&dir, &hash);
            }
        }
        let profile = Self::from_env(state)?;
        match (profile, account) {
            (Some(profile), Some(account))
                if !profile.account_id.is_empty() && profile.account_id != account.as_str() =>
            {
                Err(Failure(5, json!({"code":"account_mismatch"})).into())
            }
            (Some(profile), _) => Ok(profile),
            (None, Some(_)) => Err(Failure(5, json!({"code":"account_unknown"})).into()),
            (None, None) => {
                let hash = fs::read_to_string(state.join("active"))
                    .map_err(|_| "use meatbox join or set MEATBOX_URL and MEATBOX_TOKEN")?;
                if hash.len() != 64 || !hash.bytes().all(|c| c.is_ascii_hexdigit()) {
                    return Err("invalid active account".into());
                }
                Self::read(&state.join("accounts").join(&hash), &hash)
            }
        }
    }

    fn from_env(state: &Path) -> Result<Option<Self>> {
        match (env::var("MEATBOX_URL"), env::var("MEATBOX_TOKEN")) {
            (Ok(url), Ok(token)) => {
                let url =
                    endpoint::normalize(&url).ok_or_else(|| invalid("invalid MEATBOX_URL"))?;
                let cache = format!(
                    "config-{}.json",
                    hex::encode(Sha256::digest(format!("{url}\n{token}")))
                );
                if let Ok(dirs) = fs::read_dir(state.join("accounts")) {
                    for dir in dirs {
                        let path = dir?.path().join(&cache);
                        if path.is_file() {
                            let mut profile: Self = serde_json::from_slice(&fs::read(path)?)?;
                            profile.token = token;
                            profile.env_cache = Some(cache);
                            return Ok(Some(profile));
                        }
                    }
                }
                Ok(Some(Self {
                    public_url: url,
                    token,
                    env_cache: Some(cache),
                    revalidated: false,
                    account_id: String::new(),
                    public_key_ed25519: String::new(),
                    credential_kind: String::new(),
                    manages: false,
                    last_migration_seq: 0,
                    credential_id: String::new(),
                    etag: None,
                    stale: true,
                    config: Value::Null,
                }))
            }
            (Err(env::VarError::NotPresent), Err(env::VarError::NotPresent)) => Ok(None),
            _ => Err(invalid("set both MEATBOX_URL and MEATBOX_TOKEN")),
        }
    }

    fn read(dir: &Path, hash: &str) -> Result<Self> {
        let path = dir.join("profile.json");
        if fs::metadata(&path)?.permissions().mode() & 0o077 != 0 {
            return Err("profile.json must have mode 0600".into());
        }
        let profile: Self = serde_json::from_slice(&fs::read(path)?)?;
        if hex::encode(Sha256::digest(&profile.account_id)) != hash {
            return Err("account mismatch".into());
        }
        Ok(profile)
    }

    fn publisher(saved: Option<Self>, id: &str, key: &str) -> Result<Option<Self>> {
        match saved {
            Some(saved)
                if saved.account_id != id
                    || saved.public_key_ed25519 != key
                    || saved.credential_kind != "publisher"
                    || saved.manages
                    || !saved.token.starts_with("mbx_publisher_") =>
            {
                Err("profile exists, use a separate --state-dir".into())
            }
            saved => Ok(saved),
        }
    }

    fn locked(
        state: &Path,
        account_id: &str,
        deadline: Option<Instant>,
    ) -> Result<(fs::File, Option<Self>)> {
        let (hash, dir) = account_dir(state, account_id)?;
        let lock = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(dir.join("profile.lock"))?;
        acquire(&lock, deadline)?;
        let saved = if dir.join("profile.json").exists() {
            Some(Self::read(&dir, &hash)?)
        } else {
            None
        };
        Ok((lock, saved))
    }

    fn persist(
        &mut self,
        state: &Path,
        moved: Option<Migration>,
        deadline: Option<Instant>,
    ) -> Result<()> {
        if self.env_cache.is_some() {
            return self.save(state).map(drop);
        }
        let (_lock, saved) = Self::locked(state, &self.account_id, deadline)?;
        let mut latest = saved.ok_or("missing profile")?;
        if latest.token == self.token {
            latest.config = self.config.clone();
            latest.etag = self.etag.clone();
            latest.stale = self.stale;
            latest.credential_id = self.credential_id.clone();
        }
        if let Some(moved) = moved.filter(|moved| moved.seq > latest.last_migration_seq) {
            latest.public_url = moved.to_endpoint;
            latest.last_migration_seq = moved.seq;
            latest.stale = true;
            latest.etag = None;
        }
        if latest.config.is_object() {
            latest.config["publicUrl"] = json!(latest.public_url);
        }
        latest.save(state)?;
        latest.revalidated = self.revalidated && latest.token == self.token;
        *self = latest;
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

pub fn idempotency_key() -> Result<IdempotencyKey> {
    let mut bytes = [0; 16];
    fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(format!("key_{}", hex::encode(bytes)).parse()?)
}

pub fn save_file(dir: &Path, name: &str, data: &[u8]) -> Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(data)?;
    file.as_file().sync_all()?;
    file.persist(dir.join(name))?;
    fs::File::open(dir)?.sync_all()?;
    Ok(())
}

pub struct Client {
    pub t3: meatbox_harness::T3HarnessAdapter,
    pub state: PathBuf,
    expected_account: Option<AccountId>,
    deadline: std::sync::Mutex<Option<Instant>>,
    profile: std::sync::Mutex<Option<Profile>>,
    agent: std::sync::LazyLock<Agent>,
}

impl Client {
    pub fn new(
        state: PathBuf,
        expected_account: Option<AccountId>,
        t3: meatbox_harness::T3HarnessAdapter,
    ) -> Self {
        Self {
            state,
            t3,
            expected_account,
            deadline: Default::default(),
            profile: Default::default(),
            agent: std::sync::LazyLock::new(|| {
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
                Agent::new_with_config(config)
            }),
        }
    }

    fn profile(&self) -> Result<std::sync::MutexGuard<'_, Option<Profile>>> {
        let mut saved = self.profile.lock().unwrap();
        if saved.is_none() {
            *saved = Some(Profile::load(&self.state, self.expected_account.as_ref())?);
        }
        Ok(saved)
    }

    pub fn check_config(&self, online: bool) -> Result<Value> {
        if !self.state.join("active").exists() && env::var_os("MEATBOX_TOKEN").is_none() {
            return Ok(Value::Null);
        }
        if online {
            return self.config();
        }
        Ok(self.profile()?.as_ref().unwrap().config.clone())
    }

    pub fn snapshot(&self) -> Result<Value> {
        {
            let saved = self.profile()?;
            let profile = saved.as_ref().unwrap();
            if !profile.stale && !profile.config.is_null() {
                return Ok(profile.config.clone());
            }
        }
        self.get("/v1/config")
    }

    pub fn config(&self) -> Result<Value> {
        {
            let saved = self.profile()?;
            let profile = saved.as_ref().unwrap();
            if profile.revalidated && !profile.stale {
                return Ok(profile.config.clone());
            }
        }
        self.get("/v1/config")
    }

    pub fn account(&self) -> Result<AccountId> {
        let known = self.profile()?.as_ref().unwrap().account_id.clone();
        if known.is_empty() {
            Ok(field(&self.config()?, "accountId")?.parse()?)
        } else {
            Ok(known.parse()?)
        }
    }

    pub fn credential_id(&self) -> Result<String> {
        let known = self.profile()?.as_ref().unwrap().credential_id.clone();
        if !known.is_empty() {
            return Ok(known);
        }
        Ok(field(&self.get("/v1/session")?, "credentialId")?.to_owned())
    }

    pub fn has_account(&self) -> bool {
        (self.state.join("active").is_file()
            || (env::var_os("MEATBOX_URL").is_some() && env::var_os("MEATBOX_TOKEN").is_some()))
            && self.profile().is_ok()
    }

    pub fn set_deadline(&self, deadline: Option<Instant>) {
        *self.deadline.lock().unwrap() = deadline;
    }

    fn send<S: AsSendBody>(&self, request: Request<S>) -> Result<Response<Body>> {
        let Some(deadline) = *self.deadline.lock().unwrap() else {
            return Ok(self.agent.run(request)?);
        };
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .filter(|left| !left.is_zero())
            .ok_or("deadline exceeded")?;
        let request = self
            .agent
            .configure_request(request)
            .timeout_global(Some(remaining))
            .build();
        Ok(self.agent.run(request)?)
    }

    pub fn store(&self) -> Result<AccountStore> {
        let account = self.account()?;
        let (_, dir) = account_dir(&self.state, account.as_str())?;
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir.join("conversations"))?;
        Ok(AccountStore::open(&self.state, account)?)
    }

    pub fn directory(&self) -> Result<Directory> {
        Ok(serde_json::from_value(self.config()?)?)
    }

    pub fn get(&self, path: &str) -> Result<Value> {
        self.authenticated("GET", path, None, None)
    }

    pub fn post(&self, path: &str, body: Value) -> Result<Value> {
        self.authenticated("POST", path, Some(body), None)
    }

    pub fn put(&self, path: &str, body: Value) -> Result<Value> {
        self.authenticated("PUT", path, Some(body), None)
    }

    pub fn upload(&self, id: &str, file: fs::File) -> Result<Value> {
        self.authenticated(
            "PUT",
            &format!("/v1/uploads/{}", segment(id)),
            None,
            Some(file),
        )
    }

    pub fn blob(&self, digest: &meatbox_core::ContentDigest) -> Result<impl Read> {
        let account = self.account()?;
        let profile = self.profile()?;
        let saved = profile.as_ref().unwrap();
        let path = format!("/v1/blobs/{}", &digest.as_str()[7..]);
        let request = self
            .agent
            .configure_request(saved.request("GET", &path).body(())?)
            .timeout_recv_body(None)
            .build();
        let mut response = self.send(request)?;
        if !response.status().is_success() {
            read(&mut response)?;
        }
        if response.status() != 200
            || response
                .headers()
                .get("x-meatbox-account-id")
                .is_none_or(|id| id != account.as_str())
        {
            return Err("invalid blob response".into());
        }
        Ok(response.into_body().into_reader())
    }

    fn authenticated(
        &self,
        method: &str,
        path: &str,
        body: Option<Value>,
        file: Option<fs::File>,
    ) -> Result<Value> {
        let unverified = self.profile()?.as_ref().unwrap().account_id.is_empty();
        if method != "GET" && unverified && self.expected_account.is_some() {
            self.get("/v1/config")?;
        }
        let mut profile = self.profile()?;
        let saved = profile.as_mut().unwrap();
        let mut request = saved.request(method, path);
        let config = path == "/v1/config";
        if config {
            if let Some(etag) = &saved.etag {
                request = request.header("if-none-match", etag);
            }
        }
        let mut response = if let Some(file) = file {
            self.send(request.body(file)?)?
        } else if let Some(body) = body {
            if let Some(key) = body["idempotencyKey"].as_str() {
                request = request.header("idempotency-key", key);
            }
            self.send(
                request
                    .header("content-type", "application/json")
                    .body(body.to_string())?,
            )?
        } else {
            self.send(request.body(())?)?
        };
        let data = if config && response.status() == 304 {
            Ok(saved.config.clone())
        } else {
            read(&mut response)
        };
        let headers = response.headers();
        let account = match headers.get("x-meatbox-account-id") {
            None if data.is_err() => return data,
            None => return Err("missing account".into()),
            Some(account) => account.to_str()?,
        };
        if self
            .expected_account
            .as_ref()
            .is_some_and(|expected| expected.as_str() != account)
        {
            return Err(Failure(5, json!({"code":"account_mismatch"})).into());
        }
        if saved.account_id.is_empty() {
            saved.account_id = account.to_owned();
        } else if saved.account_id != account {
            return Err("account mismatch".into());
        }
        let mut changed = false;
        if let (true, Ok(data)) = (config, &data) {
            if data["accountId"] != account {
                return Err("config account mismatch".into());
            }
            saved.etag = Some(
                headers
                    .get("etag")
                    .ok_or("missing ETag")?
                    .to_str()?
                    .to_owned(),
            );
            saved.config = data.clone();
            saved.stale = false;
            saved.revalidated = true;
            changed = true;
        } else if !saved.stale
            && headers
                .get("x-meatbox-config-version")
                .and_then(|h| h.to_str().ok()?.parse::<u64>().ok())
                != saved.config["configVersion"].as_u64()
        {
            saved.stale = true;
            changed = true;
        }
        if let (true, Ok(data)) = (path == "/v1/session", &data) {
            let id = field(data, "credentialId")?;
            if saved.credential_id != id {
                saved.credential_id = id.to_owned();
                changed = true;
            }
        }
        let moved = headers
            .get("x-meatbox-endpoint-moved")
            .filter(|_| saved.env_cache.is_none())
            .and_then(|header| header.to_str().ok())
            .and_then(|header| {
                endpoint::verify(
                    header,
                    &saved.public_key_ed25519,
                    &saved.account_id,
                    &saved.public_url,
                    saved.last_migration_seq,
                    OffsetDateTime::now_utc(),
                )
            });
        if let Some(migration) = &moved {
            self.identity(
                &migration.to_endpoint,
                &saved.account_id,
                &saved.public_key_ed25519,
                &migration.to_endpoint,
            )?;
            self.destination_session(
                &migration.to_endpoint,
                &saved.token,
                &saved.account_id,
                &saved.public_key_ed25519,
                &migration.to_endpoint,
            )?;
        }
        if changed || moved.is_some() {
            let deadline = self.deadline.lock().unwrap().map(|_| Instant::now());
            if let Err(error) = saved.persist(&self.state, moved, deadline) {
                eprintln!("warning: failed to save account state: {error}");
            }
        }
        data
    }

    pub fn identity(&self, url: &str, account: &str, key: &str, advertised: &str) -> Result<Value> {
        if !endpoint::valid_target(url) {
            return Err(invalid(
                "a normalized HTTPS or loopback endpoint is required",
            ));
        }
        self.challenge(url, account, key, advertised)
    }

    pub fn verify_backend(&self, account: &str, key: &str, advertised: &str) -> Result<()> {
        self.challenge(crate::serve_config::BACKEND, account, key, advertised)?;
        Ok(())
    }

    fn challenge(&self, url: &str, account: &str, key: &str, advertised: &str) -> Result<Value> {
        let challenge =
            B64.encode(secret_bytes::<32>().map_err(|_| "challenge generation failed")?);
        let data = self.public_post(url, "/v1/identity", json!({"challenge":challenge}))?;
        if data["accountId"] != account
            || data["publicKeyEd25519"] != key
            || data["publicUrl"] != advertised
            || data["challenge"] != challenge
        {
            return Err("endpoint identity mismatch".into());
        }
        let verifier =
            VerifyingKey::from_bytes(&B64.decode(key)?.try_into().map_err(|_| "invalid pin")?)?;
        let message = format!("meatbox-identity-v1\n{account}\n{key}\n{advertised}\n{challenge}");
        verifier.verify_strict(
            message.as_bytes(),
            &Signature::from_slice(&B64.decode(field(&data, "signature")?)?)?,
        )?;
        Ok(data)
    }

    pub fn public_post(&self, url: &str, path: &str, body: Value) -> Result<Value> {
        let request = Request::post(format!("{url}{path}"))
            .header("content-type", "application/json")
            .body(body.to_string())?;
        read(&mut self.send(request)?)
    }

    pub fn destination_session(
        &self,
        url: &str,
        token: &str,
        account: &str,
        key: &str,
        advertised: &str,
    ) -> Result<Value> {
        let request = Request::get(format!("{url}/v1/session"))
            .header("x-meatbox-schema-version", "1")
            .header("authorization", format!("Bearer {token}"))
            .body(())?;
        let session = read(&mut self.send(request)?)?;
        if session["accountId"] != account
            || session["publicKeyEd25519"] != key
            || session["publicUrl"] != advertised
        {
            return Err("destination session mismatch".into());
        }
        Ok(session)
    }

    pub fn migrate(&self, url: String, ttl: u64) -> Result<Value> {
        let url = endpoint::normalize(&url).ok_or("invalid URL")?;
        let saved_url = {
            let profile = self.profile()?;
            let profile = profile.as_ref().unwrap();
            profile
                .env_cache
                .is_none()
                .then(|| profile.public_url.clone())
        };
        let session = self.get("/v1/session")?;
        let account = field(&session, "accountId")?;
        let key = field(&session, "publicKeyEd25519")?;
        let live = field(&session, "publicUrl")?;
        let live_seq = session["migrationSeq"]
            .as_u64()
            .ok_or("missing migrationSeq")?;
        {
            let profile = self.profile()?;
            let profile = profile.as_ref().unwrap();
            if profile.env_cache.is_none()
                && (profile.public_key_ed25519 != key || profile.account_id != account)
            {
                return Err("account pin mismatch".into());
            }
        }
        let (current, seq) = match saved_url {
            Some(saved) if saved != url && live == url => (
                saved,
                live_seq.checked_sub(1).ok_or("invalid migrationSeq")?,
            ),
            Some(saved) if saved != url && live != saved => {
                return Err("endpoint changed since this profile was saved".into());
            }
            _ => (live.to_owned(), live_seq),
        };
        let advertised = if live == url { &url } else { &current };
        let token = self.profile()?.as_ref().unwrap().token.clone();
        self.identity(&url, account, key, advertised)?;
        self.destination_session(&url, &token, account, key, advertised)?;
        let result = self.post(
            "/v1/endpoint-migration",
            json!({"toEndpoint":url,"ttlSeconds":ttl,
            "expectedPublicUrl":current,"migrationSeq":seq}),
        )?;
        self.identity(&url, account, key, &url)?;
        self.destination_session(&url, &token, account, key, &url)?;
        let migration = endpoint::verify(
            field(&result, "signedHeaderValue")?,
            key,
            account,
            &current,
            seq,
            OffsetDateTime::now_utc(),
        )
        .filter(|migration| migration.to_endpoint == url)
        .ok_or("invalid migration receipt")?;
        let mut profile = self.profile()?;
        let saved = profile.as_mut().unwrap();
        if saved.env_cache.is_none() {
            let deadline = self.deadline.lock().unwrap().map(|_| Instant::now());
            saved.persist(&self.state, Some(migration), deadline)?;
        }
        Ok(result)
    }

    pub fn saved_publisher_token(&self, id: &str, key: &str) -> Result<Option<String>> {
        let (_lock, saved) = Profile::locked(&self.state, id, None)?;
        Ok(Profile::publisher(saved, id, key)?.map(|profile| profile.token))
    }

    pub fn refresh_publisher(&self, session: &Value, token: &str) -> Result<()> {
        let id = field(session, "accountId")?;
        let (_lock, saved) = Profile::locked(&self.state, id, None)?;
        let mut profile = Profile::publisher(saved, id, field(session, "publicKeyEd25519")?)?
            .filter(|profile| profile.token == token)
            .ok_or("publisher profile changed")?;
        profile.public_url = field(session, "publicUrl")?.to_owned();
        profile.last_migration_seq = session["migrationSeq"]
            .as_u64()
            .ok_or("missing migrationSeq")?;
        profile.stale = true;
        profile.etag = None;
        if profile.config.is_object() {
            profile.config["publicUrl"] = json!(profile.public_url);
        }
        profile.save(&self.state)?;
        Ok(())
    }

    pub fn save_publisher(&self, session: Value, token: String) -> Result<()> {
        let id = field(&session, "accountId")?;
        let (_lock, saved) = Profile::locked(&self.state, id, None)?;
        Profile::publisher(saved, id, field(&session, "publicKeyEd25519")?)?;
        let mut data = session.clone();
        data["manages"] = json!(false);
        data["config"] = Value::Null;
        data["token"] = json!(token);
        data["lastMigrationSeq"] = data["migrationSeq"].clone();
        let mut profile: Profile = serde_json::from_value(data)?;
        profile.config = read(&mut self.send(profile.request("GET", "/v1/config").body(())?)?)?;
        if profile.config["accountId"] != id {
            return Err("configuration account mismatch".into());
        }
        let hash = profile.save(&self.state)?;
        save_file(&self.state, "active", hash.as_bytes())?;
        Ok(())
    }

    pub fn pair(&self, input: &str, device: Option<String>) -> Result<Value> {
        let (url, mut proof) = if input.starts_with("meatbox:") {
            let uri = Url::parse(input).map_err(invalid)?;
            if uri.host_str() != Some("pair") {
                return Err(invalid("invalid pairing URI"));
            }
            let mut pairs = uri.query_pairs();
            let url = pairs
                .clone()
                .find(|(k, _)| k == "url")
                .ok_or_else(|| invalid("missing URL"))?
                .1;
            let token = pairs
                .find(|(k, _)| k == "token")
                .ok_or_else(|| invalid("missing token"))?
                .1;
            (url.into_owned(), json!({"token":token}))
        } else {
            (
                env::var("MEATBOX_URL").unwrap_or_else(|_| format!("http://{DEFAULT_BIND_ADDR}")),
                short_code(input)
                    .map_or_else(|| json!({"token":input}), |code| json!({"shortCode":code})),
            )
        };
        let url = endpoint::normalize(&url).ok_or_else(|| invalid("invalid pairing URL"))?;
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
        let offered_manages = offered["manages"].as_bool().ok_or("missing manages")?;
        let (_lock, saved) = Profile::locked(&self.state, field(&offered, "accountId")?, None)?;
        tempfile::NamedTempFile::new_in(&self.state)?;
        if saved.is_some_and(|saved| saved.manages) && !offered_manages {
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
        if joined["manages"] != offered["manages"] {
            return Err("pairing mismatch".into());
        }
        let profile: Profile = serde_json::from_value(joined.clone())?;
        let hash = profile.save(&self.state)?;
        save_file(&self.state, "active", hash.as_bytes())?;
        joined
            .as_object_mut()
            .ok_or("invalid exchange")?
            .remove("token");
        Ok(joined)
    }
}

fn read(response: &mut Response<Body>) -> Result<Value> {
    let status = response.status();
    if !status.is_success() {
        let body = response
            .body_mut()
            .read_json::<Value>()
            .unwrap_or(Value::Null);
        let mut error = if body.is_object() {
            body
        } else {
            json!({"code":"http_error"})
        };
        error["status"] = json!(status.as_u16());
        let exit = match status.as_u16() {
            401 | 403 => 5,
            409 => 3,
            400 | 413 | 422 => 2,
            _ => 1,
        };
        return Err(Failure(exit, error).into());
    }
    if status == 204 {
        return Ok(Value::Null);
    }
    Ok(response.body_mut().read_json()?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        http::HeaderMap,
        routing::{get, post},
        Json, Router,
    };
    use ed25519_dalek::{Signer, SigningKey};

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn publisher_enrollment_activates_the_new_account_and_keeps_the_old_profile() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let app = Router::new().route(
            "/v1/config",
            get(|| async { Json(json!({"accountId":"acct_b"})) }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let dir = tempfile::tempdir().unwrap();
        let (previous, account) = account_dir(dir.path(), "acct_a").unwrap();
        save_file(&account, "profile.json", b"{}").unwrap();
        save_file(dir.path(), "active", previous.as_bytes()).unwrap();
        let client = Client::new(dir.path().into(), None, Default::default());
        let session = json!({"accountId":"acct_b","publicKeyEd25519":"key","publicUrl":url,
            "credentialKind":"publisher","credentialId":"cred_b","migrationSeq":0});
        client.save_publisher(session, "token".into()).unwrap();
        assert_eq!(
            fs::read_to_string(dir.path().join("active")).unwrap(),
            hex::encode(Sha256::digest("acct_b"))
        );
        assert_eq!(fs::read(account.join("profile.json")).unwrap(), b"{}");
        server.abort();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn preflight_checks_a_fresh_unauthenticated_challenge_and_the_advertised_pin() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let key = SigningKey::from_bytes(&[1; 32]);
        let pin = B64.encode(key.verifying_key().to_bytes());
        let first = Arc::new(std::sync::OnceLock::new());
        let seen = first.clone();
        let app = Router::new().route(
            "/v1/identity",
            post(move |headers: HeaderMap, Json(body): Json<Value>| {
                assert!(!headers.contains_key("authorization"));
                let nonce = body["challenge"].as_str().unwrap();
                assert_eq!(B64.decode(nonce).unwrap().len(), 32);
                let saved = seen.get_or_init(|| nonce.to_owned());
                let public = B64.encode(key.verifying_key().to_bytes());
                let text =
                    format!("meatbox-identity-v1\nacct\n{public}\nhttps://old.example\n{saved}");
                let signature = B64.encode(key.sign(text.as_bytes()).to_bytes());
                let value = json!({
                    "accountId": "acct", "publicKeyEd25519": public,
                    "publicUrl": "https://old.example", "challenge": nonce, "signature": signature
                });
                async move { Json(value) }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let dir = tempfile::tempdir().unwrap();
        let client = Client::new(dir.path().into(), None, Default::default());
        assert!(client
            .identity("http://remote.invalid", "acct", &pin, "https://old.example")
            .is_err());
        assert!(first.get().is_none());
        client
            .identity(&url, "acct", &pin, "https://old.example")
            .unwrap();
        assert!(client
            .challenge(&url, "acct", &pin, "https://old.example")
            .is_err());
        assert!(client
            .challenge(&url, "acct", &pin, "https://new.example")
            .is_err());
        assert!(client
            .challenge(&url, "other", &pin, "https://old.example")
            .is_err());
        server.abort();
    }
}
