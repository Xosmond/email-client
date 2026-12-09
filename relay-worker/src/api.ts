// HTTP API (protocol §5) behind the HMAC check (protocol §2). Same validation and error codes
// as relay/src/api.rs, so the app cannot tell the two relays apart.
import { PREVIEWS } from "./apns";
import { decodeKey, masterEncrypt, unseal, verifyRequest } from "./crypto";
import * as db from "./db";
import { missingSecrets, VERSION, type Env } from "./env";
import { BADGE_KEY, Notifier } from "./notify";
import { validClientId, validTenant } from "./oauth";
import { checkAll, runOne, type Connect } from "./poll";
import { b64encode, errorResponse, isoNow, json } from "./util";

export const MAX_BODY = 64 * 1024;
export const MAX_SKEW_SECS = 300;

const bad = (message: string) => errorResponse(400, "invalid_request", message);
const ACCOUNT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

async function readBody(req: Request): Promise<Uint8Array | Response> {
  const len = Number(req.headers.get("content-length") ?? "0");
  if (len > MAX_BODY) return errorResponse(413, "too_large", "body over 64 KB");
  const body = new Uint8Array(await req.arrayBuffer());
  if (body.length > MAX_BODY) return errorResponse(413, "too_large", "body over 64 KB");
  return body;
}

async function authenticate(req: Request, url: URL, body: Uint8Array, psk: Uint8Array, nowSecs: number): Promise<Response | null> {
  const ts = req.headers.get("x-gato-timestamp");
  const sig = req.headers.get("x-gato-signature");
  if (!ts || !sig) return errorResponse(401, "unauthorized", "missing signature headers");
  if (!/^\d{1,12}$/.test(ts)) return errorResponse(401, "unauthorized", "bad timestamp");
  if (Math.abs(nowSecs - Number(ts)) > MAX_SKEW_SECS) {
    return errorResponse(401, "unauthorized", "timestamp outside the 5 minute window");
  }
  if (!(await verifyRequest(psk, ts, req.method, url.pathname + url.search, body, sig))) {
    return errorResponse(401, "unauthorized", "bad signature");
  }
  return null;
}

function parseJson<T>(body: Uint8Array): T | Response {
  try {
    return JSON.parse(new TextDecoder().decode(body)) as T;
  } catch (e) {
    return bad(`invalid JSON body: ${String(e).slice(0, 120)}`);
  }
}

const str = (v: unknown): v is string => typeof v === "string";
const validHost = (h: string) => h.length > 0 && h.length <= 253 && /^[A-Za-z0-9.:\-[\]]+$/.test(h);

interface AccountReq {
  kind?: unknown; label?: unknown; email?: unknown; host?: unknown; port?: unknown; username?: unknown;
  auth?: unknown; secret?: unknown; mailboxes?: unknown; enabled?: unknown;
  oauth?: { provider?: unknown; client_id?: unknown; tenant?: unknown } | null;
}

