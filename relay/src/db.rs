//! Postgres access. Runtime queries with binds only, so building never needs a
//! live database. Migrations are embedded from relay/migrations.

use chrono::{DateTime, Utc};
use sqlx::Row;
use sqlx::postgres::{PgConnectOptions, PgPool, PgPoolOptions};
use std::str::FromStr;
use std::time::Duration;
use uuid::Uuid;

pub static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("./migrations");

pub async fn connect(url: &str, max_connections: u32) -> Result<PgPool, sqlx::Error> {
    let opts = PgConnectOptions::from_str(url)?
        .application_name("gato-relay")
        .statement_cache_capacity(32);
    PgPoolOptions::new()
        .max_connections(max_connections.max(1))
        .min_connections(0)
        .idle_timeout(Some(Duration::from_secs(300)))
        .acquire_timeout(Duration::from_secs(10))
        .connect_with(opts)
        .await
}

pub async fn migrate(pool: &PgPool) -> Result<(), sqlx::migrate::MigrateError> {
    MIGRATOR.run(pool).await
}

#[derive(Debug, Clone)]
pub struct AccountRow {
    pub id: Uuid,
    pub kind: String,
    pub label: String,
    pub email: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth_kind: String,
    /// "microsoft" or "google" for XOAUTH2 accounts.
    pub oauth_provider: Option<String>,
    pub oauth_client_id: Option<String>,
    pub oauth_tenant: Option<String>,
    pub mailboxes: Vec<String>,
    pub secret_ct: Vec<u8>,
    pub nonce: Vec<u8>,
    pub enabled: bool,
}

const ACCOUNT_COLS: &str = "id, kind, label, email, host, port, username, auth_kind, \
     oauth_provider, oauth_client_id, oauth_tenant, mailboxes, secret_ct, nonce, enabled";

fn account_from_row(r: &sqlx::postgres::PgRow) -> Result<AccountRow, sqlx::Error> {
    let port: i32 = r.try_get("port")?;
    Ok(AccountRow {
        id: r.try_get("id")?,
        kind: r.try_get("kind")?,
        label: r.try_get("label")?,
        email: r.try_get("email")?,
        host: r.try_get("host")?,
        port: u16::try_from(port).unwrap_or(993),
        username: r.try_get("username")?,
        auth_kind: r.try_get("auth_kind")?,
        oauth_provider: r.try_get("oauth_provider")?,
        oauth_client_id: r.try_get("oauth_client_id")?,
        oauth_tenant: r.try_get("oauth_tenant")?,
        mailboxes: r.try_get("mailboxes")?,
        secret_ct: r.try_get("secret_ct")?,
        nonce: r.try_get("nonce")?,
        enabled: r.try_get("enabled")?,
    })
}

pub async fn get_account(pool: &PgPool, id: Uuid) -> Result<Option<AccountRow>, sqlx::Error> {
    let sql = format!("SELECT {ACCOUNT_COLS} FROM accounts WHERE id = $1");
    match sqlx::query(&sql).bind(id).fetch_optional(pool).await? {
        Some(r) => Ok(Some(account_from_row(&r)?)),
        None => Ok(None),
    }
}

pub async fn list_accounts(pool: &PgPool) -> Result<Vec<AccountRow>, sqlx::Error> {
    let sql = format!("SELECT {ACCOUNT_COLS} FROM accounts ORDER BY created_at");
    let rows = sqlx::query(&sql).fetch_all(pool).await?;
    rows.iter().map(account_from_row).collect()
}

/// Inserts or replaces an account. If the server identity (host, port or
/// username) changed, the stored mailbox state is dropped so the watcher
/// starts fresh instead of trusting UIDs from another server.
pub async fn upsert_account(pool: &PgPool, a: &AccountRow) -> Result<(), sqlx::Error> {
    let mut tx = pool.begin().await?;
    sqlx::query(
        "DELETE FROM mailbox_state WHERE account_id = $1 AND EXISTS (
            SELECT 1 FROM accounts WHERE id = $1
              AND (host, port, username) IS DISTINCT FROM ($2, $3, $4))",
    )
    .bind(a.id)
    .bind(&a.host)
    .bind(i32::from(a.port))
    .bind(&a.username)
    .execute(&mut *tx)
    .await?;
    sqlx::query(
        "INSERT INTO accounts (id, kind, label, email, host, port, username, auth_kind,
            oauth_provider, oauth_client_id, oauth_tenant, mailboxes, secret_ct, nonce, enabled)
         VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
         ON CONFLICT (id) DO UPDATE SET
            kind = EXCLUDED.kind, label = EXCLUDED.label, email = EXCLUDED.email,
            host = EXCLUDED.host, port = EXCLUDED.port, username = EXCLUDED.username,
            auth_kind = EXCLUDED.auth_kind, oauth_provider = EXCLUDED.oauth_provider,
            oauth_client_id = EXCLUDED.oauth_client_id,
            oauth_tenant = EXCLUDED.oauth_tenant, mailboxes = EXCLUDED.mailboxes,
            secret_ct = EXCLUDED.secret_ct, nonce = EXCLUDED.nonce,
            enabled = EXCLUDED.enabled, updated_at = now()",
    )
    .bind(a.id)
    .bind(&a.kind)
    .bind(&a.label)
    .bind(&a.email)
    .bind(&a.host)
    .bind(i32::from(a.port))
    .bind(&a.username)
    .bind(&a.auth_kind)
    .bind(&a.oauth_provider)
    .bind(&a.oauth_client_id)
    .bind(&a.oauth_tenant)
    .bind(&a.mailboxes)
    .bind(&a.secret_ct)
    .bind(&a.nonce)
    .bind(a.enabled)
    .execute(&mut *tx)
    .await?;
    tx.commit().await
}

