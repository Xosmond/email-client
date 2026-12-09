// The IMAP client against the real Dovecot of infra/test (IMAPS 127.0.0.1:59993, self-signed).
// Opt-in:  docker compose -f infra/test/docker-compose.yml up -d --build --wait dovecot
//          GATO_IMAP_IT=1 npm test
import { Duplex } from "node:stream";
import tls from "node:tls";
import { describe, expect, it } from "vitest";
import { ImapClient, ImapError, type Transport } from "../src/imap";
import { utf8 } from "../src/util";

const HOST = process.env.GATO_IMAP_HOST ?? "127.0.0.1";
const PASSWORD = "gato-test-password";

async function connect(): Promise<Transport> {
  const socket = tls.connect({ host: HOST, port: 59993, rejectUnauthorized: false });
  await new Promise<void>((resolve, reject) => socket.once("secureConnect", resolve).once("error", reject));
  const web = Duplex.toWeb(socket) as unknown as { readable: ReadableStream<Uint8Array>; writable: WritableStream<Uint8Array> };
  return { readable: web.readable, writable: web.writable, close: () => { socket.destroy(); } };
}

async function session(user: string): Promise<ImapClient> {
  const c = new ImapClient(await connect());
  await c.greeting();
  await c.login(user, PASSWORD);
  return c;
}

function message(subject: string, from: string, id: string): Uint8Array {
  return utf8(`From: ${from}\r\nTo: yo@test.local\r\nSubject: ${subject}\r\nMessage-ID: <${id}@test.local>\r\nDate: Wed, 2 Dec 2026 09:41:00 -0600\r\n\r\nHola\r\n`);
}

async function append(c: ImapClient, raw: Uint8Array, seen = false): Promise<void> {
  const r = await c.command([`APPEND INBOX ${seen ? "(\\Seen) " : ""}`, { literal: raw }]);
  expect(r.status).toBe("OK");
}

describe.runIf(process.env.GATO_IMAP_IT === "1")("Dovecot integration", () => {
  it("finds only the mail that arrived after the last check", async () => {
    const user = `worker-${crypto.randomUUID().slice(0, 8)}@test.local`;
    const c = await session(user);
    await append(c, message("Primero", "Ana Ruiz <ana@example.com>", "w1"));
    const first = await c.examine("INBOX");
    expect(first.uidValidity).toBeGreaterThan(0);
    expect(first.uidNext).toBe(2);
    const last = (first.uidNext ?? 1) - 1;

    await append(c, message("=?utf-8?Q?Revisi=C3=B3n_del_contrato?=", "=?utf-8?Q?Marco_D=C3=ADaz?= <marco@example.com>", "w2"));
    await append(c, message("Ya leído", "Ana Ruiz <ana@example.com>", "w3"), true);
    await c.examine("INBOX");
    const fresh = await c.fetchNewSince(last);
    expect(fresh.map((m) => m.subject)).toEqual(["Revisión del contrato", "Ya leído"]);
    expect(fresh[0]).toMatchObject({ uid: 2, seen: false, sender: "Marco Díaz", fromAddr: "marco@example.com" });
    expect(fresh[1]?.seen).toBe(true);
    expect(await c.highestUid()).toBe(3);
    expect(await c.fetchNewSince(3)).toEqual([]); // "4:*" returns the last one; it is filtered out
    await c.logout();
    await c.close();
  });

  it("reports a bad password as an auth error", async () => {
    const c = new ImapClient(await connect());
    await c.greeting();
    await expect(c.login("x@test.local", "wrong")).rejects.toSatisfy((e) => e instanceof ImapError && e.kind === "auth");
    await c.close();
  });
});
