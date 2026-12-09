// The minute-by-minute check that replaces IMAP IDLE: for each due account, log in, compare
// INBOX's next UID with what was seen last time, and announce what is new. Each check also
// reads INBOX's unread count, which the relay sums into the app icon's badge.
import { SUMMARY_THRESHOLD } from "./apns";
import { decodeKey, masterDecrypt, masterEncrypt } from "./crypto";
import * as db from "./db";
import { MAILBOX, missingSecrets, type Env } from "./env";
import { ImapClient, ImapError, type NewMessage, type Transport } from "./imap";
import { Notifier } from "./notify";
import { OAuthError, refresh, type Provider } from "./oauth";
import { b64decode, b64encode, isoNow, utf8, utf8Decode, withTimeout } from "./util";

export type Connect = (host: string, port: number) => Promise<Transport>;

const MINUTE = 60_000;
const AUTH_RETRY_MS = 30 * MINUTE;
const BACKOFF_CAP_MS = 5 * MINUTE;
const LEASE_MS = 2 * MINUTE;
const CHECK_TIMEOUT_MS = 45_000;
/** Beyond this many new messages only UIDs and flags are fetched (enough for a summary). */
const ENVELOPE_LIMIT = 50;
/** One socket + one token refresh + pushes per account: stay under 6 open connections. */
const CONCURRENCY = 3;

export interface CheckResult {
  state: "idle" | "backoff" | "auth_error";
  detail: string | null;
  failures: number;
  nextCheckAt: number;
  newMessages: number;
  pushes: number;
}

/** Only unread mail that the account did not send itself (same rule as relay/). */
export function selectForNotification(msgs: NewMessage[], email: string, username: string): NewMessage[] {
  const own = [email.toLowerCase(), username.toLowerCase()];
  return msgs.filter((m) => !m.seen && !own.includes(m.fromAddr.toLowerCase()));
}

function providerOf(a: db.AccountRow): Provider {
  if (a.oauth_provider === "google") return { kind: "google" };
  return { kind: "microsoft", tenant: a.oauth_tenant ?? "common" };
}

async function accessToken(env: Env, a: db.AccountRow, refreshToken: string, key: Uint8Array, now: number): Promise<string> {
  if (a.token_ct && a.token_nonce && (a.token_expires_at ?? 0) > now + 5 * MINUTE) {
    const ct = b64decode(a.token_ct);
    const nonce = b64decode(a.token_nonce);
    if (ct && nonce) {
      try {
        return utf8Decode(masterDecrypt(key, a.id, ct, nonce));
      } catch {
        // fall through to a refresh
      }
    }
  }
  if (!a.oauth_client_id) throw new OAuthError("oauth settings missing", true);
  const tok = await refresh(providerOf(a), a.oauth_client_id, refreshToken, now);
  if (tok.newRefreshToken) {
    const s = masterEncrypt(key, a.id, utf8(tok.newRefreshToken));
    await db.updateSecret(env.DB, a.id, b64encode(s.ct), b64encode(s.nonce));
  }
  const c = masterEncrypt(key, a.id, utf8(tok.token));
  await db.setTokenCache(env.DB, a.id, b64encode(c.ct), b64encode(c.nonce), tok.expiresAt);
  return tok.token;
}

