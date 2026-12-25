use super::*;
use ed25519_dalek::SigningKey;
use rusqlite::{OpenFlags, TransactionBehavior};
use std::{
    collections::HashMap,
    fs::{DirBuilder, File, OpenOptions},
    net::IpAddr,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    sync::{
        atomic::{AtomicBool, Ordering},
        Mutex,
    },
    time::{Duration, Instant},
};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Access {
    Read,
    Write,
}

pub(super) type Attempts = Mutex<HashMap<IpAddr, Vec<Instant>>>;

pub(super) struct Database {
    pub account: Account,
    pub endpoint: tokio::sync::watch::Sender<String>,
    writer: Mutex<Connection>,
    reader: Mutex<Connection>,
    pub attempts: Attempts,
    pub pair_request_creations: Attempts,
    pub provider: Arc<dyn push::PushProvider>,
    pub t3: t3_credentials::Provider,
    pub pushes: push::InFlight,
    pub changed: tokio::sync::Notify,
    pub stopping: Arc<AtomicBool>,
    _lock: File,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Account {
    pub account_id: String,
    pub account_display_name: String,
    pub public_url: String,
    pub migration_seq: i64,
    pub public_key_ed25519: String,
    #[serde(skip)]
    pub key: SigningKey,
    #[serde(skip)]
    pub blobs: PathBuf,
    #[serde(skip)]
    pub webhooks: Webhooks,
}

impl Account {
    pub fn read(conn: &Connection, blobs: PathBuf, webhooks: Webhooks) -> rusqlite::Result<Self> {
        conn.query_row(
            "SELECT account_id,display_name,signing_key,public_url,migration_seq FROM accounts",
            [],
            |row| {
                let key = SigningKey::from_bytes(&row.get(2)?);
                Ok(Account {
                    account_id: row.get(0)?,
                    account_display_name: row.get(1)?,
                    public_url: row.get(3)?,
                    migration_seq: row.get(4)?,
                    public_key_ed25519: B64.encode(key.verifying_key().as_bytes()),
                    key,
                    blobs,
                    webhooks,
                })
            },
        )
    }

    pub fn version(&self, conn: &Connection) -> Result<i64> {
        Ok(conn.query_row(
            "SELECT config_version FROM accounts WHERE account_id=?",
            [&self.account_id],
            |r| r.get(0),
        )?)
    }

    pub fn show_real_after_previews(&self, conn: &Connection) -> Result<bool> {
        Ok(conn.query_row(
            "SELECT show_real_after_previews FROM accounts WHERE account_id=?",
            [&self.account_id],
            |r| r.get(0),
        )?)
    }

    pub fn add_headers(
        &self,
        conn: &Connection,
        origin: &endpoint::Origin,
        response: &mut Response,
    ) -> Result<()> {
        let headers = response.headers_mut();
        headers.insert(
            "x-meatbox-account-id",
            self.account_id.parse().map_err(|_| INTERNAL)?,
        );
        headers.insert("x-meatbox-config-version", self.version(conn)?.into());
        self.add_move(conn, origin, response)
    }

