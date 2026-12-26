use super::{Service, Webhooks};
use axum::{
    body::{to_bytes, Body},
    http::Request,
    Router,
};
use serde_json::{json, Value};
use tower::ServiceExt;

pub struct Inbox {
    pub service: Service,
    pub owner: Client,
    pub dir: tempfile::TempDir,
}

#[derive(Clone)]
pub struct Client {
    pub router: Router,
    pub token: String,
}

impl Inbox {
    pub async fn open() -> Self {
        Self::with(Webhooks::PublicOnly).await
    }

    pub async fn with(webhooks: Webhooks) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let service = Service::open(
            dir.path().into(),
            "https://inbox.example".into(),
            true,
            webhooks,
        )
        .await
        .unwrap();
        Self::from_service(dir, service).await
    }

    pub async fn from_service(dir: tempfile::TempDir, service: Service) -> Self {
        let owner = Client {
            router: service.router(),
            token: service.bootstrap_token.clone().unwrap(),
        };
        owner
            .call("POST", "/projects", json!({"slug":"demo"}), 201)
            .await;
        Self {
            service,
            owner,
            dir,
        }
    }
}

impl Client {
    pub async fn raw(&self, method: &str, path: &str, body: Body) -> (u16, Value) {
        self.send(method, path, body, &[]).await
    }
    pub async fn send(
        &self,
        method: &str,
        path: &str,
        body: Body,
        headers: &[(&str, &str)],
    ) -> (u16, Value) {
        let mut request = Request::builder()
            .method(method)
            .uri(format!("/v1{path}"))
            .header("authorization", format!("Bearer {}", self.token))
            .header("x-meatbox-schema-version", "1")
            .header("content-type", "application/json");
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let request = request.body(body).unwrap();
        let response = self.router.clone().oneshot(request).await.unwrap();
        let status = response.status().as_u16();
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let data = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| json!(String::from_utf8_lossy(&bytes)));
        (status, data)
    }
    pub async fn call(&self, method: &str, path: &str, body: Value, expected: u16) -> Value {
        let (status, data) = self.raw(method, path, Body::from(body.to_string())).await;
        assert_eq!(status, expected, "{method} {path} {data}");
        data
    }
    pub async fn create(&self) -> String {
        self.create_with("attempt").await
    }
    pub async fn create_with(&self, key: &str) -> String {
        let mut input = command();
        input["idempotencyKey"] = json!(key);
        self.call("POST", "/requests", input, 200).await["requestId"]
            .as_str()
            .unwrap()
            .to_owned()
    }
}

pub fn command() -> Value {
    json!({"mode":"publish","project":"demo","idempotencyKey":"attempt",
        "presentation":{"question":"Choose a color","title":"Palette",
            "threadUrl":"https://inbox.example.invalid/t/palette"},
        "evidence":{"attachments":[]},"interaction":{"kind":"response"}})
}

pub fn submission(rid: &str) -> Value {
    json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"submit",
        "answer":{"kind":"response","text":"red","wrapUp":false}})
}
