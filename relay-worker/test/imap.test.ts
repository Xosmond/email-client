import { describe, expect, it } from "vitest";
import { buildPayload, providerToken, testPayload } from "../src/apns";
import { astring, parseFetch } from "../src/imap";
import { decodeHeader } from "../src/mime";
import { refreshRequest } from "../src/oauth";
import { selectForNotification } from "../src/poll";
import { b64urlDecode, utf8 } from "../src/util";

describe("RFC 2047 (same cases as relay/src/watcher.rs)", () => {
  it("decodes encoded words and raw bytes", () => {
    expect(decodeHeader(utf8("=?utf-8?Q?Ana_P=C3=A9rez?="))).toBe("Ana Pérez");
    expect(decodeHeader(utf8("=?UTF-8?B?RmFjdHVyYSBkZSBub3ZpZW1icmU=?="))).toBe("Factura de noviembre");
    expect(decodeHeader(new Uint8Array([...utf8("Re: =?iso-8859-1?q?caf=E9?= ma"), 0xc3, 0xb1, ...utf8("ana")]))).toBe("Re: café mañana");
    expect(decodeHeader(utf8("plain subject"))).toBe("plain subject");
    expect(decodeHeader(new Uint8Array(0))).toBe("");
    expect(decodeHeader(utf8("=?utf-8?B?SG9sYSA=?= =?utf-8?B?bXVuZG8=?="))).toBe("Hola mundo");
  });
});

describe("IMAP parsing", () => {
  it("reads a FETCH with flags, envelope and a literal subject", () => {
    const subject = "Revisión del contrato";
    const lit = utf8(subject);
    const resp = new Uint8Array([
      ...utf8(`* 3 FETCH (UID 48213 FLAGS (\\Recent) ENVELOPE ("Wed, 2 Dec 2026 09:41:00 -0600" {${lit.length}}\r\n`),
      ...lit,
      ...utf8(` (("=?utf-8?Q?Marco_D=C3=ADaz?=" NIL "marco" "empresa.com")) NIL NIL (("Yo" NIL "yo" "x.com")) NIL NIL NIL "<a@b>"))\r\n`),
    ]);
    const [f] = parseFetch(resp);
    expect(f?.uid).toBe(48213);
    expect(f?.flags).toEqual(["\\Recent"]);
    expect(f?.envelope?.length).toBe(10);
  });

  it("ignores other untagged responses", () => {
    expect(parseFetch(utf8("* 4 EXISTS\r\n"))).toEqual([]);
  });

  it("quotes or literalises login strings", () => {
    expect(astring('pa"ss\\word')).toEqual(['"pa\\"ss\\\\word"']);
    expect(astring("contraseña")).toEqual([{ literal: utf8("contraseña") }]);
  });

  it("notifies only unread mail not sent by the account", () => {
    const m = (uid: number, seen: boolean, fromAddr: string) => ({ uid, seen, fromAddr, sender: "x", subject: "y" });
    const out = selectForNotification([m(1, true, "a@b.c"), m(2, false, "Yo@Gmail.com"), m(3, false, "ana@x.es")], "yo@gmail.com", "yo@gmail.com");
    expect(out.map((x) => x.uid)).toEqual([3]);
  });
});

describe("APNs payload (protocol §6)", () => {
  const ctx = { accountId: "acc", label: "Personal", mailbox: "INBOX", uidValidity: 7 };
  it("follows the preview mode", () => {
    const alert = { kind: "message" as const, sender: "Ana Pérez", subject: "Factura", uid: 9 };
    expect(buildPayload(ctx, alert, "full")).toEqual({
      aps: { alert: { title: "Ana Pérez", subtitle: "Personal", body: "Factura" }, "thread-id": "acc:INBOX", "mutable-content": 1, sound: "default" },
      acct: "acc", mbox: "INBOX", uid: 9, uidv: 7,
    });
    expect((buildPayload(ctx, alert, "sender").aps as { alert: unknown }).alert).toEqual({ title: "Ana Pérez", subtitle: "Personal", body: "Correo nuevo" });
    expect((buildPayload(ctx, alert, "none").aps as { alert: unknown }).alert).toEqual({ title: "Correo nuevo", subtitle: "Personal", body: "Abre Gato para leerlo" });
    expect((buildPayload(ctx, { ...alert, subject: " " }, "full").aps as { alert: { body: string } }).alert.body).toBe("(sin asunto)");
    expect((buildPayload(ctx, { ...alert, sender: "x".repeat(200) }, "full").aps as { alert: { title: string } }).alert.title).toHaveLength(120);
  });
  it("summarises more than five", () => {
    const p = buildPayload(ctx, { kind: "summary", count: 8, uid: 20 }, "full");
    expect((p.aps as { alert: unknown }).alert).toEqual({ title: "8 correos nuevos", subtitle: "Personal", body: "Abre Gato para leerlos" });
    expect(p.uid).toBe(20);
  });
  it("test payload has no account", () => {
    expect(testPayload()).toEqual({ aps: { alert: { title: "Gato", subtitle: "Relay", body: "Aviso de prueba: el relay funciona" }, sound: "default" } });
  });
  it("signs an ES256 provider token that verifies", async () => {
    const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
    const der = new Uint8Array((await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer);
    const pem = `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...der))}\n-----END PRIVATE KEY-----\n`;
    const jwt = await providerToken(pem, "ABCDE12345", "Z5ZEL8HREW", 1_796_170_000_000);
    const [h, c, s] = jwt.split(".");
    expect(JSON.parse(new TextDecoder().decode(b64urlDecode(h!)!))).toEqual({ alg: "ES256", kid: "ABCDE12345" });
    expect(JSON.parse(new TextDecoder().decode(b64urlDecode(c!)!))).toEqual({ iss: "Z5ZEL8HREW", iat: 1_796_170_000 });
    const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, pair.publicKey, b64urlDecode(s!)!, utf8(`${h}.${c}`));
    expect(ok).toBe(true);
  });
});

describe("OAuth refresh requests (same as relay/src/oauth.rs)", () => {
  it("builds Microsoft and Google requests", () => {
    const ms = refreshRequest({ kind: "microsoft", tenant: "common" }, "abc", "r t");
    expect(ms.url).toBe("https://login.microsoftonline.com/common/oauth2/v2.0/token");
    expect(ms.body.startsWith("client_id=abc&grant_type=refresh_token&refresh_token=r%20t&scope=")).toBe(true);
    const g = refreshRequest({ kind: "google" }, "1-x.apps.googleusercontent.com", "1//r");
    expect(g.url).toBe("https://oauth2.googleapis.com/token");
    expect(g.body).toBe("client_id=1-x.apps.googleusercontent.com&grant_type=refresh_token&refresh_token=1%2F%2Fr");
    expect(() => refreshRequest({ kind: "microsoft", tenant: "a/../b" }, "abc", "r")).toThrow();
  });
});
