// End to end against a running Worker (`npm run dev`), signed like the app signs.
// Opt-in:  GATO_SMOKE_URL=http://127.0.0.1:8787 GATO_SMOKE_PSK=<the PSK in .dev.vars> npm test
import { describe, expect, it } from "vitest";
import { decodeKey, sealWithNonce, signRequest } from "../src/crypto";
import { utf8 } from "../src/util";

const BASE = process.env.GATO_SMOKE_URL ?? "";
const psk = BASE ? decodeKey(process.env.GATO_SMOKE_PSK ?? "") : new Uint8Array(32);

async function call(method: string, path: string, body?: unknown, ts = Math.floor(Date.now() / 1000)): Promise<Response> {
  const bytes = body === undefined ? new Uint8Array(0) : utf8(JSON.stringify(body));
  const sig = await signRequest(psk, String(ts), method, path, bytes);
  return fetch(BASE + path, {
    method,
    headers: { "x-gato-timestamp": String(ts), "x-gato-signature": sig, "content-type": "application/json" },
    body: body === undefined ? undefined : bytes,
  });
}

const status = async () => (await (await call("GET", "/v1/status")).json()) as {
  version: string; devices: number; accounts: { id: string; state: string; detail: string | null }[];
};

describe.runIf(BASE !== "")("smoke: running Worker", () => {
  const id = crypto.randomUUID();
  const seal = (secret: string, account = id) => sealWithNonce(psk, account, crypto.getRandomValues(new Uint8Array(12)), utf8(secret));

  it("rejects unsigned, stale and forged requests", async () => {
    expect((await fetch(`${BASE}/v1/status`)).status).toBe(401);
    expect((await call("GET", "/v1/status", undefined, Math.floor(Date.now() / 1000) - 600)).status).toBe(401);
    const forged = await fetch(`${BASE}/v1/status`, { headers: { "x-gato-timestamp": String(Math.floor(Date.now() / 1000)), "x-gato-signature": "00".repeat(32) } });
    expect(forged.status).toBe(401);
    expect((await fetch(`${BASE}/healthz`)).status).toBe(200);
  });

  it("validates accounts like relay/", async () => {
    const base = { kind: "imap", label: "Smoke", email: "gato-smoke@gmail.com", host: "imap.gmail.com", port: 993, username: "gato-smoke@gmail.com", auth: "password" };
    expect((await call("PUT", "/v1/accounts/NOT-A-UUID", { ...base, secret: await seal("x") })).status).toBe(400);
    const wrongSeal = await call("PUT", `/v1/accounts/${id}`, { ...base, secret: await seal("x", crypto.randomUUID()) });
    expect(wrongSeal.status).toBe(400);
    expect(((await wrongSeal.json()) as { error: string }).error).toBe("seal_invalid");
    const googleOnOutlook = await call("PUT", `/v1/accounts/${id}`, { ...base, kind: "outlook", auth: "xoauth2", oauth: { provider: "google", client_id: "1-x.apps.googleusercontent.com" }, secret: await seal("r") });
    expect(googleOnOutlook.status).toBe(400);
  });

  it("logs in to Gmail over TLS from workerd and reports a wrong password as auth_error", async () => {
    const r = await call("PUT", `/v1/accounts/${id}`, {
      kind: "imap", label: "Smoke", email: "gato-smoke@gmail.com", host: "imap.gmail.com", port: 993,
      username: "gato-smoke@gmail.com", auth: "password", secret: await seal("not-the-password"),
    });
    expect(r.status).toBe(204);
    let acct: { state: string; detail: string | null } | undefined;
    for (let i = 0; i < 30; i++) {
      acct = (await status()).accounts.find((a) => a.id === id);
      if (acct && acct.state !== "connecting") break;
      await new Promise((ok) => setTimeout(ok, 500));
    }
    expect(acct?.state).toBe("auth_error");
    expect(acct?.detail).toMatch(/login failed/i);
  });

  it("registers devices, accepts a test notification and runs the cron", async () => {
    const token = "ab".repeat(32);
    expect((await call("POST", "/v1/devices", { token, env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" })).status).toBe(204);
    expect((await status()).devices).toBeGreaterThanOrEqual(1);
    expect((await call("POST", "/v1/test-notification")).status).toBe(202);
    expect((await fetch(`${BASE}/__scheduled?cron=*+*+*+*+*`)).status).toBe(200);
    expect((await call("DELETE", `/v1/devices/${token.toUpperCase()}`)).status).toBe(204);
    expect((await call("DELETE", `/v1/accounts/${id}`)).status).toBe(204);
    expect((await status()).accounts.find((a) => a.id === id)).toBeUndefined();
  });
});
