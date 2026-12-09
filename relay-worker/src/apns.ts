// APNs: payload (protocol §6), provider token (JWT ES256) and the HTTP/2 request.
// From a deployed Worker, fetch reaches Apple over HTTP/2 through Cloudflare's edge;
// local `wrangler dev` cannot (workerd speaks HTTP/1.1 only).
import { b64urlEncode, utf8 } from "./util";

export type Preview = "full" | "sender" | "none";
export const PREVIEWS: Preview[] = ["full", "sender", "none"];

const MAX_SENDER = 120;
const MAX_SUBJECT = 240;
export const SUMMARY_THRESHOLD = 5;

export type Alert =
  | { kind: "message"; sender: string; subject: string; uid: number }
  | { kind: "summary"; count: number; uid: number };

export interface AlertContext {
  accountId: string;
  label: string;
  mailbox: string;
  uidValidity: number;
}

function truncate(s: string, max: number): string {
  const t = s.trim();
  const chars = Array.from(t);
  return chars.length <= max ? t : chars.slice(0, max - 1).join("") + "…";
}

/** `badge`: the icon's unread count to set with the alert (omitted when unknown). */
export function buildPayload(ctx: AlertContext, alert: Alert, preview: Preview, badge?: number): Record<string, unknown> {
  let title: string;
  let body: string;
  if (alert.kind === "message") {
    const sender = truncate(alert.sender, MAX_SENDER);
    const subject = alert.subject.trim() ? truncate(alert.subject, MAX_SUBJECT) : "(sin asunto)";
    [title, body] = preview === "full" ? [sender, subject]
      : preview === "sender" ? [sender, "Correo nuevo"]
      : ["Correo nuevo", "Abre Gato para leerlo"];
  } else {
    [title, body] = [`${alert.count} correos nuevos`, "Abre Gato para leerlos"];
  }
  return {
    aps: {
      alert: { title, subtitle: ctx.label, body },
      ...(badge === undefined ? {} : { badge }),
      "thread-id": `${ctx.accountId}:${ctx.mailbox}`,
      "mutable-content": 1,
      sound: "default",
    },
    acct: ctx.accountId,
    mbox: ctx.mailbox,
    uid: alert.uid,
    uidv: ctx.uidValidity,
  };
}

/** Only the icon's number: no banner, no sound, does not wake the app. */
export function badgePayload(badge: number): Record<string, unknown> {
  return { aps: { badge } };
}

export function testPayload(): Record<string, unknown> {
  return { aps: { alert: { title: "Gato", subtitle: "Relay", body: "Aviso de prueba: el relay funciona" }, sound: "default" } };
}

function pemToDer(pem: string): Uint8Array {
  const b64 = pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  return Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
}

/** ES256 provider token: {"alg":"ES256","kid":…}.{"iss":team,"iat":…}. Apple allows 20–60 min reuse. */
export async function providerToken(p8: string, keyId: string, teamId: string, now = Date.now()): Promise<string> {
  const key = await crypto.subtle.importKey("pkcs8", pemToDer(p8), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const header = b64urlEncode(utf8(JSON.stringify({ alg: "ES256", kid: keyId })));
  const claims = b64urlEncode(utf8(JSON.stringify({ iss: teamId, iat: Math.floor(now / 1000) })));
  const input = `${header}.${claims}`;
  // Web Crypto returns the raw r||s (IEEE P1363) form, which is exactly what JWS ES256 wants.
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, utf8(input)));
  return `${input}.${b64urlEncode(sig)}`;
}

export type PushOutcome =
  | { kind: "sent"; apnsId: string | null }
  | { kind: "gone"; reason: string }
  | { kind: "failed"; reason: string; badToken: boolean };

export async function sendPush(bearer: string, env: string, token: string, topic: string, payload: unknown): Promise<PushOutcome> {
  const host = env === "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com";
  let resp: Response;
  try {
    resp = await fetch(`https://${host}/3/device/${token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${bearer}`,
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-topic": topic,
        "content-type": "application/json",
      },
      body: JSON.stringify(payload),
    });
  } catch (e) {
    return { kind: "failed", reason: `network: ${String(e).slice(0, 80)}`, badToken: false };
  }
  if (resp.status === 200) return { kind: "sent", apnsId: resp.headers.get("apns-id") };
  const reason = String(((await resp.json().catch(() => ({}))) as { reason?: unknown }).reason ?? "");
  if (resp.status === 410 || reason === "BadDeviceToken" || reason === "Unregistered") {
    return { kind: "gone", reason: `${resp.status} ${reason}` };
  }
  return {
    kind: "failed",
    reason: `${resp.status} ${reason}`.trim(),
    badToken: reason === "ExpiredProviderToken" || reason === "InvalidProviderToken",
  };
}
