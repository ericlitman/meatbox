use super::*;
use crate::push::{Delivery, NoopPushProvider, Notification, PushProvider};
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
use std::{env, fs::File, io::Read, os::unix::fs::PermissionsExt, path::Path, sync::Mutex};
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
    let Some(path) = env::var_os("MEATBOX_APNS_KEY_PATH") else {
        return Ok(Arc::new(NoopPushProvider));
    };
    Ok(Arc::new(ApnsHttp2Provider::load(
        Path::new(&path),
        env::var("MEATBOX_APNS_TEAM_ID").map_err(|_| "missing APNs team ID")?,
        env::var("MEATBOX_APNS_KEY_ID").map_err(|_| "missing APNs key ID")?,
        env::var("MEATBOX_APNS_IOS_TOPIC").unwrap_or_else(|_| "com.meatbox.ios".into()),
        env::var("MEATBOX_APNS_MAC_TOPIC").unwrap_or_else(|_| "com.meatbox.mac".into()),
    )?))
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
        let mut file = File::open(path)?;
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.permissions().mode() & 0o7777 != 0o600 {
            return Err("APNs signing key must be a regular file with permissions 0600".into());
        }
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
        Request::post(format!("https://{host}/3/device/{}", job.token_hex))
            .version(axum::http::Version::HTTP_2)
            .header("authorization", self.authorization(now())?)
            .header("apns-topic", topic)
            .header("apns-push-type", "alert")
            .header("apns-collapse-id", collapse_id(&job.request_id))
            .header("content-type", "application/json")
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
            match tokio::time::timeout(Duration::from_secs(5), self.client.request(request)).await {
                Ok(Ok(response)) => Delivery::Response(response.status()),
                _ => Delivery::Unavailable,
            }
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
        for (environment, platform, topic, host) in [
            ("sandbox", "ios", "custom.ios", "api.sandbox.push.apple.com"),
            ("production", "macos", "custom.mac", "api.push.apple.com"),
        ] {
            let request = provider
                .request(&Notification {
                    platform: platform.into(),
                    environment: environment.into(),
                    token_hex: "ab".into(),
                    request_id: "req".into(),
                    payload: Value::Null,
                    credential_id: String::new(),
                    rotated_at: 0,
                })
                .unwrap();
            assert_eq!(request.version(), axum::http::Version::HTTP_2);
            assert_eq!(request.uri().host(), Some(host));
            assert_eq!(request.uri().path(), "/3/device/ab");
            assert_eq!(request.headers()["apns-topic"], topic);
            assert_eq!(request.headers()["apns-push-type"], "alert");
            assert_eq!(request.headers()["apns-collapse-id"], "req");
        }
    }
}
