pub mod apns;
mod blobs;
pub mod bootstrap;
mod credentials;
mod db;
pub mod endpoint;
mod events;
mod identity;
mod inbox;
mod mcp;
mod pair_requests;
mod pairing;
mod projects;
mod publisher_grants;
pub mod push;
mod sync;
mod t3_binding;
mod t3_client;
mod t3_conversation;
pub mod t3_credentials;
mod t3_delivery;
mod t3_installations;
mod webhook;

use axum::{
    extract::{FromRequestParts, Path, State},
    http::{
        header::{CACHE_CONTROL, IF_NONE_MATCH, VARY},
        request::Parts,
        HeaderMap, HeaderValue, Method, StatusCode,
    },
    response::{IntoResponse, Response},
    routing::{delete, get, patch, post},
    Json, Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use credentials::{Credential, Grants};
use db::{Access, Account, Database};
use meatbox_core::{APP_NAME, SCHEMA_VERSION};
pub use pair_requests::request_code;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    future::{Future, IntoFuture},
    net::SocketAddr,
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime},
};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};
pub use webhook::Webhooks;

pub fn parse_bind_addr(address: &str) -> std::result::Result<SocketAddr, &'static str> {
    address
        .parse::<SocketAddr>()
        .map_err(|_| "Invalid --bind: expected an IP address and port")
}

pub fn describe_startup(addr: SocketAddr) -> String {
    format!("{APP_NAME} schema {SCHEMA_VERSION} at http://{addr}")
}

#[derive(Debug)]
struct Error(StatusCode, &'static str, Value);
impl Error {
    const fn new(status: StatusCode, code: &'static str) -> Self {
        Self(status, code, Value::Null)
    }
    fn validation(issues: Vec<meatbox_core::ValidationIssue>) -> Self {
        Self(
            StatusCode::UNPROCESSABLE_ENTITY,
            "validation_failed",
            json!({"issues":issues}),
        )
    }
    fn with_fix(status: StatusCode, code: &'static str, fix: &'static str) -> Self {
        Self::new(status, code).attach_fix(fix)
    }
    fn attach_fix(mut self, fix: &'static str) -> Self {
        if self.2["fix"].is_null() {
            self.2["fix"] = json!(fix);
        }
        self
    }
    fn body(self) -> Value {
        let mut data = self.2;
        data["code"] = json!(self.1);
        data
    }
}
impl From<std::io::Error> for Error {
    fn from(error: std::io::Error) -> Self {
        eprintln!("File: {error}");
        INTERNAL
    }
}
type Result<T> = std::result::Result<T, Error>;
const INVALID: Error = Error::new(StatusCode::BAD_REQUEST, "invalid_request");
const FORBIDDEN: Error = Error::new(StatusCode::FORBIDDEN, "forbidden");
const MISSING: Error = Error::new(StatusCode::NOT_FOUND, "not_found");
const INTERNAL: Error = Error::new(StatusCode::INTERNAL_SERVER_ERROR, "internal_error");

impl IntoResponse for Error {
    fn into_response(self) -> Response {
        (self.0, Json(self.body())).into_response()
    }
}

impl From<rusqlite::Error> for Error {
    fn from(error: rusqlite::Error) -> Self {
        if error.sqlite_error_code() == Some(rusqlite::ErrorCode::ConstraintViolation) {
            return Error::new(StatusCode::CONFLICT, "conflict");
        }
        eprintln!("SQLite: {error}");
        INTERNAL
    }
}

impl From<serde_json::Error> for Error {
    fn from(_: serde_json::Error) -> Self {
        INTERNAL
    }
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| INTERNAL)?;
    Ok(bytes)
}

fn id(prefix: &str) -> Result<String> {
    Ok(format!("{prefix}_{}", B64.encode(random::<16>()?)))
}

