//! End-to-end: docker Postgres + Dovecot (infra/test), signed API calls over
//! real HTTP, a watcher in IDLE, APPEND → fake APNs sender.
//!
//!     cargo test --test integration -- --ignored --nocapture
//!
//! Starts the stack with `docker compose up -d --build --wait` (idempotent).
//! Set GATO_IT_NO_COMPOSE=1 to skip that step if it is already running.

mod common;

use async_imap::Client;
use gato_relay::apns::{FakeSender, PushRequest};
use gato_relay::{Timing, db};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::net::TcpStream;

const PG_ADMIN: &str = "postgres://gato:gato@127.0.0.1:55432/gato";
const PG_TEST: &str = "postgres://gato:gato@127.0.0.1:55432/gato_it";
const IMAP_HOST: &str = "127.0.0.1";
const IMAP_PORT: u16 = 59993;
const IMAP_PASSWORD: &str = "gato-test-password";
const TOKEN_FULL: &str = "aa00000000000000000000000000000000000000000000000000000000000001";
const TOKEN_NONE: &str = "bb00000000000000000000000000000000000000000000000000000000000002";

fn compose_up() {
    if std::env::var_os("GATO_IT_NO_COMPOSE").is_some() {
        return;
    }
    let file = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../infra/test/docker-compose.yml");
    let st = std::process::Command::new("docker")
        .args(["compose", "-f"])
        .arg(&file)
        .args(["up", "-d", "--build", "--wait"])
        .status()
        .expect("docker not available");
    assert!(st.success(), "docker compose up failed");
}

async fn fresh_db() -> sqlx::PgPool {
    let admin = db::connect(PG_ADMIN, 1).await.expect("postgres on 55432");
    sqlx::query("DROP DATABASE IF EXISTS gato_it WITH (FORCE)")
        .execute(&admin)
        .await
        .unwrap();
    sqlx::query("CREATE DATABASE gato_it").execute(&admin).await.unwrap();
    admin.close().await;
    let pool = db::connect(PG_TEST, 3).await.unwrap();
    db::migrate(&pool).await.unwrap();
    pool
}

struct Api {
    http: reqwest::Client,
    base: String,
}

impl Api {
    async fn call(&self, method: &str, path: &str, body: Option<Value>) -> (u16, String) {
        let bytes = body.map(|b| b.to_string().into_bytes()).unwrap_or_default();
        let (ts, sig) = common::sign(method, path, &bytes);
        let m = reqwest::Method::from_bytes(method.as_bytes()).unwrap();
        let r = self
            .http
            .request(m, format!("{}{}", self.base, path))
            .header("X-Gato-Timestamp", ts)
            .header("X-Gato-Signature", sig)
            .header("Content-Type", "application/json")
            .body(bytes)
            .send()
            .await
            .unwrap();
        let status = r.status().as_u16();
        (status, r.text().await.unwrap())
    }

    async fn status(&self) -> Value {
        let (s, body) = self.call("GET", "/v1/status", None).await;
        assert_eq!(s, 200, "{body}");
        serde_json::from_str(&body).unwrap()
    }

    async fn put_account(&self, id: &str, user: &str, enabled: bool) {
        let secret = gato_relay::crypto::seal(&common::PSK, id, IMAP_PASSWORD.as_bytes());
        let body = json!({
            "kind": "imap", "label": "Pruebas", "email": user, "host": IMAP_HOST, "port": IMAP_PORT,
            "username": user, "auth": "password", "secret": secret,
            "mailboxes": ["INBOX"], "enabled": enabled
        });
        let (s, text) = self.call("PUT", &format!("/v1/accounts/{id}"), Some(body)).await;
        assert_eq!(s, 204, "{text}");
    }

