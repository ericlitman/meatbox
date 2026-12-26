use super::support::{Client, Inbox};
use meatbox_server::{push::PushProvider, Service, Webhooks};
use serde_json::json;
use std::sync::Arc;

impl Inbox {
    pub async fn with_push_provider(provider: Arc<dyn PushProvider>) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let service = Service::open_with_push_provider(
            dir.path().into(),
            "https://inbox.example".into(),
            true,
            Webhooks::PublicOnly,
            provider,
        )
        .await
        .unwrap();
        Self::from_service(dir, service).await
    }
}

impl Client {
    pub async fn issue(&self, kind: &str) -> (Self, String) {
        let row = self
            .call(
                "POST",
                "/credentials",
                json!({"credentialKind":kind,
            "allowAllProjects":true,"label":"device","allowedOperations":["*"]}),
                201,
            )
            .await;
        (
            Self {
                router: self.router.clone(),
                token: row["token"].as_str().unwrap().into(),
            },
            row["credentialId"].as_str().unwrap().into(),
        )
    }
}
