// D1 access. Ciphertexts are stored as base64 text; times as RFC 3339 text or Unix ms.
export interface AccountRow {
  id: string;
  kind: string;
  label: string;
  email: string;
  host: string;
  port: number;
  username: string;
  auth_kind: "password" | "xoauth2";
  oauth_provider: "microsoft" | "google" | null;
  oauth_client_id: string | null;
  oauth_tenant: string | null;
  mailboxes: string;
  secret_ct: string;
  nonce: string;
  token_ct: string | null;
  token_nonce: string | null;
  token_expires_at: number | null;
  enabled: number;
  state: string;
  state_since: string;
  state_detail: string | null;
  failures: number;
  next_check_at: number;
  lease_until: number;
  unseen: number | null;
}

export interface NewAccount {
  id: string;
  kind: string;
  label: string;
  email: string;
  host: string;
  port: number;
  username: string;
  auth_kind: "password" | "xoauth2";
  oauth_provider: string | null;
  oauth_client_id: string | null;
  oauth_tenant: string | null;
  mailboxes: string[];
  secret_ct: string;
  nonce: string;
  enabled: boolean;
}

export interface Device {
  apns_token: string;
  env: "sandbox" | "production";
  bundle_id: string;
  preview: "full" | "sender" | "none";
}

/**
 * Inserts or replaces an account and schedules an immediate check. If the server identity
 * (host, port or username) changed, the stored UID state is dropped so the next check starts
 * fresh instead of trusting UIDs from another server.
 */
export async function upsertAccount(db: D1Database, a: NewAccount, nowIso: string): Promise<void> {
  const state = a.enabled ? "connecting" : "disabled";
  await db.batch([
    db.prepare(
      `DELETE FROM mailbox_state WHERE account_id = ?1 AND EXISTS (
         SELECT 1 FROM accounts WHERE id = ?1 AND (host <> ?2 OR port <> ?3 OR username <> ?4))`,
    ).bind(a.id, a.host, a.port, a.username),
    db.prepare(
      `INSERT INTO accounts (id, kind, label, email, host, port, username, auth_kind, oauth_provider,
         oauth_client_id, oauth_tenant, mailboxes, secret_ct, nonce, enabled, state, state_since,
         created_at, updated_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?17, ?17)
       ON CONFLICT (id) DO UPDATE SET
         kind = excluded.kind, label = excluded.label, email = excluded.email, host = excluded.host,
         port = excluded.port, username = excluded.username, auth_kind = excluded.auth_kind,
         oauth_provider = excluded.oauth_provider, oauth_client_id = excluded.oauth_client_id,
         oauth_tenant = excluded.oauth_tenant, mailboxes = excluded.mailboxes,
         secret_ct = excluded.secret_ct, nonce = excluded.nonce, enabled = excluded.enabled,
         token_ct = NULL, token_nonce = NULL, token_expires_at = NULL,
         state = excluded.state,
         state_since = CASE WHEN accounts.state = excluded.state THEN accounts.state_since ELSE excluded.state_since END,
         state_detail = NULL, failures = 0, next_check_at = 0, lease_until = 0,
         updated_at = excluded.updated_at`,
    ).bind(a.id, a.kind, a.label, a.email, a.host, a.port, a.username, a.auth_kind, a.oauth_provider,
      a.oauth_client_id, a.oauth_tenant, JSON.stringify(a.mailboxes), a.secret_ct, a.nonce,
      a.enabled ? 1 : 0, state, nowIso),
  ]);
}

export async function deleteAccount(db: D1Database, id: string): Promise<void> {
  await db.batch([
    db.prepare("DELETE FROM notifications WHERE account_id = ?").bind(id),
    db.prepare("DELETE FROM mailbox_state WHERE account_id = ?").bind(id),
    db.prepare("DELETE FROM accounts WHERE id = ?").bind(id),
  ]);
}

export async function getAccount(db: D1Database, id: string): Promise<AccountRow | null> {
  return db.prepare("SELECT * FROM accounts WHERE id = ?").bind(id).first<AccountRow>();
}

export async function listAccounts(db: D1Database): Promise<AccountRow[]> {
  return (await db.prepare("SELECT * FROM accounts ORDER BY created_at").all<AccountRow>()).results;
}

export async function dueAccounts(db: D1Database, nowMs: number): Promise<AccountRow[]> {
  return (await db.prepare(
    "SELECT * FROM accounts WHERE enabled = 1 AND next_check_at <= ?1 AND lease_until < ?1 ORDER BY next_check_at",
  ).bind(nowMs).all<AccountRow>()).results;
}

/** Takes the account for one run; false if another run holds it. */
export async function acquireLease(db: D1Database, id: string, nowMs: number, untilMs: number): Promise<boolean> {
  const r = await db.prepare("UPDATE accounts SET lease_until = ?1 WHERE id = ?2 AND lease_until < ?3")
    .bind(untilMs, id, nowMs).run();
  return (r.meta.changes ?? 0) === 1;
}