export async function checkAccount(env: Env, connect: Connect, a: db.AccountRow, notifier: Notifier, now: number): Promise<CheckResult> {
  const key = decodeKey(env.MASTER_KEY);
  const ct = b64decode(a.secret_ct);
  const nonce = b64decode(a.nonce);
  if (!ct || !nonce) throw new ImapError("stored secret unreadable", "auth");
  let secret: string;
  try {
    secret = utf8Decode(masterDecrypt(key, a.id, ct, nonce));
  } catch {
    throw new ImapError("stored secret unreadable (master key changed?)", "auth");
  }
  const bearer = a.auth_kind === "xoauth2" ? await accessToken(env, a, secret, key, now) : null;

  const transport = await connect(a.host, a.port);
  const imap = new ImapClient(transport);
  let newMessages = 0;
  let pushes = 0;
  try {
    await imap.greeting();
    if (bearer) await imap.authenticateXOAuth2(a.username, bearer);
    else await imap.login(a.username, secret);
    // Before EXAMINE: STATUS is meant for mailboxes that are not selected.
    const unseen = await imap.unseen(MAILBOX).catch(() => null);
    if (unseen !== null && unseen !== a.unseen) await db.setUnseen(env.DB, a.id, unseen);
    const info = await imap.examine(MAILBOX);
    const nowIso = isoNow(now);
    const stored = await db.getMailboxState(env.DB, a.id, MAILBOX);
    if (!stored || stored.uidvalidity !== info.uidValidity) {
      // First check or UIDVALIDITY changed: start from "now", never announce old mail.
      const start = info.uidNext !== null ? Math.max(0, info.uidNext - 1) : await imap.highestUid();
      await db.setMailboxState(env.DB, a.id, MAILBOX, info.uidValidity, start, nowIso);
    } else if (info.uidNext === null || info.uidNext - 1 > stored.last_uid) {
      const expected = info.uidNext === null ? 0 : info.uidNext - 1 - stored.last_uid;
      const msgs = await imap.fetchNewSince(stored.last_uid, expected <= ENVELOPE_LIMIT);
      if (msgs.length > 0) {
        newMessages = msgs.length;
        const newLast = Math.max(stored.last_uid, ...msgs.map((m) => m.uid));
        const toNotify = selectForNotification(msgs, a.email, a.username);
        const ctx = { accountId: a.id, label: a.label, mailbox: MAILBOX, uidValidity: info.uidValidity };
        // The alert carries the new total, so the icon changes with the banner.
        const badge = unseen === null ? undefined : await db.badgeTotal(env.DB);
        if (toNotify.length > SUMMARY_THRESHOLD || expected > ENVELOPE_LIMIT) {
          if (toNotify.length > 0) {
            const uid = Math.max(...toNotify.map((m) => m.uid));
            pushes += await notifier.notifyAlert(ctx, { kind: "summary", count: toNotify.length, uid }, badge);
          }
        } else {
          for (const m of toNotify) {
            pushes += await notifier.notifyAlert(ctx, { kind: "message", sender: m.sender, subject: m.subject, uid: m.uid }, badge);
          }
        }
        if (badge !== undefined && pushes > 0) await notifier.badgeSent(badge);
        // Saved after the pushes: a crash in between repeats an alert rather than losing it.
        await db.setMailboxState(env.DB, a.id, MAILBOX, info.uidValidity, newLast, nowIso);
      }
    }
    await imap.logout();
  } finally {
    await imap.close().catch(() => undefined);
  }
  return { state: "idle", detail: null, failures: 0, nextCheckAt: 0, newMessages, pushes };
}

export function failureResult(a: db.AccountRow, err: unknown, now: number): CheckResult {
  const failures = a.failures + 1;
  const message = err instanceof Error ? err.message : String(err);
  const isAuth = (err instanceof OAuthError && err.rejected) || (err instanceof ImapError && err.kind === "auth");
  if (isAuth) {
    return { state: "auth_error", detail: message.slice(0, 160), failures, nextCheckAt: now + AUTH_RETRY_MS, newMessages: 0, pushes: 0 };
  }
  const delay = Math.min(BACKOFF_CAP_MS, MINUTE * 2 ** Math.min(failures - 1, 4)) * (0.8 + Math.random() * 0.4);
  return { state: "backoff", detail: message.slice(0, 160), failures, nextCheckAt: now + delay, newMessages: 0, pushes: 0 };
}

/** One account, start to finish, holding its lease. Returns null if another run had it. */
export async function runOne(env: Env, connect: Connect, a: db.AccountRow, notifier: Notifier, now: number): Promise<CheckResult | null> {
  if (!(await db.acquireLease(env.DB, a.id, now, now + LEASE_MS))) return null;
  let result: CheckResult;
  try {
    result = await withTimeout(checkAccount(env, connect, a, notifier, now), CHECK_TIMEOUT_MS, "account check");
  } catch (e) {
    result = failureResult(a, e, now);
  }
  await db.finishCheck(env.DB, a.id, result, isoNow(now));
  console.log(JSON.stringify({ account: a.id, state: result.state, new: result.newMessages, pushes: result.pushes, detail: result.detail }));
  return result;
}

/** Checks the given accounts (a few at a time), then pushes the badge if the total changed. */
export async function checkAll(env: Env, connect: Connect, accounts: db.AccountRow[], notifier: Notifier, now: number): Promise<void> {
  for (let i = 0; i < accounts.length; i += CONCURRENCY) {
    await Promise.all(accounts.slice(i, i + CONCURRENCY).map((a) => runOne(env, connect, a, notifier, now)));
  }
  // Also when nothing was due: a removed account changes the total too.
  await notifier.syncBadge().catch((e) => console.error(JSON.stringify({ event: "badge failed", error: String(e).slice(0, 160) })));
}

export async function runScheduled(env: Env, connect: Connect, now = Date.now()): Promise<void> {
  const missing = missingSecrets(env);
  if (missing.length > 0) {
    console.error(JSON.stringify({ event: "secrets missing", missing }));
    return;
  }
  const due = await db.dueAccounts(env.DB, now);
  const notifier = new Notifier(env);
  await checkAll(env, connect, due, notifier, now);
  if (new Date(now).getUTCMinutes() === 0) {
    await db.pruneNotifications(env.DB, isoNow(now - 30 * 24 * 60 * MINUTE));
  }
}