pub async fn delete_account(pool: &PgPool, id: Uuid) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM accounts WHERE id = $1")
        .bind(id)
        .execute(pool)
        .await?;
    Ok(())
}

/// Replaces the stored secret (rotated Outlook refresh token).
pub async fn update_secret(pool: &PgPool, id: Uuid, ct: &[u8], nonce: &[u8]) -> Result<(), sqlx::Error> {
    sqlx::query("UPDATE accounts SET secret_ct = $2, nonce = $3, updated_at = now() WHERE id = $1")
        .bind(id)
        .bind(ct)
        .bind(nonce)
        .execute(pool)
        .await?;
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MailboxState {
    pub uidvalidity: u32,
    pub last_uid: u32,
}

pub async fn get_mailbox_state(
    pool: &PgPool,
    account: Uuid,
    mailbox: &str,
) -> Result<Option<MailboxState>, sqlx::Error> {
    let row = sqlx::query("SELECT uidvalidity, last_uid FROM mailbox_state WHERE account_id = $1 AND mailbox = $2")
        .bind(account)
        .bind(mailbox)
        .fetch_optional(pool)
        .await?;
    Ok(match row {
        Some(r) => {
            let v: i64 = r.try_get("uidvalidity")?;
            let u: i64 = r.try_get("last_uid")?;
            Some(MailboxState {
                uidvalidity: v as u32,
                last_uid: u as u32,
            })
        }
        None => None,
    })
}

pub async fn set_mailbox_state(
    pool: &PgPool,
    account: Uuid,
    mailbox: &str,
    st: MailboxState,
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO mailbox_state (account_id, mailbox, uidvalidity, last_uid)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (account_id, mailbox) DO UPDATE SET
            uidvalidity = EXCLUDED.uidvalidity, last_uid = EXCLUDED.last_uid, updated_at = now()",
    )
    .bind(account)
    .bind(mailbox)
    .bind(i64::from(st.uidvalidity))
    .bind(i64::from(st.last_uid))
    .execute(pool)
    .await?;
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Device {
    pub token: String,
    pub env: String,
    pub bundle_id: String,
    pub preview: String,
}

pub async fn upsert_device(pool: &PgPool, d: &Device) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO devices (apns_token, env, bundle_id, preview) VALUES ($1, $2, $3, $4)
         ON CONFLICT (apns_token) DO UPDATE SET
            env = EXCLUDED.env, bundle_id = EXCLUDED.bundle_id,
            preview = EXCLUDED.preview, last_seen = now()",
    )
    .bind(&d.token)
    .bind(&d.env)
    .bind(&d.bundle_id)
    .bind(&d.preview)
    .execute(pool)
    .await?;
    Ok(())
}

pub async fn delete_device(pool: &PgPool, token: &str) -> Result<(), sqlx::Error> {
    sqlx::query("DELETE FROM devices WHERE apns_token = $1")
        .bind(token)
        .execute(pool)
        .await?;
    Ok(())
}

pub async fn list_devices(pool: &PgPool) -> Result<Vec<Device>, sqlx::Error> {
    let rows = sqlx::query("SELECT apns_token, env, bundle_id, preview FROM devices ORDER BY created_at")
        .fetch_all(pool)
        .await?;
    rows.iter()
        .map(|r| {
            Ok(Device {
                token: r.try_get("apns_token")?,
                env: r.try_get("env")?,
                bundle_id: r.try_get("bundle_id")?,
                preview: r.try_get("preview")?,
            })
        })
        .collect()
}

pub async fn count_devices(pool: &PgPool) -> Result<i64, sqlx::Error> {
    sqlx::query("SELECT count(*) AS n FROM devices")
        .fetch_one(pool)
        .await?
        .try_get("n")
}

pub async fn record_notification(
    pool: &PgPool,
    account: Option<Uuid>,
    uid: Option<u32>,
    apns_id: Option<&str>,
    status: &str,
) -> Result<(), sqlx::Error> {
    sqlx::query("INSERT INTO notifications (account_id, uid, apns_id, status) VALUES ($1, $2, $3, $4)")
        .bind(account)
        .bind(uid.map(i64::from))
        .bind(apns_id)
        .bind(status)
        .execute(pool)
        .await?;
    Ok(())
}

/// Latest successful push per account.
pub async fn last_notifications(pool: &PgPool) -> Result<Vec<(Uuid, DateTime<Utc>)>, sqlx::Error> {
    let rows = sqlx::query(
        "SELECT account_id, max(sent_at) AS at FROM notifications
         WHERE status = 'sent' AND account_id IS NOT NULL GROUP BY account_id",
    )
    .fetch_all(pool)
    .await?;
    rows.iter()
        .map(|r| Ok((r.try_get("account_id")?, r.try_get("at")?)))
        .collect()
}

pub async fn prune_notifications(pool: &PgPool) -> Result<u64, sqlx::Error> {
    let r = sqlx::query("DELETE FROM notifications WHERE sent_at < now() - interval '30 days'")
        .execute(pool)
        .await?;
    Ok(r.rows_affected())
}
