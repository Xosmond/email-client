//! One IMAP connection per account: TLS 993 → LOGIN / AUTHENTICATE XOAUTH2 →
//! EXAMINE INBOX → IDLE (or NOOP polling) → UID FETCH new mail → APNs.
//!
//! Logs carry account ids and counts only: never senders, subjects or secrets.

use crate::apns::{Alert, AlertContext};
use crate::db::{self, AccountRow, MailboxState};
use crate::oauth::{self, AccessToken, OAuthError, XOAuth2};
use crate::supervisor::WatchState;
use crate::{App, crypto};
use async_imap::extensions::idle::IdleResponse;
use async_imap::imap_proto::{MailboxDatum, Response};
use async_imap::types::{Fetch, Flag, UnsolicitedResponse};
use async_imap::{Client, Session};
use futures_util::StreamExt;
use mail_parser::parsers::MessageStream;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio_rustls::client::TlsStream;
use uuid::Uuid;

pub const MAILBOX: &str = "INBOX";
/// More than this many new messages at once → one summary alert.
pub const SUMMARY_THRESHOLD: usize = 5;

type Imap = Session<TlsStream<TcpStream>>;

#[derive(Debug)]
pub enum WatchError {
    /// Credentials rejected: needs the user (state `auth_error`).
    Auth(String),
    /// Anything else: retry with backoff.
    Other(String),
}

impl From<async_imap::error::Error> for WatchError {
    fn from(e: async_imap::error::Error) -> Self {
        WatchError::Other(imap_err_detail(&e))
    }
}

impl From<sqlx::Error> for WatchError {
    fn from(_: sqlx::Error) -> Self {
        WatchError::Other("database error".into())
    }
}

impl From<tokio::time::error::Elapsed> for WatchError {
    fn from(_: tokio::time::error::Elapsed) -> Self {
        WatchError::Other("timeout".into())
    }
}

/// Short, log-safe description. Parse errors can embed raw server bytes
/// (envelopes!), so they are reduced to a fixed string.
fn imap_err_detail(e: &async_imap::error::Error) -> String {
    use async_imap::error::Error as E;
    match e {
        E::Io(io) => format!("io: {}", short(&io.to_string(), 80)),
        E::Bad(s) => format!("server BAD: {}", short(s, 80)),
        E::No(s) => format!("server NO: {}", short(s, 80)),
        E::ConnectionLost => "connection lost".into(),
        E::Parse(_) => "unparseable server response".into(),
        E::Validate(_) => "credentials contain invalid characters".into(),
        E::Append => "append failed".into(),
        _ => "imap error".into(),
    }
}

fn short(s: &str, max: usize) -> String {
    let s = s.trim();
    if s.chars().count() <= max {
        s.to_string()
    } else {
        s.chars().take(max).collect::<String>() + "…"
    }
}

/// Exponential backoff with jitter: attempt 1 → 1–2 s … capped at `cap`.
pub fn backoff_delay(attempt: u32, cap: Duration) -> Duration {
    let exp = Duration::from_secs(1u64 << attempt.min(16)).min(cap);
    let mut r = [0u8; 4];
    getrandom::getrandom(&mut r).ok();
    let frac = f64::from(u32::from_le_bytes(r)) / f64::from(u32::MAX); // 0..1
    exp.mul_f64(0.5 + 0.5 * frac)
}

enum Exit {
    /// Account deleted or disabled: the task ends.
    Gone,
}

struct Ctx {
    app: Arc<App>,
    id: Uuid,
    id_str: String,
    token: Option<AccessToken>,
    /// Set once the session reached IDLE/polling; resets the backoff.
    healthy: bool,
}