    pub fn add_move(
        &self,
        conn: &Connection,
        origin: &endpoint::Origin,
        response: &mut Response,
    ) -> Result<()> {
        let moved: Option<String> = conn.query_row(
            "SELECT endpoint_migration_json FROM accounts WHERE account_id=?",
            [&self.account_id],
            |r| r.get(0),
        )?;
        if let Some(moved) = moved {
            let record: endpoint::Record = serde_json::from_str(&moved)?;
            if record.expires_at > now()
                && origin.serves(&record.from_endpoint, &self.public_url)
                && !origin.serves(&record.to_endpoint, &self.public_url)
            {
                response.headers_mut().insert(
                    "x-meatbox-endpoint-moved",
                    record.header.parse().map_err(|_| INTERNAL)?,
                );
            }
        }
        Ok(())
    }
}

impl Database {
    pub fn open(
        dir: PathBuf,
        public_url: Option<String>,
        default_url: String,
        bootstrap: bootstrap::Mode,
        webhooks: Webhooks,
        provider: Arc<dyn push::PushProvider>,
    ) -> std::result::Result<Service, ServiceError> {
        let public_url = public_url
            .map(|url| endpoint::normalize(&url).ok_or("invalid public URL"))
            .transpose()?;
        DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(dir.join("meatbox.lock"))?;
        lock.try_lock()?;
        let path = dir.join("meatbox.sqlite3");
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(&path)?;
        let mut writer = Connection::open(&path)?;
        writer.busy_timeout(Duration::from_secs(5))?;
        writer.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;",
        )?;
        let tx = writer.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch(include_str!("../migrations/0001_identity_and_projects.sql"))?;
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=2)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0002_inbox_and_delivery.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=3)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0003_push_devices.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=4)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!(
                "../migrations/0004_staged_upload_operation.sql"
            ))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=5)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!(
                "../migrations/0005_bootstrap_and_pair_requests.sql"
            ))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=6)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0006_t3_installations.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=7)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0007_t3_return_delivery.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=8)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0008_remote_enrollment.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=9)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0009_publisher_grants.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=10)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0010_push_sound.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=11)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0011_live_sync.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=12)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0012_push_apns_reason.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=13)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0013_push_clears.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=14)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0014_workflow_questions.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=15)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!("../migrations/0015_after_previews.sql"))?;
        }
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=16)",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(include_str!(
                "../migrations/0016_drop_challenge_t3_project.sql"
            ))?;
        }
        let blobs = dir.join("blobs");
        blobs::private_dir(&blobs.join(".tmp"))?;
        blobs::sync_dirs(&blobs.join(".tmp"), &dir)?;
        for entry in std::fs::read_dir(blobs.join(".tmp"))? {
            let path = entry?.path();
            if path.extension().is_some_and(|e| e == "part") {
                std::fs::remove_file(path)?;
            }
        }
        if !tx.query_row("SELECT EXISTS(SELECT 1 FROM accounts)", [], |r| {
            r.get::<_, bool>(0)
        })? {
            let url = match &public_url {
                Some(url) => url.clone(),
                None => endpoint::normalize(&default_url).ok_or("invalid default URL")?,
            };
            let mut seed = [0; 32];
            getrandom::fill(&mut seed).map_err(|_| "key generation failed")?;
            let account_id = id("acct").map_err(|_| "account generation failed")?;
            tx.execute(
                "INSERT INTO accounts(account_id,display_name,signing_key,public_url,
                        public_url_explicit) VALUES (?,'Meatbox',?,?,?)",
                params![account_id, seed, url, public_url.is_some()],
            )?;
            if let bootstrap::Mode::Remote(install, key) = &bootstrap {
                let start = now();
                tx.execute(
                    "INSERT INTO pending_bootstrap(account_id,proposal_id,managed_install_id,
                created_at,claim_public_key,claim_expires_at) VALUES(?,?,?,?,?,?)",
                    params![
                        account_id,
                        id("proposal").map_err(|e| e.1)?,
                        install,
                        start,
                        key,
                        start + 300
                    ],
                )?;
            }
            if let bootstrap::Mode::Local(proposal) = &bootstrap {
                let install = id("install").map_err(|e| e.1)?;
                tx.execute(
                    "INSERT INTO pending_bootstrap(account_id,proposal_id,managed_install_id,created_at) VALUES (?,?,?,?)",
                    params![account_id, proposal, install, now()],
                )?;
            }
        } else if !matches!(bootstrap, bootstrap::Mode::Local(_)) {
            match public_url {
                Some(url) => {
                    if !tx.query_row("SELECT public_url=? FROM accounts", [url], |r| {
                        r.get::<_, bool>(0)
                    })? {
                        return Err(
                            "public URL conflicts with saved account, use endpoint-migrate".into(),
                        );
                    }
                    tx.execute(
                        "UPDATE accounts SET public_url_explicit=1,config_version=config_version+1
                        WHERE public_url_explicit=0",
                        [],
                    )?;
                }
                None => {
                    tx.execute(
                        "UPDATE accounts SET public_url=?1,config_version=config_version+1
                        WHERE public_url_explicit=0 AND public_url<>?1",
                        [endpoint::normalize(&default_url).ok_or("invalid default URL")?],
                    )?;
                }
            }
        }
        let account = Account::read(&tx, blobs, webhooks)?;
        blobs::remove_orphans(&tx, &account).map_err(|e| e.1)?;
        tx.commit()?;
        let reader = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        reader.busy_timeout(Duration::from_secs(5))?;
        reader.execute_batch("PRAGMA foreign_keys=ON")?;
        let tx = writer.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let bootstrap_token = if matches!(bootstrap, bootstrap::Mode::Owner)
            && !tx.query_row("SELECT EXISTS(SELECT 1 FROM credentials)", [], |r| {
                r.get::<_, bool>(0)
            })? {
            if tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM pending_bootstrap WHERE claim_expires_at>?)",
                [now()],
                |r| r.get::<_, bool>(0),
            )? {
                return Err("remote owner claim pending".into());
            }
            Some(Grants::owner().issue(&tx, &account).map_err(|e| e.1)?.1)
        } else {
            None
        };
        tx.commit()?;
        Ok(Service {
            db: Arc::new(Self {
                endpoint: tokio::sync::watch::channel(account.public_url.clone()).0,
                account,
                writer: Mutex::new(writer),
                reader: Mutex::new(reader),
                attempts: Mutex::default(),
                pair_request_creations: Mutex::default(),
                provider,
                t3: Arc::new(t3_credentials::system),
                pushes: Default::default(),
                changed: Default::default(),
                stopping: Arc::default(),
                _lock: lock,
            }),
            bootstrap_token,
        })
    }

    pub fn run<T>(
        &self,
        access: Access,
        action: impl FnOnce(&Connection, &Account) -> Result<(T, bool)>,
    ) -> Result<T> {
        let (conn, mode) = if access == Access::Read {
            (&self.reader, TransactionBehavior::Deferred)
        } else {
            (&self.writer, TransactionBehavior::Immediate)
        };
        let mut conn = conn.lock().map_err(|_| INTERNAL)?;
        let changes = conn.total_changes();
        let tx = conn.transaction_with_behavior(mode)?;
        let mut account = self.account.clone();
        (account.public_url, account.migration_seq) = tx.query_row(
            "SELECT public_url,migration_seq FROM accounts WHERE account_id=?",
            [&account.account_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let (response, commit) = action(&tx, &account)?;
        if commit {
            let endpoint = if access == Access::Write && tx.total_changes() != changes {
                Some(tx.query_row("SELECT public_url FROM accounts", [], |r| {
                    r.get::<_, String>(0)
                })?)
            } else {
                None
            };
            tx.commit()?;
            if let Some(url) = endpoint {
                self.endpoint.send_if_modified(|current| {
                    if current == &url {
                        return false;
                    }
                    *current = url;
                    true
                });
            }
            if access != Access::Read && changes != conn.total_changes() {
                self.changed.notify_waiters();
            }
        }
        Ok(response)
    }

    pub async fn transaction<T: Send + 'static>(
        self: Arc<Self>,
        access: Access,
        action: impl FnOnce(&Connection, &Account) -> Result<(T, bool)> + Send + 'static,
    ) -> Result<T> {
        tokio::task::spawn_blocking(move || self.run(access, action))
            .await
            .map_err(|_| INTERNAL)?
    }

    pub fn has_t3_grant(&self) -> bool {
        !matches!((self.t3)(&self.account.account_id), Ok(None))
    }

    pub fn stop(&self) {
        self.stopping.store(true, Ordering::Release);
        self.changed.notify_waiters();
    }

    pub fn checkpoint(&self) -> std::result::Result<(), ServiceError> {
        self.writer
            .lock()
            .map_err(|_| "writer unavailable")?
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")?;
        Ok(())
    }
}
