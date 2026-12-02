//! APNs: payload construction (protocol §6), a `PushSender` trait, the real
//! HTTP/2 token-based sender and an in-memory fake for tests.

use crate::config::ApnsConfig;
use jsonwebtoken::{Algorithm, EncodingKey, Header};
use serde_json::{Value, json};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const SANDBOX_HOST: &str = "api.sandbox.push.apple.com";
pub const PRODUCTION_HOST: &str = "api.push.apple.com";
const JWT_MAX_AGE: Duration = Duration::from_secs(50 * 60);
const MAX_SENDER_CHARS: usize = 120;
const MAX_SUBJECT_CHARS: usize = 240;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Preview {
    Full,
    Sender,
    None,
}

impl Preview {
    pub fn parse(s: &str) -> Option<Preview> {
        match s {
            "full" => Some(Preview::Full),
            "sender" => Some(Preview::Sender),
            "none" => Some(Preview::None),
            _ => None,
        }
    }
}

/// What happened, independent of who receives it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Alert {
    Message {
        sender: String,
        subject: String,
        uid: u32,
    },
    /// More than 5 new messages at once.
    Summary {
        count: usize,
        uid: u32,
    },
}

#[derive(Debug, Clone)]
pub struct AlertContext<'a> {
    pub account_id: &'a str,
    pub label: &'a str,
    pub mailbox: &'a str,
    pub uidvalidity: u32,
}

fn truncate(s: &str, max: usize) -> String {
    let s = s.trim();
    if s.chars().count() <= max {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max - 1).collect();
    out.push('…');
    out
}

/// Builds the APNs JSON for one device according to its preview mode.
pub fn build_payload(ctx: &AlertContext<'_>, alert: &Alert, preview: Preview) -> Value {
    let (title, body, uid) = match alert {
        Alert::Message { sender, subject, uid } => {
            let sender = truncate(sender, MAX_SENDER_CHARS);
            let subject = if subject.trim().is_empty() {
                "(sin asunto)".to_string()
            } else {
                truncate(subject, MAX_SUBJECT_CHARS)
            };
            let (t, b) = match preview {
                Preview::Full => (sender, subject),
                Preview::Sender => (sender, "Correo nuevo".to_string()),
                Preview::None => ("Correo nuevo".to_string(), "Abre Gato para leerlo".to_string()),
            };
            (t, b, *uid)
        }
        Alert::Summary { count, uid } => (
            format!("{count} correos nuevos"),
            "Abre Gato para leerlos".to_string(),
            *uid,
        ),
    };
    json!({
        "aps": {
            "alert": { "title": title, "subtitle": ctx.label, "body": body },
            "thread-id": format!("{}:{}", ctx.account_id, ctx.mailbox),
            "mutable-content": 1,
            "sound": "default"
        },
        "acct": ctx.account_id,
        "mbox": ctx.mailbox,
        "uid": uid,
        "uidv": ctx.uidvalidity
    })
}

