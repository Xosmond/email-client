// The whole minute check (D1 state, IMAP, alerts) against the local Dovecot, with APNs faked.
// Opt-in like dovecot.test.ts: GATO_IMAP_IT=1.
import { Duplex } from "node:stream";
import tls from "node:tls";
import { afterEach, describe, expect, it, vi } from "vitest";
import { masterEncrypt } from "../src/crypto";
import * as db from "../src/db";
import type { Env } from "../src/env";
import { ImapClient, type Transport } from "../src/imap";
import { Notifier } from "../src/notify";
import { runOne } from "../src/poll";
import { b64encode, b64urlEncode, isoNow, utf8 } from "../src/util";
import { memoryD1 } from "./d1-shim";

const HOST = process.env.GATO_IMAP_HOST ?? "127.0.0.1";

async function connect(): Promise<Transport> {
  const socket = tls.connect({ host: HOST, port: 59993, rejectUnauthorized: false });
  await new Promise<void>((resolve, reject) => socket.once("secureConnect", resolve).once("error", reject));
  const web = Duplex.toWeb(socket) as unknown as { readable: ReadableStream<Uint8Array>; writable: WritableStream<Uint8Array> };
  return { readable: web.readable, writable: web.writable, close: () => { socket.destroy(); } };
}

async function seed(user: string, msgs: { subject: string; from: string; seen?: boolean }[]): Promise<void> {
  const c = new ImapClient(await connect());
  await c.greeting();
  await c.login(user, "gato-test-password");
  for (const m of msgs) {
    const raw = utf8(`From: ${m.from}\r\nTo: ${user}\r\nSubject: ${m.subject}\r\nDate: Wed, 2 Dec 2026 09:41:00 -0600\r\n\r\nHola\r\n`);
    await c.command([`APPEND INBOX ${m.seen ? "(\\Seen) " : ""}`, { literal: raw }]);
  }
  await c.logout();
  await c.close();
}

async function testEnv(): Promise<Env> {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
  const der = new Uint8Array((await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer);
  return {
    DB: memoryD1(),
    PSK: b64urlEncode(crypto.getRandomValues(new Uint8Array(32))),
    MASTER_KEY: b64urlEncode(crypto.getRandomValues(new Uint8Array(32))),
    APNS_KEY_P8: `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----`,
    APNS_KEY_ID: "ABCDE12345",
    APNS_TEAM_ID: "Z5ZEL8HREW",
    APNS_TOPIC: "dev.moscoso.gato",
  };
}

afterEach(() => vi.unstubAllGlobals());

describe.runIf(process.env.GATO_IMAP_IT === "1")("minute check against Dovecot", () => {
  it("starts quietly, then announces new unread mail and summarises bursts", async () => {
    const env = await testEnv();
    const user = `poll-${crypto.randomUUID().slice(0, 8)}@test.local`;
    const id = crypto.randomUUID();
    const key = Uint8Array.from(atob(env.MASTER_KEY.replace(/-/g, "+").replace(/_/g, "/") + "="), (c) => c.charCodeAt(0));
    const enc = masterEncrypt(key, id, utf8("gato-test-password"));
    await db.upsertAccount(env.DB, {
      id, kind: "imap", label: "Pruebas", email: user, host: HOST, port: 59993, username: user, auth_kind: "password",
      oauth_provider: null, oauth_client_id: null, oauth_tenant: null, mailboxes: ["INBOX"],
      secret_ct: b64encode(enc.ct), nonce: b64encode(enc.nonce), enabled: true,
    }, isoNow());
    await db.upsertDevice(env.DB, { apns_token: "ab".repeat(32), env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" }, isoNow());

    const pushes: { url: string; headers: Record<string, string>; body: Record<string, unknown> }[] = [];
    vi.stubGlobal("fetch", async (url: string, init: RequestInit) => {
      pushes.push({ url, headers: init.headers as Record<string, string>, body: JSON.parse(String(init.body)) });
      return new Response(null, { status: 200, headers: { "apns-id": `id-${pushes.length}` } });
    });
    const check = async () => runOne(env, connect, (await db.getAccount(env.DB, id))!, new Notifier(env), Date.now());

    await seed(user, [{ subject: "Antiguo", from: "ana@example.com" }]);
    expect(await check()).toMatchObject({ state: "idle", newMessages: 0, pushes: 0 });
    expect(pushes).toHaveLength(0); // existing mail is never announced

    await seed(user, [
      { subject: "=?utf-8?Q?Factura_de_noviembre?=", from: "=?utf-8?Q?Ana_P=C3=A9rez?= <ana@example.com>" },
      { subject: "Ya leído", from: "ana@example.com", seen: true },
      { subject: "Mío", from: user },
    ]);
    expect(await check()).toMatchObject({ state: "idle", newMessages: 3, pushes: 1 });
    expect(pushes[0]?.url).toBe(`https://api.sandbox.push.apple.com/3/device/${"ab".repeat(32)}`);
    expect(pushes[0]?.headers["apns-topic"]).toBe("dev.moscoso.gato");
    expect(pushes[0]?.headers.authorization).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    expect(pushes[0]?.body).toMatchObject({
      aps: { alert: { title: "Ana Pérez", subtitle: "Pruebas", body: "Factura de noviembre" }, "mutable-content": 1 },
      acct: id, mbox: "INBOX", uid: 2,
    });

    await seed(user, Array.from({ length: 7 }, (_, i) => ({ subject: `Lote ${i}`, from: "boletin@example.com" })));
    expect(await check()).toMatchObject({ newMessages: 7, pushes: 1 });
    expect((pushes[1]?.body.aps as { alert: unknown }).alert).toEqual({ title: "7 correos nuevos", subtitle: "Pruebas", body: "Abre Gato para leerlos" });

    expect(await check()).toMatchObject({ newMessages: 0, pushes: 0 }); // nothing new: nothing sent
    const status = await db.getAccount(env.DB, id);
    expect(status).toMatchObject({ state: "idle", failures: 0, lease_until: 0 });
    // The provider token is minted once and reused (Apple limits refreshes).
    expect(new Set(pushes.map((p) => p.headers.authorization)).size).toBe(1);
  });

  it("backs off on a wrong password with auth_error and a 30 minute retry", async () => {
    const env = await testEnv();
    const id = crypto.randomUUID();
    const key = Uint8Array.from(atob(env.MASTER_KEY.replace(/-/g, "+").replace(/_/g, "/") + "="), (c) => c.charCodeAt(0));
    const enc = masterEncrypt(key, id, utf8("wrong"));
    await db.upsertAccount(env.DB, {
      id, kind: "imap", label: "Mala", email: "x@test.local", host: HOST, port: 59993, username: "x@test.local",
      auth_kind: "password", oauth_provider: null, oauth_client_id: null, oauth_tenant: null, mailboxes: ["INBOX"],
      secret_ct: b64encode(enc.ct), nonce: b64encode(enc.nonce), enabled: true,
    }, isoNow());
    const now = Date.now();
    const r = await runOne(env, connect, (await db.getAccount(env.DB, id))!, new Notifier(env), now);
    expect(r).toMatchObject({ state: "auth_error", failures: 1 });
    expect(r?.nextCheckAt).toBe(now + 30 * 60_000);
    expect(await db.dueAccounts(env.DB, now + 60_000)).toHaveLength(0);
  });
});