pub async fn run(app: Arc<App>, id: Uuid) {
    let mut ctx = Ctx {
        app,
        id,
        id_str: id.to_string(),
        token: None,
        healthy: false,
    };
    let mut attempt: u32 = 0;
    loop {
        ctx.app.supervisor.set_status(id, WatchState::Connecting, None);
        ctx.healthy = false;
        let res = session(&mut ctx).await;
        if ctx.healthy {
            attempt = 0;
        }
        match res {
            Ok(Exit::Gone) => {
                tracing::info!(account = %id, "watcher stopped");
                return;
            }
            Err(WatchError::Auth(detail)) => {
                tracing::warn!(account = %id, detail = %detail, "authentication failed");
                ctx.app.supervisor.set_status(id, WatchState::AuthError, Some(detail));
                ctx.token = None;
                tokio::time::sleep(ctx.app.timing.auth_retry).await;
            }
            Err(WatchError::Other(detail)) => {
                attempt = attempt.saturating_add(1);
                let delay = backoff_delay(attempt, ctx.app.timing.backoff_cap);
                tracing::warn!(account = %id, detail = %detail, attempt, delay_s = delay.as_secs(), "watcher error; backing off");
                ctx.app.supervisor.set_status(id, WatchState::Backoff, Some(detail));
                tokio::time::sleep(delay).await;
            }
        }
    }
}

async fn session(ctx: &mut Ctx) -> Result<Exit, WatchError> {
    let app = ctx.app.clone();
    let t = &app.timing;
    let Some(acct) = db::get_account(&app.pool, ctx.id).await? else {
        return Ok(Exit::Gone);
    };
    if !acct.enabled {
        app.supervisor.set_status(ctx.id, WatchState::Disabled, None);
        return Ok(Exit::Gone);
    }
    let secret = crypto::master_decrypt(&app.master_key, &ctx.id_str, &acct.secret_ct, &acct.nonce)
        .map_err(|_| WatchError::Auth("stored secret unreadable (master key changed?)".into()))?;
    let secret = String::from_utf8(secret).map_err(|_| WatchError::Auth("stored secret is not UTF-8".into()))?;

    // XOAUTH2: obtain the access token before opening the socket.
    let access_token = if acct.auth_kind == "xoauth2" {
        Some(oauth_access_token(ctx, &acct, &secret).await?)
    } else {
        None
    };

    let tcp = tokio::time::timeout(t.io_timeout, TcpStream::connect((acct.host.as_str(), acct.port)))
        .await?
        .map_err(|e| WatchError::Other(format!("connect: {}", short(&e.to_string(), 60))))?;
    tcp.set_nodelay(true).ok();
    let server_name = rustls::pki_types::ServerName::try_from(acct.host.clone())
        .map_err(|_| WatchError::Other("invalid host name".into()))?;
    let tls = tokio::time::timeout(t.io_timeout, app.tls.connect(server_name, tcp))
        .await?
        .map_err(|e| WatchError::Other(format!("tls: {}", short(&e.to_string(), 80))))?;

    let mut client = Client::new(tls);
    match tokio::time::timeout(t.io_timeout, client.read_response()).await? {
        Ok(Some(_greeting)) => {}
        Ok(None) => return Err(WatchError::Other("no IMAP greeting".into())),
        Err(e) => return Err(WatchError::Other(format!("greeting: {}", e.kind()))),
    }

    let login = match access_token {
        Some(tok) => {
            let auth = XOAuth2 {
                user: acct.username.clone(),
                access_token: tok,
                sent: false,
            };
            tokio::time::timeout(t.io_timeout, client.authenticate("XOAUTH2", auth)).await?
        }
        None => tokio::time::timeout(t.io_timeout, client.login(&acct.username, &secret)).await?,
    };
    drop(secret);
    let mut imap = match login {
        Ok(s) => s,
        Err((e, _)) => {
            use async_imap::error::Error as E;
            return Err(match e {
                E::No(_) | E::Bad(_) | E::Validate(_) => {
                    ctx.token = None;
                    WatchError::Auth(imap_err_detail(&e))
                }
                other => WatchError::from(other),
            });
        }
    };

    let caps = tokio::time::timeout(t.io_timeout, imap.capabilities()).await??;
    let has_idle = caps.has_str("IDLE");
    drop(caps);

    // EXAMINE, never SELECT: read-only, we never change flags.
    let mbox = tokio::time::timeout(t.io_timeout, imap.examine(MAILBOX)).await??;
    let uidvalidity = mbox.uid_validity.unwrap_or(0);
    let uid_next = mbox.uid_next;
    drop(mbox);

    let mut last_uid = match db::get_mailbox_state(&app.pool, ctx.id, MAILBOX).await? {
        Some(s) if s.uidvalidity == uidvalidity => s.last_uid,
        _ => {
            // First run or UIDVALIDITY changed: start from "now", don't notify old mail.
            let start = match uid_next {
                Some(n) => n.saturating_sub(1),
                None => highest_uid(&mut imap, t.io_timeout).await,
            };
            db::set_mailbox_state(
                &app.pool,
                ctx.id,
                MAILBOX,
                MailboxState {
                    uidvalidity,
                    last_uid: start,
                },
            )
            .await?;
            tracing::info!(account = %ctx.id, "mailbox state initialised");
            start
        }
    };
    ctx.healthy = true;
    tracing::info!(account = %ctx.id, idle = has_idle, "connected");

    // Catch up on mail that arrived while we were disconnected.
    last_uid = check_new_until_quiet(ctx, &acct, &mut imap, uidvalidity, last_uid).await?;

    loop {
        if has_idle {
            app.supervisor.set_status(ctx.id, WatchState::Idle, None);
            let mut idle = imap.idle();
            tokio::time::timeout(t.io_timeout, idle.init()).await??;
            let deadline = Instant::now() + t.idle_renew;
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    break;
                }
                let (fut, stop) = idle.wait_with_timeout(remaining);
                let r = fut.await?;
                drop(stop);
                match r {
                    IdleResponse::NewData(d) => {
                        if matches!(d.parsed(), Response::MailboxData(MailboxDatum::Exists(_))) {
                            break;
                        }
                        // flag changes, expunges, RECENT...: keep idling
                    }
                    IdleResponse::Timeout => break,
                    IdleResponse::ManualInterrupt => {
                        return Err(WatchError::Other("connection closed during IDLE".into()));
                    }
                }
            }
            imap = tokio::time::timeout(t.io_timeout, idle.done()).await??;
        } else {
            app.supervisor.set_status(ctx.id, WatchState::Polling, None);
            tokio::time::sleep(t.poll_interval).await;
            tokio::time::timeout(t.io_timeout, imap.noop()).await??;
        }
        last_uid = check_new_until_quiet(ctx, &acct, &mut imap, uidvalidity, last_uid).await?;
    }
}

