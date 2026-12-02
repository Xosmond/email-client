#![allow(dead_code)]

use gato_relay::apns::{FakeSender, Notifier};
use gato_relay::supervisor::Supervisor;
use gato_relay::{App, Timing};
use std::sync::Arc;

pub const PSK: [u8; 32] = [7u8; 32];

pub fn build_app(pool: sqlx::PgPool, fake: FakeSender, timing: Timing, accept_invalid_certs: bool) -> Arc<App> {
    Arc::new(App {
        pool: pool.clone(),
        psk: PSK,
        master_key: gato_relay::crypto::random_key(),
        notifier: Notifier::new(pool, Arc::new(fake)),
        http: gato_relay::http_client(),
        tls: gato_relay::imap_tls(accept_invalid_certs),
        supervisor: Supervisor::new(),
        timing,
    })
}

pub fn now_ts() -> String {
    chrono::Utc::now().timestamp().to_string()
}

/// (timestamp, signature) headers for a request.
pub fn sign(method: &str, path: &str, body: &[u8]) -> (String, String) {
    let ts = now_ts();
    let sig = gato_relay::crypto::sign_request(&PSK, &ts, method, path, body);
    (ts, sig)
}
