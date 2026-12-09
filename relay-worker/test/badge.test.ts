// The icon badge: each check reads INBOX's unread count (STATUS UNSEEN), the relay sums it for
// every device and pushes it when it changes. Runs against a scripted in-memory IMAP server.
import { afterEach, describe, expect, it, vi } from "vitest";
import { buildPayload } from "../src/apns";
import { handle } from "../src/api";
import { decodeKey, masterEncrypt, signRequest } from "../src/crypto";
import * as db from "../src/db";
import type { Env } from "../src/env";
import type { Transport } from "../src/imap";
import { BADGE_KEY } from "../src/notify";
import { runScheduled } from "../src/poll";
import { b64encode, b64urlEncode, isoNow, utf8 } from "../src/util";
import { memoryD1 } from "./d1-shim";

interface Msg { uid: number; seen: boolean; subject: string }

/** One INBOX per host, spoken over a fake socket: just the commands the relay sends. */
class FakeImap {
  boxes = new Map<string, Msg[]>();
  statusRefused = false;

  connect = async (host: string): Promise<Transport> => {
    const box = this.boxes.get(host) ?? [];
    let push!: (s: string) => void;
    const readable = new ReadableStream<Uint8Array>({
      start(c) {
        push = (s) => c.enqueue(utf8(s));
      },
    });
    push("* OK [CAPABILITY IMAP4rev1] fake ready\r\n");
    const writable = new WritableStream<Uint8Array>({
      write: (chunk) => {
        for (const line of new TextDecoder().decode(chunk).split("\r\n").filter(Boolean)) push(this.reply(line, box));
      },
    });
    return { readable, writable, close: () => undefined };
  };

