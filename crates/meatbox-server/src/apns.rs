use super::*;
use crate::push::{Delivery, NoopPushProvider, Notification, PushKind, PushProvider};
use axum::{body::Body, http::Request};
use futures_util::future::BoxFuture;
use hyper_rustls::{HttpsConnector, HttpsConnectorBuilder};
use hyper_util::{
    client::legacy::{connect::HttpConnector, Client},
    rt::TokioExecutor,
};
use p256::{
    ecdsa::{signature::Signer, Signature, SigningKey},
    pkcs8::DecodePrivateKey,
};
use std::{
    env,
    ffi::OsString,
    fs::{File, Metadata},
    io::Read,
    os::unix::fs::PermissionsExt,
    path::Path,
    sync::Mutex,
};
use zeroize::Zeroizing;

pub struct ApnsHttp2Provider {
    team_id: String,
    key_id: String,
    ios_topic: String,
    mac_topic: String,
    key: SigningKey,
    jwt: Mutex<Option<(i64, HeaderValue)>>,
    client: Client<HttpsConnector<HttpConnector>, Body>,
}

pub(super) fn configured_provider() -> std::result::Result<Arc<dyn PushProvider>, ServiceError> {
    provider_from(|name| env::var_os(name))
}

fn provider_from(
    var: impl Fn(&str) -> Option<OsString>,
) -> std::result::Result<Arc<dyn PushProvider>, ServiceError> {
    let Some(path) = var("MEATBOX_APNS_KEY_PATH") else {
        return Ok(Arc::new(NoopPushProvider));
    };
    let setting = |name: &str| {
        var(name)
            .and_then(|value| value.into_string().ok())
            .filter(|value| !value.is_empty())
            .ok_or_else(|| format!("missing {name}"))
    };
    Ok(Arc::new(ApnsHttp2Provider::load(
        Path::new(&path),
        setting("MEATBOX_APNS_TEAM_ID")?,
        setting("MEATBOX_APNS_KEY_ID")?,
        setting("MEATBOX_APNS_IOS_TOPIC")?,
        setting("MEATBOX_APNS_MAC_TOPIC")?,
    )?))
}

fn private_key_file(metadata: &Metadata) -> std::result::Result<(), ServiceError> {
    if !metadata.is_file() || metadata.permissions().mode() & 0o7777 != 0o600 {
        return Err("APNs signing key must be a regular file with permissions 0600".into());
    }
    Ok(())
}

