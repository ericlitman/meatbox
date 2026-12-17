use axum::{
    body::{to_bytes, Body},
    extract::ConnectInfo,
    http::{request::Builder, HeaderMap, Request},
    Router,
};
use serde_json::Value;
use std::net::SocketAddr;
use tower::ServiceExt;

pub fn request(method: &str, path: &str, token: Option<&str>) -> Builder {
    let request = Request::builder()
        .method(method)
        .uri(path)
        .header("content-type", "application/json")
        .header("x-meatbox-schema-version", "1")
        .extension(ConnectInfo("127.0.0.1:1234".parse::<SocketAddr>().unwrap()));
    match token {
        Some(token) => request.header("authorization", format!("Bearer {token}")),
        None => request,
    }
}

pub async fn send(router: Router, request: Builder, body: Value) -> (u16, HeaderMap, Value) {
    let response = router
        .oneshot(request.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    let status = response.status().as_u16();
    let headers = response.headers().clone();
    let body = to_bytes(response.into_body(), usize::MAX).await.unwrap();
    let body = serde_json::from_slice(&body).unwrap_or(Value::Null);
    (status, headers, body)
}

pub async fn post(router: Router, path: &str, token: Option<&str>, body: Value) -> (u16, Value) {
    let (status, _, body) = send(router, request("POST", path, token), body).await;
    (status, body)
}
