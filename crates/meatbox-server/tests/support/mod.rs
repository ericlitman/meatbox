use super::Service;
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
        let dir = tempfile::tempdir().unwrap();
        let service = Service::open(dir.path().into(), "https://inbox.example".into(), true)
            .await
            .unwrap();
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
        let request = Request::builder()
            .method(method)
            .uri(format!("/v1{path}"))
            .header("authorization", format!("Bearer {}", self.token))
            .header("x-meatbox-schema-version", "1")
            .header("content-type", "application/json")
            .body(body)
            .unwrap();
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
        self.call("POST", "/requests", command(), 200).await["requestId"]
            .as_str()
            .unwrap()
            .to_owned()
    }
}

pub fn command() -> Value {
    json!({"mode":"publish","project":"demo","idempotencyKey":"attempt",
        "presentation":{"question":"Choose a color","title":"Palette"},
        "evidence":{"attachments":[]},"interaction":{"kind":"response"}})
}

pub fn submission(rid: &str) -> Value {
    json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"submit",
        "answer":{"kind":"response","text":"red","wrapUp":false}})
}