async fn oauth_access_token(ctx: &mut Ctx, acct: &AccountRow, refresh_token: &str) -> Result<String, WatchError> {
    if let Some(t) = &ctx.token
        && t.expires_at > Instant::now() + Duration::from_secs(300)
    {
        return Ok(t.token.clone());
    }
    let Some(client_id) = &acct.oauth_client_id else {
        return Err(WatchError::Auth("oauth settings missing".into()));
    };
    let provider = match (acct.oauth_provider.as_deref(), &acct.oauth_tenant) {
        (Some("google"), _) => oauth::Provider::Google,
        (_, Some(tenant)) => oauth::Provider::Microsoft { tenant },
        _ => return Err(WatchError::Auth("oauth settings missing".into())),
    };
    let tok = oauth::refresh(&ctx.app.http, provider, client_id, refresh_token)
        .await
        .map_err(|e| match e {
            OAuthError::Rejected(d) => WatchError::Auth(d),
            OAuthError::Transient(d) => WatchError::Other(d),
        })?;
    if let Some(new_rt) = &tok.new_refresh_token {
        let (ct, nonce) = crypto::master_encrypt(&ctx.app.master_key, &ctx.id_str, new_rt.as_bytes());
        db::update_secret(&ctx.app.pool, ctx.id, &ct, &nonce).await?;
        tracing::info!(account = %ctx.id, "stored rotated refresh token");
    }
    let access = tok.token.clone();
    ctx.token = Some(AccessToken {
        new_refresh_token: None,
        ..tok
    });
    Ok(access)
}

