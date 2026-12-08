//! HTTP API (protocol §5) and the HMAC verification layer (protocol §2).

use crate::db::{self, AccountRow, Device};
use crate::{App, crypto};
use axum::body::{Body, Bytes};
use axum::extract::{DefaultBodyLimit, Path, Request, State};
use axum::http::StatusCode;
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use chrono::SecondsFormat;
use serde::Deserialize;
use serde_json::json;
use std::collections::HashMap;
use std::sync::Arc;
use uuid::Uuid;

pub const MAX_BODY: usize = 64 * 1024;
pub const MAX_SKEW_SECS: i64 = 300;

pub fn router(app: Arc<App>) -> Router {
    let v1 = Router::new()
        .route("/v1/accounts/{id}", put(put_account).delete(delete_account))
        .route("/v1/devices", post(post_device))
        .route("/v1/devices/{token}", delete(delete_device))
        .route("/v1/status", get(status))
        .route("/v1/test-notification", post(test_notification))
        .route_layer(middleware::from_fn_with_state(app.clone(), verify_signature));
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .merge(v1)
        .layer(DefaultBodyLimit::max(MAX_BODY))
        .with_state(app)
}

pub fn error(status: StatusCode, code: &str, message: impl Into<String>) -> Response {
    (status, Json(json!({ "error": code, "message": message.into() }))).into_response()
}

fn unauthorized(msg: &str) -> Response {
    error(StatusCode::UNAUTHORIZED, "unauthorized", msg)
}

fn internal(e: sqlx::Error) -> Response {
    tracing::error!(error = %e, "database error");
    error(StatusCode::INTERNAL_SERVER_ERROR, "internal", "database error")
}

/// Checks `X-Gato-Timestamp` / `X-Gato-Signature` over
/// `ts\nMETHOD\npath?query\nhex(sha256(body))`, ±300 s, constant time.
pub async fn verify_signature(State(app): State<Arc<App>>, req: Request, next: Next) -> Response {
    let (parts, body) = req.into_parts();
    let header = |name: &str| {
        parts
            .headers
            .get(name)
            .and_then(|v| v.to_str().ok())
            .map(str::to_string)
    };
    let (Some(ts), Some(sig)) = (header("x-gato-timestamp"), header("x-gato-signature")) else {
        return unauthorized("missing signature headers");
    };
    if ts.is_empty() || ts.len() > 12 || !ts.bytes().all(|b| b.is_ascii_digit()) {
        return unauthorized("bad timestamp");
    }
    let ts_num: i64 = ts.parse().unwrap_or(i64::MIN);
    if (chrono::Utc::now().timestamp() - ts_num).abs() > MAX_SKEW_SECS {
        return unauthorized("timestamp outside the 5 minute window");
    }
    let bytes = match axum::body::to_bytes(body, MAX_BODY).await {
        Ok(b) => b,
        Err(_) => return error(StatusCode::PAYLOAD_TOO_LARGE, "too_large", "body over 64 KB"),
    };
    let path = parts
        .uri
        .path_and_query()
        .map(|p| p.as_str())
        .unwrap_or_else(|| parts.uri.path());
    if !crypto::verify_request(&app.psk, &ts, parts.method.as_str(), path, &bytes, &sig) {
        return unauthorized("bad signature");
    }
    next.run(Request::from_parts(parts, Body::from(bytes))).await
}

fn parse_account_id(id: &str) -> Result<Uuid, Response> {
    match Uuid::parse_str(id) {
        Ok(u) if u.to_string() == id => Ok(u),
        _ => Err(error(
            StatusCode::BAD_REQUEST,
            "invalid_id",
            "account id must be a lowercase UUID",
        )),
    }
}

/// The body is already authenticated by its signature, so a missing or odd
/// Content-Type is tolerated.
fn parse_json<T: serde::de::DeserializeOwned>(body: &[u8]) -> Result<T, Response> {
    serde_json::from_slice(body).map_err(|e| bad(&format!("invalid JSON body: {e}")))
}

fn bad(msg: &str) -> Response {
    error(StatusCode::BAD_REQUEST, "invalid_request", msg)
}