fn timestamp(seconds: i64) -> Result<String> {
    OffsetDateTime::from_unix_timestamp(seconds)
        .map_err(|_| INVALID)?
        .format(&Rfc3339)
        .map_err(|_| INVALID)
}

fn now() -> i64 {
    OffsetDateTime::now_utc().unix_timestamp()
}

pub(crate) fn until(unix_seconds: i64) -> Option<Duration> {
    let end =
        SystemTime::UNIX_EPOCH.checked_add(Duration::from_secs(unix_seconds.try_into().ok()?))?;
    end.duration_since(SystemTime::now())
        .ok()
        .filter(|left| !left.is_zero())
}

pub(crate) fn if_none_match(headers: &HeaderMap, etag: &str) -> bool {
    headers
        .get_all(IF_NONE_MATCH)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .any(|list| {
            let mut quoted = false;
            list.split(|c| {
                quoted ^= c == '"';
                c == ',' && !quoted
            })
            .map(str::trim)
            .any(|tag| tag == "*" || tag.strip_prefix("W/").unwrap_or(tag) == etag)
        })
}

fn expires_at(start: i64, ttl: u64) -> Result<i64> {
    let end = start
        .checked_add(ttl.try_into().map_err(|_| INVALID)?)
        .ok_or(INVALID)?;
    if end == start || timestamp(end).is_err() {
        return Err(INVALID);
    }
    Ok(end)
}

type App = Arc<Database>;
pub type ServiceError = Box<dyn std::error::Error + Send + Sync>;

pub fn verify_t3_grant(grant: t3_credentials::Grant) -> std::result::Result<(), ServiceError> {
    t3_client::verify(grant).map_err(|e| e.1.into())
}

pub fn workflow_signal(
    grant: t3_credentials::Grant,
    environment: &str,
    input: Value,
) -> std::result::Result<Value, ServiceError> {
    if grant.environment_id != environment || input["action"] != "signal" {
        return Err("workflow environment mismatch".into());
    }
    let mut client = t3_client::Client::open(grant, environment, None).map_err(|e| e.1)?;
    client
        .call("t3_workflow", input, None)
        .map_err(|e| e.1.into())
}

pub struct Service {
    db: App,
    pub bootstrap_token: Option<String>,
}

impl Service {
    pub fn with_t3_credentials(mut self, provider: t3_credentials::Provider) -> Self {
        Arc::get_mut(&mut self.db)
            .expect("configure before creating routers")
            .t3 = provider;
        self
    }

    pub async fn open(
        dir: PathBuf,
        public_url: String,
        bootstrap: bool,
        webhooks: Webhooks,
    ) -> std::result::Result<Self, ServiceError> {
        let provider = tokio::task::spawn_blocking(apns::configured_provider).await??;
        Self::open_with_push_provider(dir, public_url, bootstrap, webhooks, provider).await
    }

    pub async fn open_with_push_provider(
        dir: PathBuf,
        public_url: String,
        bootstrap: bool,
        webhooks: Webhooks,
        provider: Arc<dyn push::PushProvider>,
    ) -> std::result::Result<Self, ServiceError> {
        tokio::task::spawn_blocking(move || {
            Database::open(
                dir,
                Some(public_url),
                String::new(),
                bootstrap.into(),
                webhooks,
                provider,
            )
        })
        .await?
    }

    pub async fn listen_at(
        dir: PathBuf,
        public_url: Option<String>,
        addr: SocketAddr,
        bootstrap: bool,
        webhooks: Webhooks,
    ) -> std::result::Result<Self, ServiceError> {
        tokio::task::spawn_blocking(move || {
            Database::open(
                dir,
                public_url,
                endpoint::inferred(addr),
                bootstrap.into(),
                webhooks,
                apns::configured_provider()?,
            )
        })
        .await?
    }

    pub fn endpoints(&self) -> tokio::sync::watch::Receiver<String> {
        self.db.endpoint.subscribe()
    }

