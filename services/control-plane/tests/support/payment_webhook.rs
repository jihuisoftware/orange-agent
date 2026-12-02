use axum::{Router, body::Body, http::Request};
use hmac::{Hmac, KeyInit, Mac};
use serde_json::Value;
use sha2::Sha256;
use tower::ServiceExt;

pub(super) async fn webhook(app: &Router, event: &Value, key: &str, t: i64, alter: bool) -> u16 {
    let bytes = event.to_string();
    let mut mac = Hmac::<Sha256>::new_from_slice(key.as_bytes()).expect("fixture HMAC");
    mac.update(format!("{t}.{bytes}").as_bytes());
    let tag = hex::encode(mac.finalize().into_bytes());
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/payment-events/stripe-test")
                .header("stripe-signature", format!("t={t},v1={tag}"))
                .body(Body::from(if alter { bytes + " " } else { bytes }))
                .expect("signed event request"),
        )
        .await
        .expect("webhook router")
        .status()
        .as_u16()
}