/** Ends a run: new status (since changes only when the state does), next check, lease released. */
export async function finishCheck(
  db: D1Database, id: string, s: { state: string; detail: string | null; failures: number; nextCheckAt: number }, nowIso: string,
): Promise<void> {
  await db.prepare(
    `UPDATE accounts SET
       state_since = CASE WHEN state = ?2 THEN state_since ELSE ?6 END,
       state = ?2, state_detail = ?3, failures = ?4, next_check_at = ?5, lease_until = 0
     WHERE id = ?1`,
  ).bind(id, s.state, s.detail, s.failures, s.nextCheckAt, nowIso).run();
}

export async function updateSecret(db: D1Database, id: string, ct: string, nonce: string): Promise<void> {
  await db.prepare("UPDATE accounts SET secret_ct = ?2, nonce = ?3 WHERE id = ?1").bind(id, ct, nonce).run();
}

export async function setTokenCache(db: D1Database, id: string, ct: string | null, nonce: string | null, expiresAt: number | null): Promise<void> {
  await db.prepare("UPDATE accounts SET token_ct = ?2, token_nonce = ?3, token_expires_at = ?4 WHERE id = ?1")
    .bind(id, ct, nonce, expiresAt).run();
}

/** Stores the INBOX unread count a check just read. */
export async function setUnseen(db: D1Database, id: string, unseen: number): Promise<void> {
  await db.prepare("UPDATE accounts SET unseen = ?2 WHERE id = ?1").bind(id, unseen).run();
}

/** The app icon's badge: unread INBOX messages across enabled accounts (last known counts). */
export async function badgeTotal(db: D1Database): Promise<number> {
  const r = await db.prepare("SELECT COALESCE(SUM(unseen), 0) AS n FROM accounts WHERE enabled = 1").first<{ n: number }>();
  return Number(r?.n ?? 0);
}

export async function getMailboxState(db: D1Database, id: string, mailbox: string): Promise<{ uidvalidity: number; last_uid: number } | null> {
  return db.prepare("SELECT uidvalidity, last_uid FROM mailbox_state WHERE account_id = ? AND mailbox = ?")
    .bind(id, mailbox).first();
}

export async function setMailboxState(db: D1Database, id: string, mailbox: string, uidvalidity: number, lastUid: number, nowIso: string): Promise<void> {
  await db.prepare(
    `INSERT INTO mailbox_state (account_id, mailbox, uidvalidity, last_uid, updated_at) VALUES (?1, ?2, ?3, ?4, ?5)
     ON CONFLICT (account_id, mailbox) DO UPDATE SET uidvalidity = excluded.uidvalidity,
       last_uid = excluded.last_uid, updated_at = excluded.updated_at`,
  ).bind(id, mailbox, uidvalidity, lastUid, nowIso).run();
}

export async function upsertDevice(db: D1Database, d: Device, nowIso: string): Promise<void> {
  await db.prepare(
    `INSERT INTO devices (apns_token, env, bundle_id, preview, created_at, last_seen) VALUES (?1, ?2, ?3, ?4, ?5, ?5)
     ON CONFLICT (apns_token) DO UPDATE SET env = excluded.env, bundle_id = excluded.bundle_id,
       preview = excluded.preview, last_seen = excluded.last_seen`,
  ).bind(d.apns_token, d.env, d.bundle_id, d.preview, nowIso).run();
}

export async function deleteDevice(db: D1Database, token: string): Promise<void> {
  await db.prepare("DELETE FROM devices WHERE apns_token = ?").bind(token).run();
}

export async function listDevices(db: D1Database): Promise<Device[]> {
  return (await db.prepare("SELECT apns_token, env, bundle_id, preview FROM devices").all<Device>()).results;
}

export async function insertNotification(
  db: D1Database, accountId: string | null, uid: number | null, apnsId: string | null, status: string, nowIso: string,
): Promise<void> {
  await db.prepare("INSERT INTO notifications (account_id, uid, apns_id, status, sent_at) VALUES (?, ?, ?, ?, ?)")
    .bind(accountId, uid, apnsId, status, nowIso).run();
}

export async function lastNotifications(db: D1Database): Promise<Map<string, string>> {
  const r = await db.prepare(
    "SELECT account_id, MAX(sent_at) AS last FROM notifications WHERE status = 'sent' AND account_id IS NOT NULL GROUP BY account_id",
  ).all<{ account_id: string; last: string }>();
  return new Map(r.results.map((x) => [x.account_id, x.last]));
}

export async function pruneNotifications(db: D1Database, olderThanIso: string): Promise<void> {
  await db.prepare("DELETE FROM notifications WHERE sent_at < ?").bind(olderThanIso).run();
}

export async function getMeta(db: D1Database, key: string): Promise<{ value: string; updated_at: number } | null> {
  return db.prepare("SELECT value, updated_at FROM meta WHERE key = ?").bind(key).first();
}

export async function setMeta(db: D1Database, key: string, value: string, nowMs: number): Promise<void> {
  await db.prepare(
    "INSERT INTO meta (key, value, updated_at) VALUES (?1, ?2, ?3) ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
  ).bind(key, value, nowMs).run();
}

export async function deleteMeta(db: D1Database, key: string): Promise<void> {
  await db.prepare("DELETE FROM meta WHERE key = ?").bind(key).run();
}