#[derive(Debug, Deserialize)]
pub struct OAuthReq {
    /// "microsoft" (default, Outlook) or "google" (Gmail).
    #[serde(default)]
    pub provider: Option<String>,
    pub client_id: String,
    /// Microsoft only.
    #[serde(default)]
    pub tenant: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct AccountReq {
    pub kind: String,
    pub label: String,
    pub email: String,
    pub host: String,
    #[serde(default = "default_port")]
    pub port: u16,
    pub username: String,
    pub auth: String,
    pub secret: String,
    #[serde(default)]
    pub oauth: Option<OAuthReq>,
    #[serde(default)]
    pub mailboxes: Option<Vec<String>>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_port() -> u16 {
    993
}
fn default_true() -> bool {
    true
}

fn valid_host(h: &str) -> bool {
    !h.is_empty()
        && h.len() <= 253
        && h.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b':' | b'[' | b']'))
}

async fn put_account(State(app): State<Arc<App>>, Path(id): Path<String>, body: Bytes) -> Response {
    let id = match parse_account_id(&id) {
        Ok(u) => u,
        Err(r) => return r,
    };
    let req: AccountReq = match parse_json(&body) {
        Ok(r) => r,
        Err(r) => return r,
    };
    if !matches!(req.kind.as_str(), "gmail" | "icloud" | "outlook" | "imap") {
        return bad("kind must be gmail, icloud, outlook or imap");
    }
    if !matches!(req.auth.as_str(), "password" | "xoauth2") {
        return bad("auth must be password or xoauth2");
    }
    if req.label.trim().is_empty() || req.label.chars().count() > 100 {
        return bad("label is required (max 100 chars)");
    }
    if !req.email.contains('@') || req.email.len() > 320 {
        return bad("email is invalid");
    }
    if !valid_host(&req.host) {
        return bad("host is invalid");
    }
    if req.port == 0 {
        return bad("port is invalid");
    }
    if req.username.is_empty() || req.username.len() > 320 {
        return bad("username is required");
    }
    let (oauth_provider, oauth_client_id, oauth_tenant) = if req.auth == "xoauth2" {
        let Some(o) = &req.oauth else {
            return bad("oauth is required for xoauth2");
        };
        if !crate::oauth::valid_client_id(o.client_id.trim()) {
            return bad("oauth.client_id is invalid");
        }
        match o.provider.as_deref().unwrap_or("microsoft") {
            "microsoft" => match &o.tenant {
                Some(t) if crate::oauth::valid_tenant(t) => (
                    Some("microsoft".to_string()),
                    Some(o.client_id.trim().to_string()),
                    Some(t.clone()),
                ),
                _ => return bad("oauth.tenant is required for microsoft"),
            },
            "google" if req.kind == "gmail" => (Some("google".to_string()), Some(o.client_id.trim().to_string()), None),
            "google" => return bad("google sign-in is only for gmail accounts"),
            _ => return bad("oauth.provider must be microsoft or google"),
        }
    } else {
        (None, None, None)
    };
    let mailboxes = req.mailboxes.clone().unwrap_or_else(|| vec!["INBOX".to_string()]);
    if mailboxes.is_empty() || mailboxes.len() > 50 || mailboxes.iter().any(|m| m.is_empty() || m.len() > 200) {
        return bad("mailboxes is invalid");
    }

    let id_str = id.to_string();
    let plaintext = match crypto::unseal(&app.psk, &id_str, &req.secret) {
        Ok(p) if !p.is_empty() && std::str::from_utf8(&p).is_ok() => p,
        _ => {
            return error(
                StatusCode::BAD_REQUEST,
                "seal_invalid",
                "secret seal does not open for this account",
            );
        }
    };
    let (secret_ct, nonce) = crypto::master_encrypt(&app.master_key, &id_str, &plaintext);
    drop(plaintext);

    let row = AccountRow {
        id,
        kind: req.kind,
        label: req.label.trim().to_string(),
        email: req.email.trim().to_string(),
        host: req.host,
        port: req.port,
        username: req.username,
        auth_kind: req.auth,
        oauth_provider,
        oauth_client_id,
        oauth_tenant,
        mailboxes,
        secret_ct,
        nonce,
        enabled: req.enabled,
    };
    if let Err(e) = db::upsert_account(&app.pool, &row).await {
        return internal(e);
    }
    app.supervisor.restart(&app, id, row.enabled);
    tracing::info!(account = %id, enabled = row.enabled, "account stored");
    StatusCode::NO_CONTENT.into_response()
}