fn response_delivery(status: StatusCode, body: &[u8]) -> Delivery {
    let payload = (status != StatusCode::OK)
        .then(|| serde_json::from_slice::<Value>(body).ok())
        .flatten();
    let reason = payload
        .as_ref()
        .and_then(|error| error["reason"].as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let timestamp_ms = payload
        .filter(|_| status == StatusCode::GONE)
        .and_then(|error| error["timestamp"].as_i64());
    Delivery::Response {
        status,
        reason,
        timestamp_ms,
    }
}

pub fn collapse_id(request_id: &str) -> String {
    if request_id.len() > 64 {
        hex::encode(Sha256::digest(request_id))
    } else {
        request_id.to_owned()
    }
}

impl ApnsHttp2Provider {
    pub fn load(
        path: &Path,
        team_id: String,
        key_id: String,
        ios_topic: String,
        mac_topic: String,
    ) -> std::result::Result<Self, ServiceError> {
        private_key_file(&std::fs::metadata(path)?)?;
        let mut file = File::open(path)?;
        let metadata = file.metadata()?;
        private_key_file(&metadata)?;
        if [&team_id, &key_id, &ios_topic, &mac_topic].iter().any(|s| {
            s.is_empty()
                || !s
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
        }) {
            return Err("invalid APNs configuration".into());
        }
        let mut pem = Zeroizing::new(String::with_capacity(metadata.len() as usize));
        file.read_to_string(&mut pem)?;
        let key = SigningKey::from_pkcs8_pem(&pem).map_err(|_| "invalid APNs signing key")?;
        let connector = HttpsConnectorBuilder::new()
            .with_provider_and_platform_verifier(rustls_rustcrypto::provider())?
            .https_only()
            .enable_http2()
            .build();
        Ok(Self {
            team_id,
            key_id,
            ios_topic,
            mac_topic,
            key,
            jwt: Mutex::default(),
            client: Client::builder(TokioExecutor::new())
                .http2_only(true)
                .build(connector),
        })
    }

    fn authorization(&self, at: i64) -> Result<HeaderValue> {
        let mut cache = self.jwt.lock().map_err(|_| INTERNAL)?;
        if let Some((issued, token)) = &*cache {
            if (0..50 * 60).contains(&(at - issued)) {
                return Ok(token.clone());
            }
        }
        let header = B64.encode(json!({"alg":"ES256","kid":self.key_id}).to_string());
        let claims = B64.encode(json!({"iss":self.team_id,"iat":at}).to_string());
        let data = format!("{header}.{claims}");
        let signature: Signature = self.key.try_sign(data.as_bytes()).map_err(|_| INTERNAL)?;
        let mut token: HeaderValue = format!("bearer {data}.{}", B64.encode(signature.to_bytes()))
            .parse()
            .map_err(|_| INTERNAL)?;
        token.set_sensitive(true);
        *cache = Some((at, token.clone()));
        Ok(token)
    }

    fn request(&self, job: &Notification) -> Result<Request<Body>> {
        let host = match job.environment.as_str() {
            "sandbox" => "api.sandbox.push.apple.com",
            "production" => "api.push.apple.com",
            _ => return Err(INVALID),
        };
        let topic = match job.platform.as_str() {
            "macos" => &self.mac_topic,
            "ios" => &self.ios_topic,
            _ => return Err(INVALID),
        };
        let push_type = match job.kind {
            PushKind::Alert => "alert",
            PushKind::Clear => "background",
        };
        let mut request = Request::post(format!("https://{host}/3/device/{}", job.token_hex))
            .version(axum::http::Version::HTTP_2)
            .header("authorization", self.authorization(now())?)
            .header("apns-topic", topic)
            .header("apns-push-type", push_type)
            .header("apns-collapse-id", collapse_id(&job.request_id))
            .header("content-type", "application/json");
        if job.kind == PushKind::Clear {
            request = request.header("apns-priority", "5");
        }
        if job.kind == PushKind::Alert {
            if let Some(expiry) = job.expires_at {
                request = request.header("apns-expiration", expiry);
            }
        }
        request
            .body(Body::from(job.payload.to_string()))
            .map_err(|_| INTERNAL)
    }
}

impl PushProvider for ApnsHttp2Provider {
    fn send<'a>(&'a self, job: &'a Notification) -> BoxFuture<'a, Delivery> {
        Box::pin(async move {
            let Ok(request) = self.request(job) else {
                return Delivery::Unavailable;
            };
            let Ok(response) = self.client.request(request).await else {
                return Delivery::Unavailable;
            };
            let status = response.status();
            if status == StatusCode::OK {
                return response_delivery(status, &[]);
            }
            let body = axum::body::to_bytes(Body::new(response.into_body()), usize::MAX);
            response_delivery(status, &body.await.unwrap_or_default())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::{
        ecdsa::signature::Verifier,
        pkcs8::{EncodePrivateKey, LineEnding},
    };
    use std::fs::Permissions;

    #[test]
    fn provider_token_and_http2_request() {
        fn zeroizes<T: zeroize::ZeroizeOnDrop>() {}
        zeroizes::<SigningKey>();
        let key = SigningKey::from_slice(&random::<32>().unwrap()).unwrap();
        let file = tempfile::NamedTempFile::new().unwrap();
        let pem = key.to_pkcs8_pem(LineEnding::LF).unwrap();
        std::fs::write(file.path(), pem.as_bytes()).unwrap();
        let load = || {
            ApnsHttp2Provider::load(
                file.path(),
                "team".into(),
                "key".into(),
                "custom.ios".into(),
                "custom.mac".into(),
            )
        };
        file.as_file()
            .set_permissions(Permissions::from_mode(0o644))
            .unwrap();
        assert!(load().is_err());
        file.as_file()
            .set_permissions(Permissions::from_mode(0o600))
            .unwrap();
        let provider = load().unwrap();
        let first = provider.authorization(10).unwrap();
        assert!(first.is_sensitive());
        assert_eq!(first, provider.authorization(3009).unwrap());
        assert_ne!(first, provider.authorization(3010).unwrap());
        let data = first.to_str().unwrap().strip_prefix("bearer ").unwrap();
        let (input, signature) = data.rsplit_once('.').unwrap();
        let bytes = B64.decode(signature).unwrap();
        assert_eq!(bytes.len(), 64);
        key.verifying_key()
            .verify(input.as_bytes(), &Signature::from_slice(&bytes).unwrap())
            .unwrap();
        let (header, claims) = input.split_once('.').unwrap();
        let decode =
            |part: &str| serde_json::from_slice::<Value>(&B64.decode(part).unwrap()).unwrap();
        assert_eq!(decode(header), json!({"alg":"ES256","kid":"key"}));
        assert_eq!(decode(claims), json!({"iss":"team","iat":10}));
        for (environment, platform, topic, host, expires_at) in [
            (
                "sandbox",
                "ios",
                "custom.ios",
                "api.sandbox.push.apple.com",
                None,
            ),
            (
                "production",
                "macos",
                "custom.mac",
                "api.push.apple.com",
                Some(4_070_908_800),
            ),
        ] {
            let request = provider
                .request(&Notification {
                    kind: PushKind::Alert,
                    platform: platform.into(),
                    environment: environment.into(),
                    token_hex: "ab".into(),
                    request_id: "req".into(),
                    payload: Value::Null,
                    expires_at,
                    credential_id: String::new(),
                    rotated_at: 0,
                    registered_at: 0,
                    event_seq: 0,
                })
                .unwrap();
            assert_eq!(request.version(), axum::http::Version::HTTP_2);
            assert_eq!(request.uri().host(), Some(host));
            assert_eq!(request.uri().path(), "/3/device/ab");
            assert_eq!(request.headers()["apns-topic"], topic);
            assert_eq!(request.headers()["apns-push-type"], "alert");
            assert_eq!(request.headers()["apns-collapse-id"], "req");
            assert_eq!(
                request
                    .headers()
                    .get("apns-expiration")
                    .map(|value| value.to_str().unwrap()),
                expires_at.map(|_| "4070908800")
            );
        }
        let request = provider
            .request(&Notification {
                kind: PushKind::Clear,
                platform: "ios".into(),
                environment: "sandbox".into(),
                token_hex: "ab".into(),
                request_id: "req".into(),
                payload: json!({"aps":{"badge":0,"content-available":1}}),
                expires_at: None,
                credential_id: String::new(),
                rotated_at: 0,
                registered_at: 0,
                event_seq: 0,
            })
            .unwrap();
        assert_eq!(request.headers()["apns-push-type"], "background");
        assert_eq!(request.headers()["apns-priority"], "5");
        assert_eq!(request.headers()["apns-collapse-id"], "req");
        assert!(!request.headers().contains_key("apns-expiration"));
    }

    #[test]
    fn configured_provider_requires_explicit_topics() {
        for missing in ["MEATBOX_APNS_IOS_TOPIC", "MEATBOX_APNS_MAC_TOPIC"] {
            let error = provider_from(|name| (name != missing).then(|| "value".into()))
                .err()
                .unwrap();
            assert_eq!(error.to_string(), format!("missing {missing}"));
        }
        let empty =
            provider_from(|name| Some(if name.ends_with("TOPIC") { "" } else { "v" }.into()));
        assert_eq!(
            empty.err().unwrap().to_string(),
            "missing MEATBOX_APNS_IOS_TOPIC"
        );
        assert!(!provider_from(|_| None).unwrap().available());
    }

    #[test]
    fn response_delivery_table() {
        for (code, body, expected_reason, expected_time) in [
            (200, r#"{"reason":"ignored","timestamp":1}"#, None, None),
            (
                400,
                r#"{"reason":" BadDeviceToken ","timestamp":1}"#,
                Some("BadDeviceToken"),
                None,
            ),
            (400, "{}", None, None),
            (400, r#"{"reason":" "}"#, None, None),
            (400, r#"{"reason":42}"#, None, None),
            (400, "{", None, None),
            (400, "bad request", None, None),
            (400, "", None, None),
            (
                410,
                r#"{"reason":"Unregistered","timestamp":1700000000123}"#,
                Some("Unregistered"),
                Some(1700000000123),
            ),
            (
                410,
                r#"{"reason":"Unregistered"}"#,
                Some("Unregistered"),
                None,
            ),
            (410, r#"{"timestamp":1}"#, None, Some(1)),
            (410, "", None, None),
            (503, r#"{"reason":"Shutdown"}"#, Some("Shutdown"), None),
            (503, "", None, None),
        ] {
            let Delivery::Response {
                status,
                reason,
                timestamp_ms,
            } = response_delivery(StatusCode::from_u16(code).unwrap(), body.as_bytes())
            else {
                panic!("expected an HTTP response");
            };
            assert_eq!(status, code);
            assert_eq!(reason.as_deref(), expected_reason);
            assert_eq!(timestamp_ms, expected_time);
        }
    }

    #[test]
    fn fifo_key_is_rejected_without_blocking() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("key.p8");
        let made = std::process::Command::new("mkfifo")
            .args(["-m", "600"])
            .arg(&path)
            .status()
            .unwrap();
        assert!(made.success());
        let (sender, loaded) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let result = ApnsHttp2Provider::load(
                &path,
                "team".into(),
                "key".into(),
                "custom.ios".into(),
                "custom.mac".into(),
            );
            sender.send(result.is_err()).unwrap();
        });
        assert!(loaded.recv_timeout(Duration::from_secs(5)).unwrap());
    }
}