    async fn wait_state(&self, id: &str, want: &str) -> Value {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let st = self.status().await;
            let acct = st["accounts"]
                .as_array()
                .unwrap()
                .iter()
                .find(|a| a["id"] == id)
                .cloned();
            if let Some(a) = &acct
                && a["state"] == want
            {
                return a.clone();
            }
            assert!(Instant::now() < deadline, "account never reached {want}: {st}");
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
}

async fn imap_session(user: &str) -> async_imap::Session<tokio_rustls::client::TlsStream<TcpStream>> {
    let tcp = TcpStream::connect((IMAP_HOST, IMAP_PORT)).await.unwrap();
    let name = rustls::pki_types::ServerName::try_from(IMAP_HOST.to_string()).unwrap();
    let tls = gato_relay::imap_tls(true).connect(name, tcp).await.unwrap();
    let mut client = Client::new(tls);
    client.read_response().await.unwrap().unwrap();
    client.login(user, IMAP_PASSWORD).await.map_err(|(e, _)| e).unwrap()
}

fn message(from: &str, subject: &str) -> Vec<u8> {
    format!(
        "From: {from}\r\nTo: someone@test.local\r\nSubject: {subject}\r\nDate: Wed, 02 Dec 2026 08:40:00 +0000\r\n\
         Message-ID: <{}@test.local>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nCuerpo secreto.\r\n",
        rand_suffix()
    )
    .into_bytes()
}

fn rand_suffix() -> String {
    hex::encode(gato_relay::crypto::random_key()).chars().take(12).collect()
}

async fn wait_pushes(fake: &FakeSender, n: usize) -> Vec<PushRequest> {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let sent = fake.sent.lock().unwrap().clone();
        if sent.len() >= n {
            return sent;
        }
        assert!(
            Instant::now() < deadline,
            "expected {n} pushes, got {}: {sent:?}",
            sent.len()
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
#[ignore = "needs docker: cargo test --test integration -- --ignored"]
async fn end_to_end_idle_to_fake_apns() {
    compose_up();
    let pool = fresh_db().await;
    let fake = FakeSender::default();
    let timing = Timing {
        idle_renew: Duration::from_secs(120),
        poll_interval: Duration::from_secs(5),
        backoff_cap: Duration::from_secs(2),
        auth_retry: Duration::from_secs(5),
        io_timeout: Duration::from_secs(20),
    };
    let app = common::build_app(pool.clone(), fake.clone(), timing, true);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
    let server = tokio::spawn(gato_relay::cli::run_with_listener(app.clone(), listener, async {
        let _ = stop_rx.await;
    }));
    let api = Api {
        http: reqwest::Client::new(),
        base: base.clone(),
    };

    // Unsigned requests are refused over real HTTP too; /healthz is open.
    let r = api.http.get(format!("{base}/v1/status")).send().await.unwrap();
    assert_eq!(r.status().as_u16(), 401);
    let r = api.http.get(format!("{base}/healthz")).send().await.unwrap();
    assert_eq!(r.text().await.unwrap(), "ok");

    // Two devices with different preview modes.
    for (token, preview) in [(TOKEN_FULL, "full"), (TOKEN_NONE, "none")] {
        let body = json!({ "token": token, "env": "sandbox", "bundle_id": "dev.moscoso.gato", "preview": preview });
        let (s, t) = api.call("POST", "/v1/devices", Some(body)).await;
        assert_eq!(s, 204, "{t}");
    }

    // Fresh mailbox per run: Dovecot accepts any username.
    let user = format!("it-{}@test.local", rand_suffix());
    let account_id = uuid_v4();
    // Old mail present before registration must NOT be notified.
    let mut imap = imap_session(&user).await;
    imap.append("INBOX", None, None, message("old@example.com", "Old"))
        .await
        .unwrap();

    api.put_account(&account_id, &user, true).await;
    let a = api.wait_state(&account_id, "idle").await;
    assert_eq!(a["kind"], "imap");
    assert_eq!(a["label"], "Pruebas");
    assert!(a["last_notification_at"].is_null());
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(fake.sent.lock().unwrap().is_empty(), "old mail must not be notified");

    // \Seen mail and mail from the account itself are skipped; the real one is pushed.
    imap.append("INBOX", Some("(\\Seen)"), None, message("ana@example.com", "Ya leido"))
        .await
        .unwrap();
    imap.append("INBOX", None, None, message(&user, "Enviado por mi"))
        .await
        .unwrap();
    imap.append(
        "INBOX",
        None,
        None,
        message(
            "=?utf-8?Q?Ana_P=C3=A9rez?= <ana@example.com>",
            "=?utf-8?Q?Factura_de_noviembre?=",
        ),
    )
    .await
    .unwrap();

    let sent = wait_pushes(&fake, 2).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    let sent_after = fake.sent.lock().unwrap().clone();
    assert_eq!(sent_after.len(), 2, "exactly one alert per device: {sent_after:?}");
    let full = sent.iter().find(|p| p.token == TOKEN_FULL).expect("full device");
    let none = sent.iter().find(|p| p.token == TOKEN_NONE).expect("none device");
    assert_eq!(full.topic, "dev.moscoso.gato");
    assert_eq!(full.env, "sandbox");
    assert_eq!(full.payload["aps"]["alert"]["title"], "Ana Pérez");
    assert_eq!(full.payload["aps"]["alert"]["subtitle"], "Pruebas");
    assert_eq!(full.payload["aps"]["alert"]["body"], "Factura de noviembre");
    assert_eq!(full.payload["aps"]["thread-id"], format!("{account_id}:INBOX"));
    assert_eq!(full.payload["aps"]["mutable-content"], 1);
    assert_eq!(full.payload["acct"], account_id.as_str());
    assert_eq!(full.payload["mbox"], "INBOX");
    assert_eq!(full.payload["uid"], 4, "old=1, seen=2, own=3, real=4");
    let uidv = full.payload["uidv"].as_u64().unwrap();
    assert!(uidv > 0);
    assert_eq!(none.payload["aps"]["alert"]["title"], "Correo nuevo");
    assert_eq!(none.payload["aps"]["alert"]["body"], "Abre Gato para leerlo");

    let a = api.wait_state(&account_id, "idle").await;
    assert!(a["last_notification_at"].is_string(), "{a}");
    let st = db::get_mailbox_state(&pool, account_id.parse().unwrap(), "INBOX")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(st.last_uid, 4);
    assert_eq!(u64::from(st.uidvalidity), uidv);

    // Summary: disable, drop 6 messages, re-enable → catch-up sees 6 at once.
    // Meanwhile APNs reports the "none" device as gone → it gets deleted.
    api.put_account(&account_id, &user, false).await;
    api.wait_state(&account_id, "disabled").await;
    for i in 0..6 {
        imap.append("INBOX", None, None, message("bulk@example.com", &format!("Bulk {i}")))
            .await
            .unwrap();
    }
    fake.gone_tokens.lock().unwrap().push(TOKEN_NONE.to_string());
    api.put_account(&account_id, &user, true).await;
    let sent = wait_pushes(&fake, 3).await;
    let summary = &sent[2];
    assert_eq!(summary.token, TOKEN_FULL);
    assert_eq!(summary.payload["aps"]["alert"]["title"], "6 correos nuevos");
    assert_eq!(summary.payload["aps"]["alert"]["body"], "Abre Gato para leerlos");
    assert_eq!(summary.payload["uid"], 10);
    api.wait_state(&account_id, "idle").await;
    let st = api.status().await;
    assert_eq!(st["devices"], 1, "410 device deleted: {st}");
    assert_eq!(st["version"], env!("CARGO_PKG_VERSION"));

    // Test notification reaches the remaining device.
    let (s, _) = api.call("POST", "/v1/test-notification", None).await;
    assert_eq!(s, 202);
    let sent = wait_pushes(&fake, 4).await;
    assert_eq!(sent[3].payload["aps"]["alert"]["title"], "Gato");

    // Wrong password → auth_error.
    let bad_id = uuid_v4();
    let secret = gato_relay::crypto::seal(&common::PSK, &bad_id, b"wrong-password");
    let body = json!({
        "kind": "imap", "label": "Mala", "email": "bad@test.local", "host": IMAP_HOST, "port": IMAP_PORT,
        "username": "bad@test.local", "auth": "password", "secret": secret
    });
    let (s, t) = api.call("PUT", &format!("/v1/accounts/{bad_id}"), Some(body)).await;
    assert_eq!(s, 204, "{t}");
    let bad = api.wait_state(&bad_id, "auth_error").await;
    assert!(bad["detail"].as_str().unwrap().contains("NO"), "{bad}");

    // DELETE is idempotent and removes everything.
    for id in [&account_id, &bad_id, &account_id] {
        let (s, _) = api.call("DELETE", &format!("/v1/accounts/{id}"), None).await;
        assert_eq!(s, 204);
    }
    let (s, _) = api.call("DELETE", &format!("/v1/devices/{TOKEN_FULL}"), None).await;
    assert_eq!(s, 204);
    let st = api.status().await;
    assert_eq!(st["accounts"].as_array().unwrap().len(), 0);
    assert_eq!(st["devices"], 0);
    let n: i64 = sqlx::query_scalar("SELECT count(*) FROM mailbox_state")
        .fetch_one(&pool)
        .await
        .unwrap();
    assert_eq!(n, 0);

    imap.logout().await.ok();
    stop_tx.send(()).unwrap();
    server.await.unwrap().unwrap();
    let _ = Arc::strong_count(&app);
}

fn uuid_v4() -> String {
    let mut b = gato_relay::crypto::random_key();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex::encode(&b[..16]);
    format!(
        "{}-{}-{}-{}-{}",
        &h[0..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..32]
    )
}