async fn delete_account(State(app): State<Arc<App>>, Path(id): Path<String>) -> Response {
    let id = match parse_account_id(&id) {
        Ok(u) => u,
        Err(r) => return r,
    };
    app.supervisor.stop(id);
    if let Err(e) = db::delete_account(&app.pool, id).await {
        return internal(e);
    }
    tracing::info!(account = %id, "account deleted");
    StatusCode::NO_CONTENT.into_response()
}

#[derive(Debug, Deserialize)]
pub struct DeviceReq {
    pub token: String,
    pub env: String,
    pub bundle_id: String,
    pub preview: String,
}

fn valid_token(t: &str) -> bool {
    (32..=200).contains(&t.len()) && t.len().is_multiple_of(2) && t.bytes().all(|b| b.is_ascii_hexdigit())
}

async fn post_device(State(app): State<Arc<App>>, body: Bytes) -> Response {
    let req: DeviceReq = match parse_json(&body) {
        Ok(r) => r,
        Err(r) => return r,
    };
    let token = req.token.to_ascii_lowercase();
    if !valid_token(&token) {
        return bad("token must be the APNs device token in hex");
    }
    if !matches!(req.env.as_str(), "sandbox" | "production") {
        return bad("env must be sandbox or production");
    }
    if crate::apns::Preview::parse(&req.preview).is_none() {
        return bad("preview must be full, sender or none");
    }
    if req.bundle_id.is_empty()
        || req.bundle_id.len() > 155
        || !req
            .bundle_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return bad("bundle_id is invalid");
    }
    let d = Device {
        token,
        env: req.env,
        bundle_id: req.bundle_id,
        preview: req.preview,
    };
    if let Err(e) = db::upsert_device(&app.pool, &d).await {
        return internal(e);
    }
    tracing::info!(env = %d.env, "device registered");
    StatusCode::NO_CONTENT.into_response()
}

async fn delete_device(State(app): State<Arc<App>>, Path(token): Path<String>) -> Response {
    if let Err(e) = db::delete_device(&app.pool, &token.to_ascii_lowercase()).await {
        return internal(e);
    }
    StatusCode::NO_CONTENT.into_response()
}

async fn status(State(app): State<Arc<App>>) -> Response {
    let accounts = match db::list_accounts(&app.pool).await {
        Ok(a) => a,
        Err(e) => return internal(e),
    };
    let devices = match db::count_devices(&app.pool).await {
        Ok(n) => n,
        Err(e) => return internal(e),
    };
    let last: HashMap<Uuid, chrono::DateTime<chrono::Utc>> = match db::last_notifications(&app.pool).await {
        Ok(v) => v.into_iter().collect(),
        Err(e) => return internal(e),
    };
    let ts = |t: chrono::DateTime<chrono::Utc>| t.to_rfc3339_opts(SecondsFormat::Secs, true);
    let list: Vec<_> = accounts
        .iter()
        .map(|a| {
            let st = app.supervisor.status(a.id);
            let (state, since, detail) = match (&st, a.enabled) {
                (_, false) => (
                    "disabled",
                    st.as_ref().map(|s| s.since).unwrap_or_else(chrono::Utc::now),
                    None,
                ),
                (Some(s), true) => (s.state.as_str(), s.since, s.detail.clone()),
                (None, true) => ("connecting", chrono::Utc::now(), None),
            };
            json!({
                "id": a.id.to_string(),
                "label": a.label,
                "kind": a.kind,
                "state": state,
                "since": ts(since),
                "detail": detail,
                "last_notification_at": last.get(&a.id).map(|t| ts(*t)),
            })
        })
        .collect();
    Json(json!({
        "version": env!("CARGO_PKG_VERSION"),
        "devices": devices,
        "accounts": list,
    }))
    .into_response()
}

async fn test_notification(State(app): State<Arc<App>>, _body: Bytes) -> Response {
    tokio::spawn(async move {
        let n = app.notifier.notify_test().await;
        tracing::info!(pushes = n, "test notification sent");
    });
    StatusCode::ACCEPTED.into_response()
}
