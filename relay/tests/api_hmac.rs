//! HMAC verification layer: no database needed (the pool is lazy and the
//! rejected requests never reach a handler).

mod common;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use gato_relay::apns::FakeSender;
use gato_relay::{Timing, api};
use http_body_util::BodyExt;
use tower::ServiceExt;

fn router() -> axum::Router {
    let pool = sqlx::postgres::PgPoolOptions::new()
        .connect_lazy("postgres://nobody@127.0.0.1:1/none")
        .unwrap();
    api::router(common::build_app(pool, FakeSender::default(), Timing::default(), false))
}

fn req(method: &str, path: &str, ts: Option<&str>, sig: Option<&str>, body: &'static [u8]) -> Request<Body> {
    let mut b = Request::builder().method(method).uri(path);
    if let Some(ts) = ts {
        b = b.header("X-Gato-Timestamp", ts);
    }
    if let Some(sig) = sig {
        b = b.header("X-Gato-Signature", sig);
    }
    b.body(Body::from(body)).unwrap()
}

async fn call(r: Request<Body>) -> (StatusCode, String) {
    let resp = router().oneshot(r).await.unwrap();
    let status = resp.status();
    let body = resp.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&body).into_owned())
}

#[tokio::test]
async fn healthz_needs_no_signature() {
    let (s, body) = call(req("GET", "/healthz", None, None, b"")).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(body, "ok");
}

#[tokio::test]
async fn missing_headers_rejected() {
    let (s, body) = call(req("GET", "/v1/status", None, None, b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    assert!(body.contains("\"error\":\"unauthorized\""), "{body}");
    let ts = common::now_ts();
    let (s, _) = call(req("GET", "/v1/status", Some(&ts), None, b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn bad_signature_rejected() {
    let (ts, sig) = common::sign("GET", "/v1/status", b"");
    // wrong path
    let (s, _) = call(req("GET", "/v1/status?x=1", Some(&ts), Some(&sig), b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    // wrong method
    let (s, _) = call(req("POST", "/v1/test-notification", Some(&ts), Some(&sig), b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    // flipped hex digit
    let mut bad = sig.clone().into_bytes();
    bad[0] = if bad[0] == b'0' { b'1' } else { b'0' };
    let (s, _) = call(req(
        "GET",
        "/v1/status",
        Some(&ts),
        Some(std::str::from_utf8(&bad).unwrap()),
        b"",
    ))
    .await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    // garbage
    let (s, _) = call(req("GET", "/v1/status", Some(&ts), Some("nothex"), b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    // body tampered
    let (ts, sig) = common::sign("POST", "/v1/devices", b"{}");
    let (s, _) = call(req("POST", "/v1/devices", Some(&ts), Some(&sig), b"{\"a\":1}")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
    // signed with another key (protocol vector key)
    let other = gato_relay::crypto::sign_request(&[0u8; 32], &ts, "GET", "/v1/status", b"");
    let (s, _) = call(req("GET", "/v1/status", Some(&ts), Some(&other), b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn expired_or_future_timestamp_rejected() {
    for delta in [-301i64, 301, -100_000] {
        let ts = (chrono::Utc::now().timestamp() + delta).to_string();
        let sig = gato_relay::crypto::sign_request(&common::PSK, &ts, "GET", "/v1/status", b"");
        let (s, body) = call(req("GET", "/v1/status", Some(&ts), Some(&sig), b"")).await;
        assert_eq!(s, StatusCode::UNAUTHORIZED, "delta {delta}");
        assert!(body.contains("window"), "{body}");
    }
    let sig = gato_relay::crypto::sign_request(&common::PSK, "-5", "GET", "/v1/status", b"");
    let (s, _) = call(req("GET", "/v1/status", Some("-5"), Some(&sig), b"")).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn valid_signature_passes_through() {
    // Within the window (a few seconds of skew is fine).
    let ts = (chrono::Utc::now().timestamp() - 200).to_string();
    let sig = gato_relay::crypto::sign_request(&common::PSK, &ts, "POST", "/v1/test-notification", b"");
    let (s, _) = call(req("POST", "/v1/test-notification", Some(&ts), Some(&sig), b"")).await;
    assert_eq!(s, StatusCode::ACCEPTED);
    // Validation runs after the signature: bad JSON is a 400 in protocol format.
    let body: &'static [u8] = b"{\"token\":\"zz\"}";
    let (ts, sig) = common::sign("POST", "/v1/devices", body);
    let (s, text) = call(req("POST", "/v1/devices", Some(&ts), Some(&sig), body)).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(text.contains("\"error\":\"invalid_request\""), "{text}");
}

#[tokio::test]
async fn body_over_64k_rejected() {
    let big: &'static [u8] = Box::leak(vec![b'a'; 64 * 1024 + 1].into_boxed_slice());
    let (ts, sig) = common::sign("POST", "/v1/devices", big);
    let (s, _) = call(req("POST", "/v1/devices", Some(&ts), Some(&sig), big)).await;
    assert_eq!(s, StatusCode::PAYLOAD_TOO_LARGE);
}

#[tokio::test]
async fn put_account_rejects_bad_seal_and_ids() {
    let id = "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d";
    // Seal made for ANOTHER account id: AAD mismatch → seal_invalid.
    let secret = gato_relay::crypto::seal(&common::PSK, "00000000-0000-4000-8000-000000000000", b"pw");
    let body = serde_json::json!({
        "kind": "imap", "label": "L", "email": "a@b.c", "host": "imap.b.c", "port": 993,
        "username": "a@b.c", "auth": "password", "secret": secret, "mailboxes": ["INBOX"], "enabled": true
    })
    .to_string();
    let body: &'static [u8] = Box::leak(body.into_bytes().into_boxed_slice());
    let path = format!("/v1/accounts/{id}");
    let (ts, sig) = common::sign("PUT", &path, body);
    let (s, text) = call(req("PUT", &path, Some(&ts), Some(&sig), body)).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(text.contains("seal_invalid"), "{text}");

    let upper = "/v1/accounts/7B1C2D3E-4F50-4A6B-8C7D-9E0F1A2B3C4D";
    let (ts, sig) = common::sign("PUT", upper, body);
    let (s, text) = call(req("PUT", upper, Some(&ts), Some(&sig), body)).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(text.contains("invalid_id"), "{text}");

    let missing: &'static [u8] = b"{\"kind\":\"gmail\",\"label\":\"Personal\"}";
    let (ts, sig) = common::sign("PUT", &path, missing);
    let (s, text) = call(req("PUT", &path, Some(&ts), Some(&sig), missing)).await;
    assert_eq!(s, StatusCode::BAD_REQUEST);
    assert!(text.contains("invalid_request"), "{text}");
}