    pub fn router(&self) -> Router {
        Router::new()
            .merge(pair_requests::routes())
            .merge(publisher_grants::routes())
            .merge(t3_installations::routes())
            .merge(mcp::routes())
            .merge(t3_binding::routes())
            .merge(t3_conversation::routes())
            .route("/v1/bootstrap/claim", post(bootstrap::claim))
            .route("/v1/identity", post(identity::identity))
            .route("/health", get(health))
            .route("/v1/session", get(credentials::session))
            .route("/v1/config", get(projects::config).patch(projects::update))
            .route("/v1/pair/offers", post(pairing::offer))
            .route(
                "/v1/credentials",
                get(credentials::list).post(credentials::create),
            )
            .route("/v1/credentials/{id}/revoke", post(credentials::revoke))
            .route("/v1/endpoint-migration", post(endpoint::migrate))
            .route("/v1/projects", get(projects::list).post(projects::create))
            .route("/v1/projects/{id}", patch(projects::rename))
            .route("/v1/projects/{id}/aliases", post(projects::alias))
            .route(
                "/v1/projects/{id}/aliases/{alias_id}",
                delete(projects::delete_alias),
            )
            .route("/v1/projects/{id}/bindings", post(projects::bind))
            .route(
                "/v1/projects/{id}/bindings/{binding_id}",
                delete(projects::delete_binding),
            )
            .merge(push::routes())
            .merge(blobs::routes())
            .merge(inbox::routes())
            .merge(events::routes())
            .merge(sync::routes())
            .merge(pairing::routes(self.db.clone()))
            .with_state(self.db.clone())
    }

    pub async fn serve(
        self,
        listener: tokio::net::TcpListener,
        shutdown: impl Future<Output = ()> + Send + 'static,
    ) -> std::result::Result<(), ServiceError> {
        let stop = Stopping(self.db.clone());
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        self.gc_expired_uploads().await?;
        let mut tasks = tokio::task::JoinSet::new();
        tasks.spawn(webhook::dispatch(self.db.clone()));
        tasks.spawn(t3_delivery::dispatch(self.db.clone()));
        tasks.spawn(t3_delivery::cleanup(self.db.clone()));
        tasks.spawn(blobs::collect(self.db.clone()));
        tasks.spawn(push::dispatch(self.db.clone()));
        let (stopping, stopped) = tokio::sync::oneshot::channel();
        let server = axum::serve(
            listener,
            self.router()
                .into_make_service_with_connect_info::<SocketAddr>(),
        )
        .with_graceful_shutdown(async move {
            tokio::select! {
                _ = term.recv() => (),
                _ = tokio::signal::ctrl_c() => (),
                () = shutdown => (),
            }
            let _ = stopping.send(());
        });
        let drain = async {
            let _ = stopped.await;
            tokio::time::sleep(Duration::from_secs(5)).await;
        };
        let result = tokio::select! {
            result = server.into_future() => result,
            () = drain => Ok(()),
        };
        drop(stop);
        tasks.shutdown().await;
        result?;
        tokio::task::spawn_blocking(move || self.db.checkpoint()).await??;
        Ok(())
    }
}

struct Stopping(App);
impl Drop for Stopping {
    fn drop(&mut self) {
        self.0.stop();
    }
}

async fn health(State(db): State<App>) -> Result<Json<Value>> {
    db.transaction(Access::Read, |_, account| {
        Ok((
            Json(json!({"app":APP_NAME, "schemaVersion":SCHEMA_VERSION,
                "endpoint":account.public_url, "status":"ok"})),
            false,
        ))
    })
    .await
}

#[derive(Clone)]
struct Auth {
    db: App,
    headers: HeaderMap,
    origin: endpoint::Origin,
    access: Access,
}

impl FromRequestParts<App> for Auth {
    type Rejection = Error;