async function putAccount(env: Env, id: string, body: Uint8Array, ctx: ExecutionContext, connect: Connect, now: number): Promise<Response> {
  if (!ACCOUNT_ID.test(id)) return errorResponse(400, "invalid_id", "account id must be a lowercase UUID");
  const r = parseJson<AccountReq>(body);
  if (r instanceof Response) return r;
  if (!str(r.kind) || !["gmail", "icloud", "outlook", "imap"].includes(r.kind)) return bad("kind must be gmail, icloud, outlook or imap");
  if (!str(r.auth) || !["password", "xoauth2"].includes(r.auth)) return bad("auth must be password or xoauth2");
  if (!str(r.label) || !r.label.trim() || Array.from(r.label).length > 100) return bad("label is required (max 100 chars)");
  if (!str(r.email) || !r.email.includes("@") || r.email.length > 320) return bad("email is invalid");
  if (!str(r.host) || !validHost(r.host)) return bad("host is invalid");
  const port = r.port === undefined ? 993 : r.port;
  if (typeof port !== "number" || !Number.isInteger(port) || port < 1 || port > 65535) return bad("port is invalid");
  if (!str(r.username) || !r.username || r.username.length > 320) return bad("username is required");
  if (!str(r.secret)) return bad("secret is required");

  let provider: string | null = null, clientId: string | null = null, tenant: string | null = null;
  if (r.auth === "xoauth2") {
    const o = r.oauth;
    if (!o) return bad("oauth is required for xoauth2");
    if (!str(o.client_id) || !validClientId(o.client_id.trim())) return bad("oauth.client_id is invalid");
    const p = o.provider === undefined || o.provider === null ? "microsoft" : o.provider;
    if (p === "microsoft") {
      if (!str(o.tenant) || !validTenant(o.tenant)) return bad("oauth.tenant is required for microsoft");
      tenant = o.tenant;
    } else if (p === "google") {
      if (r.kind !== "gmail") return bad("google sign-in is only for gmail accounts");
    } else {
      return bad("oauth.provider must be microsoft or google");
    }
    provider = p;
    clientId = o.client_id.trim();
  }
  const mailboxes = r.mailboxes === undefined || r.mailboxes === null ? ["INBOX"] : r.mailboxes;
  if (!Array.isArray(mailboxes) || mailboxes.length === 0 || mailboxes.length > 50 ||
      mailboxes.some((m) => !str(m) || !m || m.length > 200)) return bad("mailboxes is invalid");
  const enabled = r.enabled === undefined ? true : r.enabled;
  if (typeof enabled !== "boolean") return bad("enabled must be a boolean");

  const plain = await unseal(decodeKey(env.PSK), id, r.secret);
  let ok = plain !== null && plain.length > 0;
  if (ok) {
    try {
      new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(plain!);
    } catch {
      ok = false;
    }
  }
  if (!ok) return errorResponse(400, "seal_invalid", "secret seal does not open for this account");
  const enc = masterEncrypt(decodeKey(env.MASTER_KEY), id, plain!);
  plain!.fill(0);

  await db.upsertAccount(env.DB, {
    id, kind: r.kind, label: r.label.trim(), email: r.email.trim(), host: r.host, port, username: r.username,
    auth_kind: r.auth as "password" | "xoauth2", oauth_provider: provider, oauth_client_id: clientId, oauth_tenant: tenant,
    mailboxes: mailboxes as string[], secret_ct: b64encode(enc.ct), nonce: b64encode(enc.nonce), enabled,
  }, isoNow(now));
  console.log(JSON.stringify({ event: "account stored", account: id, enabled }));
  // Check right away: the status turns idle (or auth_error) without waiting for the next minute.
  if (enabled) {
    ctx.waitUntil((async () => {
      const row = await db.getAccount(env.DB, id);
      if (row) await runOne(env, connect, row, new Notifier(env), Date.now());
    })());
  }
  return new Response(null, { status: 204 });
}

interface DeviceReq { token?: unknown; env?: unknown; bundle_id?: unknown; preview?: unknown }

async function postDevice(env: Env, body: Uint8Array, now: number): Promise<Response> {
  const r = parseJson<DeviceReq>(body);
  if (r instanceof Response) return r;
  const token = str(r.token) ? r.token.toLowerCase() : "";
  if (!(token.length >= 32 && token.length <= 200 && token.length % 2 === 0 && /^[0-9a-f]+$/.test(token))) {
    return bad("token must be the APNs device token in hex");
  }
  if (r.env !== "sandbox" && r.env !== "production") return bad("env must be sandbox or production");
  if (!str(r.preview) || !(PREVIEWS as string[]).includes(r.preview)) return bad("preview must be full, sender or none");
  if (!str(r.bundle_id) || !r.bundle_id || r.bundle_id.length > 155 || !/^[A-Za-z0-9.-]+$/.test(r.bundle_id)) {
    return bad("bundle_id is invalid");
  }
  await db.upsertDevice(env.DB, { apns_token: token, env: r.env, bundle_id: r.bundle_id, preview: r.preview as "full" }, isoNow(now));
  // A new (or reinstalled) device has no badge yet: the next check pushes the current one.
  await db.deleteMeta(env.DB, BADGE_KEY);
  console.log(JSON.stringify({ event: "device registered", env: r.env }));
  return new Response(null, { status: 204 });
}