/// "Send test notification" from the Relay screen.
pub fn test_payload() -> Value {
    json!({
        "aps": {
            "alert": { "title": "Gato", "subtitle": "Relay", "body": "Aviso de prueba: el relay funciona" },
            "sound": "default"
        }
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PushRequest {
    pub token: String,
    pub env: String,
    pub topic: String,
    pub payload: Value,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushOutcome {
    Sent {
        apns_id: Option<String>,
    },
    /// 410 or BadDeviceToken: the device must be forgotten.
    DeviceGone {
        reason: String,
    },
    Failed {
        reason: String,
    },
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub trait PushSender: Send + Sync {
    fn send<'a>(&'a self, req: &'a PushRequest) -> BoxFuture<'a, PushOutcome>;
}

/// Used when `[apns]` is not configured: logs and drops.
pub struct DisabledSender;

impl PushSender for DisabledSender {
    fn send<'a>(&'a self, _req: &'a PushRequest) -> BoxFuture<'a, PushOutcome> {
        Box::pin(async {
            tracing::warn!("APNs not configured; push dropped");
            PushOutcome::Failed {
                reason: "apns_not_configured".into(),
            }
        })
    }
}

/// Records every request; for tests.
#[derive(Default, Clone)]
pub struct FakeSender {
    pub sent: Arc<Mutex<Vec<PushRequest>>>,
    /// Tokens for which the fake answers 410 Unregistered.
    pub gone_tokens: Arc<Mutex<Vec<String>>>,
}

impl PushSender for FakeSender {
    fn send<'a>(&'a self, req: &'a PushRequest) -> BoxFuture<'a, PushOutcome> {
        Box::pin(async move {
            if self.gone_tokens.lock().unwrap().contains(&req.token) {
                return PushOutcome::DeviceGone {
                    reason: "Unregistered".into(),
                };
            }
            let mut sent = self.sent.lock().unwrap();
            sent.push(req.clone());
            PushOutcome::Sent {
                apns_id: Some(format!("fake-{}", sent.len())),
            }
        })
    }
}

struct CachedJwt {
    token: String,
    created: Instant,
}

pub struct ApnsSender {
    http: reqwest::Client,
    key: EncodingKey,
    key_id: String,
    team_id: String,
    jwt: Mutex<Option<CachedJwt>>,
}

impl ApnsSender {
    pub fn new(cfg: &ApnsConfig, http: reqwest::Client) -> Result<ApnsSender, String> {
        if cfg.key_id.trim().is_empty() || cfg.team_id.trim().is_empty() {
            return Err(
                "APNs key_id and team_id are required (config [apns] or GATO_APNS_KEY_ID / GATO_APNS_TEAM_ID)".into(),
            );
        }
        let pem = std::fs::read(&cfg.key_path)
            .map_err(|e| format!("cannot read APNs key {}: {e}", cfg.key_path.display()))?;
        let key = EncodingKey::from_ec_pem(&pem).map_err(|e| format!("invalid APNs .p8 key: {e}"))?;
        let s = ApnsSender {
            http,
            key,
            key_id: cfg.key_id.clone(),
            team_id: cfg.team_id.clone(),
            jwt: Mutex::new(None),
        };
        s.bearer()?; // fail fast if the key cannot sign
        Ok(s)
    }

    /// Provider token, regenerated every ~50 min (Apple allows 20–60 min).
    fn bearer(&self) -> Result<String, String> {
        let mut guard = self.jwt.lock().unwrap();
        if let Some(c) = guard.as_ref()
            && c.created.elapsed() < JWT_MAX_AGE
        {
            return Ok(c.token.clone());
        }
        let mut header = Header::new(Algorithm::ES256);
        header.kid = Some(self.key_id.clone());
        let claims = json!({ "iss": self.team_id, "iat": chrono::Utc::now().timestamp() });
        let token =
            jsonwebtoken::encode(&header, &claims, &self.key).map_err(|e| format!("JWT signing failed: {e}"))?;
        *guard = Some(CachedJwt {
            token: token.clone(),
            created: Instant::now(),
        });
        Ok(token)
    }

    fn invalidate_bearer(&self) {
        *self.jwt.lock().unwrap() = None;
    }
}

impl PushSender for ApnsSender {
    fn send<'a>(&'a self, req: &'a PushRequest) -> BoxFuture<'a, PushOutcome> {
        Box::pin(async move {
            let bearer = match self.bearer() {
                Ok(b) => b,
                Err(e) => return PushOutcome::Failed { reason: e },
            };
            let host = if req.env == "production" {
                PRODUCTION_HOST
            } else {
                SANDBOX_HOST
            };
            let url = format!("https://{host}/3/device/{}", req.token);
            let resp = self
                .http
                .post(&url)
                .bearer_auth(bearer)
                .header("apns-push-type", "alert")
                .header("apns-priority", "10")
                .header("apns-topic", &req.topic)
                .json(&req.payload)
                .send()
                .await;
            let resp = match resp {
                Ok(r) => r,
                Err(e) => {
                    return PushOutcome::Failed {
                        reason: format!("network: {}", if e.is_timeout() { "timeout" } else { "connect/io" }),
                    };
                }
            };
            let status = resp.status().as_u16();
            let apns_id = resp
                .headers()
                .get("apns-id")
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            if status == 200 {
                return PushOutcome::Sent { apns_id };
            }
            let reason = resp
                .json::<Value>()
                .await
                .ok()
                .and_then(|v| v.get("reason").and_then(Value::as_str).map(str::to_string))
                .unwrap_or_default();
            if status == 410 || reason == "BadDeviceToken" || reason == "Unregistered" {
                return PushOutcome::DeviceGone {
                    reason: format!("{status} {reason}"),
                };
            }
            if reason == "ExpiredProviderToken" || reason == "InvalidProviderToken" {
                self.invalidate_bearer();
            }
            PushOutcome::Failed {
                reason: format!("{status} {reason}"),
            }
        })
    }
}

/// Fans an alert out to every registered device, records the outcome and
/// forgets devices APNs reports as gone. Never logs alert contents.
pub struct Notifier {
    pool: sqlx::PgPool,
    sender: Arc<dyn PushSender>,
}

impl Notifier {
    pub fn new(pool: sqlx::PgPool, sender: Arc<dyn PushSender>) -> Notifier {
        Notifier { pool, sender }
    }

    /// Returns how many devices accepted the push.
    pub async fn notify(&self, account: uuid::Uuid, ctx: &AlertContext<'_>, alert: &Alert) -> usize {
        let uid = match alert {
            Alert::Message { uid, .. } | Alert::Summary { uid, .. } => *uid,
        };
        self.fan_out(Some(account), Some(uid), |preview| build_payload(ctx, alert, preview))
            .await
    }

    pub async fn notify_test(&self) -> usize {
        self.fan_out(None, None, |_| test_payload()).await
    }

    async fn fan_out(
        &self,
        account: Option<uuid::Uuid>,
        uid: Option<u32>,
        payload: impl Fn(Preview) -> Value,
    ) -> usize {
        let devices = match crate::db::list_devices(&self.pool).await {
            Ok(d) => d,
            Err(e) => {
                tracing::error!(error = %e, "cannot load devices");
                return 0;
            }
        };
        let mut ok = 0;
        for d in devices {
            let preview = Preview::parse(&d.preview).unwrap_or(Preview::None);
            let req = PushRequest {
                token: d.token.clone(),
                env: d.env.clone(),
                topic: d.bundle_id.clone(),
                payload: payload(preview),
            };
            let outcome = self.sender.send(&req).await;
            let (apns_id, status) = match &outcome {
                PushOutcome::Sent { apns_id } => {
                    ok += 1;
                    (apns_id.clone(), "sent".to_string())
                }
                PushOutcome::DeviceGone { reason } => {
                    tracing::info!(reason = %reason, "APNs says device is gone; deleting it");
                    if let Err(e) = crate::db::delete_device(&self.pool, &d.token).await {
                        tracing::error!(error = %e, "cannot delete device");
                    }
                    (None, format!("device_gone: {reason}"))
                }
                PushOutcome::Failed { reason } => {
                    tracing::warn!(reason = %reason, "APNs push failed");
                    (None, format!("failed: {reason}"))
                }
            };
            if let Err(e) = crate::db::record_notification(&self.pool, account, uid, apns_id.as_deref(), &status).await
            {
                tracing::error!(error = %e, "cannot record notification");
            }
        }
        ok
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ctx() -> AlertContext<'static> {
        AlertContext {
            account_id: "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
            label: "Personal",
            mailbox: "INBOX",
            uidvalidity: 1,
        }
    }

    fn msg() -> Alert {
        Alert::Message {
            sender: "Ana Pérez".into(),
            subject: "Factura de noviembre".into(),
            uid: 48213,
        }
    }

    fn expected(title: &str, body: &str) -> Value {
        json!({
            "aps": {
                "alert": { "title": title, "subtitle": "Personal", "body": body },
                "thread-id": "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d:INBOX",
                "mutable-content": 1,
                "sound": "default"
            },
            "acct": "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
            "mbox": "INBOX",
            "uid": 48213,
            "uidv": 1
        })
    }

    #[test]
    fn payload_full() {
        assert_eq!(
            build_payload(&ctx(), &msg(), Preview::Full),
            expected("Ana Pérez", "Factura de noviembre")
        );
    }

    #[test]
    fn payload_sender() {
        assert_eq!(
            build_payload(&ctx(), &msg(), Preview::Sender),
            expected("Ana Pérez", "Correo nuevo")
        );
    }

    #[test]
    fn payload_none() {
        assert_eq!(
            build_payload(&ctx(), &msg(), Preview::None),
            expected("Correo nuevo", "Abre Gato para leerlo")
        );
    }

    #[test]
    fn payload_summary_hides_content_in_every_mode() {
        let a = Alert::Summary { count: 7, uid: 48213 };
        for p in [Preview::Full, Preview::Sender, Preview::None] {
            assert_eq!(
                build_payload(&ctx(), &a, p),
                expected("7 correos nuevos", "Abre Gato para leerlos")
            );
        }
    }

    #[test]
    fn payload_empty_subject_and_truncation() {
        let a = Alert::Message {
            sender: "x".repeat(500),
            subject: "  ".into(),
            uid: 1,
        };
        let v = build_payload(&ctx(), &a, Preview::Full);
        assert_eq!(v["aps"]["alert"]["body"], "(sin asunto)");
        assert_eq!(
            v["aps"]["alert"]["title"].as_str().unwrap().chars().count(),
            MAX_SENDER_CHARS
        );
    }

    #[test]
    fn jwt_from_p8() {
        // Throwaway P-256 key generated for this test only.
        let pem = "-----BEGIN PRIVATE KEY-----\n\
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg684XD7BaA1czOTPg\n\
Gv5SCZf7rnAQNFUY4Y4/rEFHnbyhRANCAASCXVCFjdVxUWV38qUGHNLXC0m0hBKT\n\
gfy+VzRAPpdIA0Ta7FJUqEMxeadmaWPF8QlkH/fzfvYV9Ix2wvtlOwuX\n\
-----END PRIVATE KEY-----\n";
        let dir = std::env::temp_dir().join(format!("gato-apns-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("AuthKey_TEST.p8");
        std::fs::write(&path, pem).unwrap();
        let cfg = ApnsConfig {
            key_path: path,
            key_id: "ABC123DEFG".into(),
            team_id: "TEAM123456".into(),
        };
        let s = ApnsSender::new(&cfg, reqwest::Client::new()).unwrap();
        let t1 = s.bearer().unwrap();
        assert_eq!(t1, s.bearer().unwrap(), "token is cached");
        let header = jsonwebtoken::decode_header(&t1).unwrap();
        assert_eq!(header.alg, Algorithm::ES256);
        assert_eq!(header.kid.as_deref(), Some("ABC123DEFG"));
        std::fs::remove_dir_all(&dir).ok();
    }
}