/// Fallback when the server gives no UIDNEXT.
async fn highest_uid(imap: &mut Imap, io: Duration) -> u32 {
    let fut = async {
        let mut max = 0;
        if let Ok(mut s) = imap.uid_fetch("*", "(UID)").await {
            while let Some(Ok(f)) = s.next().await {
                max = max.max(f.uid.unwrap_or(0));
            }
        }
        max
    };
    tokio::time::timeout(io, fut).await.unwrap_or(0)
}

/// Runs `check_new` until no EXISTS arrived meanwhile (an EXISTS sent while we
/// were not in IDLE lands in the unsolicited channel, not in IDLE).
async fn check_new_until_quiet(
    ctx: &Ctx,
    acct: &AccountRow,
    imap: &mut Imap,
    uidvalidity: u32,
    mut last_uid: u32,
) -> Result<u32, WatchError> {
    for _ in 0..10 {
        last_uid = check_new(ctx, acct, imap, uidvalidity, last_uid).await?;
        let mut more = false;
        while let Ok(u) = imap.unsolicited_responses.try_recv() {
            if matches!(u, UnsolicitedResponse::Exists(_)) {
                more = true;
            }
        }
        if !more {
            break;
        }
    }
    Ok(last_uid)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewMessage {
    pub uid: u32,
    pub seen: bool,
    pub from_addr: String,
    pub sender: String,
    pub subject: String,
}

async fn check_new(
    ctx: &Ctx,
    acct: &AccountRow,
    imap: &mut Imap,
    uidvalidity: u32,
    last_uid: u32,
) -> Result<u32, WatchError> {
    let app = &ctx.app;
    let range = format!("{}:*", last_uid.saturating_add(1));
    let fetched = tokio::time::timeout(app.timing.io_timeout, async {
        let mut out = Vec::new();
        let mut stream = imap.uid_fetch(&range, "(UID FLAGS ENVELOPE)").await?;
        while let Some(f) = stream.next().await {
            let f = f?;
            if let Some(m) = extract(&f)
                && m.uid > last_uid
            {
                out.push(m);
            }
        }
        Ok::<_, async_imap::error::Error>(out)
    })
    .await?;
    let msgs = match fetched {
        Ok(m) => m,
        // Some servers answer NO/BAD to "N:*" on an empty mailbox.
        Err(async_imap::error::Error::No(_) | async_imap::error::Error::Bad(_)) => Vec::new(),
        Err(e) => return Err(e.into()),
    };
    if msgs.is_empty() {
        return Ok(last_uid);
    }
    let new_last = msgs.iter().map(|m| m.uid).max().unwrap_or(last_uid).max(last_uid);
    let to_notify = select_for_notification(msgs.clone(), &acct.email, &acct.username);

    let actx = AlertContext {
        account_id: &ctx.id_str,
        label: &acct.label,
        mailbox: MAILBOX,
        uidvalidity,
    };
    let mut delivered = 0;
    if to_notify.len() > SUMMARY_THRESHOLD {
        let uid = to_notify.iter().map(|m| m.uid).max().unwrap_or(new_last);
        delivered += app
            .notifier
            .notify(
                ctx.id,
                &actx,
                &Alert::Summary {
                    count: to_notify.len(),
                    uid,
                },
            )
            .await;
    } else {
        for m in &to_notify {
            let alert = Alert::Message {
                sender: m.sender.clone(),
                subject: m.subject.clone(),
                uid: m.uid,
            };
            delivered += app.notifier.notify(ctx.id, &actx, &alert).await;
        }
    }
    db::set_mailbox_state(
        &app.pool,
        ctx.id,
        MAILBOX,
        MailboxState {
            uidvalidity,
            last_uid: new_last,
        },
    )
    .await?;
    tracing::info!(
        account = %ctx.id,
        new = msgs.len(),
        notified = to_notify.len(),
        pushes = delivered,
        "new mail processed"
    );
    Ok(new_last)
}

/// Drops \Seen messages and mail sent by the account itself.
pub fn select_for_notification(msgs: Vec<NewMessage>, own_email: &str, username: &str) -> Vec<NewMessage> {
    msgs.into_iter()
        .filter(|m| !m.seen)
        .filter(|m| !(m.from_addr.eq_ignore_ascii_case(own_email) || m.from_addr.eq_ignore_ascii_case(username)))
        .collect()
}

fn extract(f: &Fetch) -> Option<NewMessage> {
    let uid = f.uid?;
    let seen = f.flags().any(|fl| fl == Flag::Seen);
    let env = f.envelope();
    let from = env.and_then(|e| e.from.as_ref()).and_then(|v| v.first());
    let mailbox = from.and_then(|a| a.mailbox.as_deref()).map(lossy).unwrap_or_default();
    let host = from.and_then(|a| a.host.as_deref()).map(lossy).unwrap_or_default();
    let from_addr = if host.is_empty() {
        mailbox
    } else {
        format!("{mailbox}@{host}")
    };
    let name = from
        .and_then(|a| a.name.as_deref())
        .map(decode_header)
        .unwrap_or_default();
    let sender = if name.trim().is_empty() {
        from_addr.clone()
    } else {
        name
    };
    let subject = env
        .and_then(|e| e.subject.as_deref())
        .map(decode_header)
        .unwrap_or_default();
    Some(NewMessage {
        uid,
        seen,
        from_addr,
        sender,
        subject,
    })
}

fn lossy(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// Decodes RFC 2047 encoded-words (=?utf-8?Q?...?=) mixed with plain text.
pub fn decode_header(raw: &[u8]) -> String {
    let mut buf = Vec::with_capacity(raw.len() + 2);
    buf.extend(raw.iter().map(|&b| if b == b'\r' || b == b'\n' { b' ' } else { b }));
    buf.extend_from_slice(b"\r\n");
    match MessageStream::new(&buf).parse_unstructured().as_text() {
        Some(t) => t.trim().to_string(),
        None => String::from_utf8_lossy(raw).trim().to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc2047() {
        assert_eq!(decode_header(b"=?utf-8?Q?Ana_P=C3=A9rez?="), "Ana Pérez");
        assert_eq!(
            decode_header(b"=?UTF-8?B?RmFjdHVyYSBkZSBub3ZpZW1icmU=?="),
            "Factura de noviembre"
        );
        assert_eq!(
            decode_header(b"Re: =?iso-8859-1?q?caf=E9?= ma\xc3\xb1ana"),
            "Re: café mañana"
        );
        assert_eq!(decode_header(b"plain subject"), "plain subject");
        assert_eq!(decode_header(b""), "");
    }

    fn m(uid: u32, seen: bool, from: &str) -> NewMessage {
        NewMessage {
            uid,
            seen,
            from_addr: from.into(),
            sender: "x".into(),
            subject: "y".into(),
        }
    }

    #[test]
    fn skips_seen_and_own() {
        let v = vec![
            m(1, true, "a@b.c"),
            m(2, false, "Yo@Gmail.com"),
            m(3, false, "ana@x.es"),
        ];
        let out = select_for_notification(v, "yo@gmail.com", "yo@gmail.com");
        assert_eq!(out.iter().map(|m| m.uid).collect::<Vec<_>>(), vec![3]);
    }

    #[test]
    fn backoff_is_capped_with_jitter() {
        let cap = Duration::from_secs(300);
        for a in 1..40 {
            let d = backoff_delay(a, cap);
            assert!(d <= cap);
            assert!(d >= Duration::from_millis(500));
        }
        assert!(backoff_delay(30, cap) >= Duration::from_secs(150));
    }
}