async function status(env: Env, now: number): Promise<Response> {
  const [accounts, devices, last] = await Promise.all([
    db.listAccounts(env.DB),
    db.listDevices(env.DB),
    db.lastNotifications(env.DB),
  ]);
  return json(200, {
    version: VERSION,
    devices: devices.length,
    accounts: accounts.map((a) => ({
      id: a.id,
      label: a.label,
      kind: a.kind,
      state: a.enabled ? a.state : "disabled",
      since: a.state_since || isoNow(now),
      detail: a.state === "backoff" || a.state === "auth_error" ? a.state_detail : null,
      last_notification_at: last.get(a.id) ?? null,
    })),
  });
}

/**
 * POST /v1/check: the app changed something on the server (read, archived…) and wants the
 * badge on every device to follow now rather than at the next minute. Healthy accounts only:
 * one in backoff or auth_error keeps its schedule. The lease drops overlapping runs.
 */
export async function checkNow(env: Env, connect: Connect, now = Date.now()): Promise<void> {
  const healthy = (await db.listAccounts(env.DB)).filter((a) => a.enabled && (a.state === "idle" || a.state === "connecting"));
  await checkAll(env, connect, healthy, new Notifier(env), now);
}

export async function handle(req: Request, env: Env, ctx: ExecutionContext, connect: Connect, now = Date.now()): Promise<Response> {
  const url = new URL(req.url);
  if (url.pathname === "/healthz" && req.method === "GET") return new Response("ok");

  const routes: [string, RegExp][] = [
    ["PUT", /^\/v1\/accounts\/([^/]+)$/], ["DELETE", /^\/v1\/accounts\/([^/]+)$/],
    ["POST", /^\/v1\/devices$/], ["DELETE", /^\/v1\/devices\/([^/]+)$/],
    ["GET", /^\/v1\/status$/], ["POST", /^\/v1\/test-notification$/],
    ["POST", /^\/v1\/check$/],
  ];
  const index = routes.findIndex(([m, re]) => m === req.method && re.test(url.pathname));
  const route = routes[index];
  if (!route) return errorResponse(404, "not_found", "no such route");
  const missing = missingSecrets(env);
  if (missing.length > 0) {
    console.error(JSON.stringify({ event: "secrets missing", missing }));
    return errorResponse(500, "misconfigured", `secret not set: ${missing.join(", ")}`);
  }

  const body = await readBody(req);
  if (body instanceof Response) return body;
  const denied = await authenticate(req, url, body, decodeKey(env.PSK), Math.floor(now / 1000));
  if (denied) return denied;

  const param = decodeURIComponent(route[1].exec(url.pathname)?.[1] ?? "");
  try {
    switch (index) {
      case 0: // PUT /v1/accounts/:id
        return await putAccount(env, param, body, ctx, connect, now);
      case 1: // DELETE /v1/accounts/:id (idempotent)
        if (!ACCOUNT_ID.test(param)) return errorResponse(400, "invalid_id", "account id must be a lowercase UUID");
        await db.deleteAccount(env.DB, param);
        return new Response(null, { status: 204 });
      case 2: // POST /v1/devices
        return await postDevice(env, body, now);
      case 3: // DELETE /v1/devices/:token (idempotent, case-insensitive)
        await db.deleteDevice(env.DB, param.toLowerCase());
        return new Response(null, { status: 204 });
      case 4: // GET /v1/status
        return await status(env, now);
      case 5: // POST /v1/test-notification
        ctx.waitUntil(new Notifier(env).notifyTest().then((n) => console.log(JSON.stringify({ event: "test notification", pushes: n }))));
        return new Response(null, { status: 202 });
      default: // POST /v1/check
        ctx.waitUntil(checkNow(env, connect));
        return new Response(null, { status: 202 });
    }
  } catch (e) {
    console.error(JSON.stringify({ event: "internal error", error: String(e).slice(0, 200) }));
    return errorResponse(500, "internal", "internal error");
  }
}