    async fn from_request_parts(parts: &mut Parts, db: &App) -> Result<Self> {
        if parts
            .headers
            .get("x-meatbox-schema-version")
            .and_then(|h| h.to_str().ok())
            != Some("1")
        {
            return Err(Error::new(
                StatusCode::UPGRADE_REQUIRED,
                "unsupported_schema_version",
            ));
        }
        Ok(Self {
            db: db.clone(),
            headers: parts.headers.clone(),
            origin: endpoint::Origin::of(parts),
            access: if matches!(parts.method, Method::GET | Method::HEAD) {
                Access::Read
            } else {
                Access::Write
            },
        })
    }
}

impl Auth {
    async fn has_t3_grant(&self) -> Result<bool> {
        let auth = self.clone();
        tokio::task::spawn_blocking(move || {
            auth.db.run(Access::Read, |conn, account| {
                credentials::authenticate(conn, account, &auth.headers)?;
                Ok(((), false))
            })?;
            Ok(auth.db.has_t3_grant())
        })
        .await
        .map_err(|_| INTERNAL)?
    }

    async fn run<F>(self, action: F) -> Result<Response>
    where
        F: FnOnce(&Connection, &Account, &Credential) -> Result<Response> + Send + 'static,
    {
        self.db
            .transaction(self.access, move |conn, account| {
                let credential = credentials::authenticate(conn, account, &self.headers)?;
                let result = action(conn, account, &credential);
                let commit = result.is_ok();
                let mut response = result.unwrap_or_else(IntoResponse::into_response);
                let headers = response.headers_mut();
                headers.insert(CACHE_CONTROL, HeaderValue::from_static("private, no-cache"));
                headers.insert(VARY, HeaderValue::from_static("Authorization"));
                account.add_headers(conn, &self.origin, &mut response)?;
                Ok((response, commit))
            })
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bind_addresses() {
        for (address, expected) in [
            (meatbox_core::DEFAULT_BIND_ADDR, Some("127.0.0.1:7420")),
            ("[::1]:65535", Some("[::1]:65535")),
            ("localhost:7420", None),
            ("127.0.0.1", None),
            ("127.0.0.1:0", Some("127.0.0.1:0")),
            ("127.0.0.1:65536", None),
        ] {
            let parsed = parse_bind_addr(address).ok().map(|addr| addr.to_string());
            assert_eq!(parsed.as_deref(), expected, "{address}");
        }
    }

    #[test]
    fn default_startup() {
        let addr = parse_bind_addr(meatbox_core::DEFAULT_BIND_ADDR).unwrap();
        assert_eq!(
            describe_startup(addr),
            "Meatbox schema 1 at http://127.0.0.1:7420"
        );
    }

    #[tokio::test]
    async fn requests() {
        use axum::{
            body::{to_bytes, Body},
            http::Request,
        };
        use tower::ServiceExt;

        let dir = tempfile::tempdir().unwrap();
        let url = format!("http://{}", meatbox_core::DEFAULT_BIND_ADDR);
        let service = Service::open(dir.path().into(), url.clone(), false, Webhooks::PublicOnly)
            .await
            .unwrap();
        let health = json!({"app":"Meatbox","schemaVersion":1,"endpoint":url,"status":"ok"});
        for (method, path, status, body) in [
            ("GET", "/health", 200, health.to_string()),
            ("GET", "/missing", 404, String::new()),
            ("POST", "/health", 405, String::new()),
        ] {
            let request = Request::builder()
                .method(method)
                .uri(path)
                .body(Body::empty())
                .unwrap();
            let response = service.router().oneshot(request).await.unwrap();
            assert_eq!(response.status(), status);
            assert_eq!(
                to_bytes(response.into_body(), usize::MAX).await.unwrap(),
                body
            );
        }
    }
}

#[cfg(test)]
#[path = "../tests/support/rollback.rs"]
mod rollback;
#[cfg(test)]
#[path = "../tests/support/mod.rs"]
mod support;