  private reply(line: string, box: Msg[]): string {
    const [tag, ...rest] = line.split(" ");
    const cmd = rest.join(" ").toUpperCase();
    if (cmd.startsWith("LOGIN")) return `${tag} OK logged in\r\n`;
    if (cmd.startsWith("STATUS")) {
      if (this.statusRefused) return `${tag} NO not today\r\n`;
      return `* STATUS INBOX (UNSEEN ${box.filter((m) => !m.seen).length})\r\n${tag} OK\r\n`;
    }
    if (cmd.startsWith("EXAMINE")) {
      const next = Math.max(0, ...box.map((m) => m.uid)) + 1;
      return `* ${box.length} EXISTS\r\n* OK [UIDVALIDITY 7]\r\n* OK [UIDNEXT ${next}]\r\n${tag} OK [READ-ONLY]\r\n`;
    }
    if (cmd.startsWith("UID FETCH")) {
      const from = Number(/UID FETCH (\d+):\*/.exec(cmd)?.[1] ?? "1");
      const hits = box.filter((m) => m.uid >= from);
      const shown = hits.length > 0 ? hits : box.slice(-1); // "n:*" always returns the last one
      const lines = shown.map((m) => `* ${box.indexOf(m) + 1} FETCH (UID ${m.uid} FLAGS (${m.seen ? "\\Seen" : ""}) ` +
        `ENVELOPE ("Wed, 2 Dec 2026 09:41:00 -0600" "${m.subject}" (("Ana" NIL "ana" "example.com")) NIL NIL NIL NIL NIL NIL "<${m.uid}@x>"))\r\n`);
      return `${lines.join("")}${tag} OK\r\n`;
    }
    if (cmd.startsWith("LOGOUT")) return `* BYE\r\n${tag} OK\r\n`;
    return `${tag} BAD unknown\r\n`;
  }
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

async function addAccount(env: Env, host: string): Promise<string> {
  const id = crypto.randomUUID();
  const enc = masterEncrypt(decodeKey(env.MASTER_KEY), id, utf8("secret"));
  await db.upsertAccount(env.DB, {
    id, kind: "imap", label: host, email: `yo@${host}`, host, port: 993, username: `yo@${host}`, auth_kind: "password",
    oauth_provider: null, oauth_client_id: null, oauth_tenant: null, mailboxes: ["INBOX"],
    secret_ct: b64encode(enc.ct), nonce: b64encode(enc.nonce), enabled: true,
  }, isoNow());
  return id;
}

function capturePushes(): Record<string, unknown>[] {
  const pushes: Record<string, unknown>[] = [];
  vi.stubGlobal("fetch", async (_url: string, init: RequestInit) => {
    pushes.push(JSON.parse(String(init.body)));
    return new Response(null, { status: 200, headers: { "apns-id": `id-${pushes.length}` } });
  });
  return pushes;
}

const unread = (n: number, from = 1): Msg[] => Array.from({ length: n }, (_, i) => ({ uid: from + i, seen: false, subject: `M${from + i}` }));

afterEach(() => vi.unstubAllGlobals());

describe("icon badge", () => {
  it("adds the payload's badge only when known", () => {
    const ctx = { accountId: "acc", label: "Personal", mailbox: "INBOX", uidValidity: 7 };
    const alert = { kind: "message" as const, sender: "Ana", subject: "Hola", uid: 9 };
    expect((buildPayload(ctx, alert, "full", 12).aps as { badge?: number }).badge).toBe(12);
    expect("badge" in (buildPayload(ctx, alert, "full").aps as object)).toBe(false);
  });

  it("sums unread mail across accounts and pushes it only when it changes", async () => {
    const env = await testEnv();
    const imap = new FakeImap();
    imap.boxes.set("a.test", unread(3));
    imap.boxes.set("b.test", unread(2));
    const a = await addAccount(env, "a.test");
    await addAccount(env, "b.test");
    await db.upsertDevice(env.DB, { apns_token: "ab".repeat(32), env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" }, isoNow());
    const pushes = capturePushes();
    let now = Date.now();
    const tick = () => runScheduled(env, imap.connect, (now += 61_000));

    // First check: old mail is never announced, but the badge is set.
    await tick();
    expect(pushes).toEqual([{ aps: { badge: 5 } }]);
    expect((await db.getAccount(env.DB, a))?.unseen).toBe(3);

    // Nothing changed: nothing sent.
    await tick();
    expect(pushes).toHaveLength(1);

    // New mail: the alert carries the new total, and no extra badge push follows.
    imap.boxes.get("a.test")!.push(...unread(1, 4));
    await tick();
    expect(pushes).toHaveLength(2);
    expect(pushes[1]).toMatchObject({ aps: { badge: 6, alert: { title: "Ana", body: "M4" } }, uid: 4 });

    // Read on another device (or webmail): only the number moves.
    for (const m of imap.boxes.get("b.test")!) m.seen = true;
    await tick();
    expect(pushes[2]).toEqual({ aps: { badge: 4 } });

    // Badge-only pushes stay out of the alert history.
    const sent = await env.DB.prepare("SELECT COUNT(*) AS n FROM notifications WHERE status = 'sent'").first<{ n: number }>();
    expect(sent?.n).toBe(1);

    // Removing an account lowers the total too.
    await db.deleteAccount(env.DB, a);
    await tick();
    expect(pushes[3]).toEqual({ aps: { badge: 0 } });
  });

  it("keeps the last count when STATUS is refused", async () => {
    const env = await testEnv();
    const imap = new FakeImap();
    imap.boxes.set("a.test", unread(2));
    const a = await addAccount(env, "a.test");
    await db.upsertDevice(env.DB, { apns_token: "ab".repeat(32), env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" }, isoNow());
    const pushes = capturePushes();
    await runScheduled(env, imap.connect, Date.now());
    imap.statusRefused = true;
    imap.boxes.get("a.test")!.push(...unread(1, 3));
    await runScheduled(env, imap.connect, Date.now() + 61_000);
    expect((await db.getAccount(env.DB, a))?.unseen).toBe(2);
    expect(pushes.map((p) => (p.aps as { badge?: number }).badge)).toEqual([2, undefined]);
  });

  it("POST /v1/check recounts now, and a new device gets the badge again", async () => {
    const env = await testEnv();
    const imap = new FakeImap();
    imap.boxes.set("a.test", unread(2));
    await addAccount(env, "a.test");
    await db.upsertDevice(env.DB, { apns_token: "ab".repeat(32), env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" }, isoNow());
    const pushes = capturePushes();
    await runScheduled(env, imap.connect, Date.now());
    expect(pushes).toEqual([{ aps: { badge: 2 } }]);

    const call = async (path: string, body?: unknown) => {
      const bytes = body === undefined ? new Uint8Array(0) : utf8(JSON.stringify(body));
      const ts = String(Math.floor(Date.now() / 1000));
      const sig = await signRequest(decodeKey(env.PSK), ts, "POST", path, bytes);
      const waits: Promise<unknown>[] = [];
      const ctx = { waitUntil: (p: Promise<unknown>) => waits.push(p), passThroughOnException: () => undefined } as unknown as ExecutionContext;
      const resp = await handle(new Request(`https://relay.test${path}`, {
        method: "POST", headers: { "x-gato-timestamp": ts, "x-gato-signature": sig }, body: body === undefined ? undefined : bytes,
      }), env, ctx, (h) => imap.connect(h));
      await Promise.all(waits);
      return resp.status;
    };

    imap.boxes.get("a.test")![0]!.seen = true;
    expect(await call("/v1/check")).toBe(202);
    expect(pushes[1]).toEqual({ aps: { badge: 1 } });

    expect(await call("/v1/devices", { token: "cd".repeat(32), env: "sandbox", bundle_id: "dev.moscoso.gato", preview: "full" })).toBe(204);
    expect(await db.getMeta(env.DB, BADGE_KEY)).toBeNull();
    expect(await call("/v1/check")).toBe(202);
    expect(pushes.slice(2)).toEqual([{ aps: { badge: 1 } }, { aps: { badge: 1 } }]); // both devices
  });
});
