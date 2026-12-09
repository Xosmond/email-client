// A minimal IMAP4rev1 client: just enough for "is there new mail in INBOX, and from whom".
// It speaks over any byte stream pair, so the Worker plugs in cloudflare:sockets and the
// tests plug in a Node TLS socket (against the local Dovecot).
import { decodeHeader } from "./mime";
import { concat, latin1, utf8, utf8Decode, withTimeout } from "./util";

export interface Transport {
  readable: ReadableStream<Uint8Array>;
  writable: WritableStream<Uint8Array>;
  close(): Promise<void> | void;
}

export type Value = string | Uint8Array | null | Value[];

export class ImapError extends Error {
  constructor(message: string, readonly kind: "auth" | "no" | "protocol" | "network") {
    super(message);
  }
}

export interface MailboxInfo {
  uidValidity: number;
  uidNext: number | null;
  exists: number;
}

export interface NewMessage {
  uid: number;
  seen: boolean;
  fromAddr: string;
  sender: string;
  subject: string;
}

interface Tagged {
  status: "OK" | "NO" | "BAD";
  text: string;
  untagged: Uint8Array[];
}

const CRLF = utf8("\r\n");

export class ImapClient {
  private reader: ReadableStreamDefaultReader<Uint8Array>;
  private writer: WritableStreamDefaultWriter<Uint8Array>;
  private buf: Uint8Array = new Uint8Array(0);
  private tag = 0;
  capabilities = new Set<string>();

  constructor(private transport: Transport, private ioTimeoutMs = 20_000) {
    this.reader = transport.readable.getReader();
    this.writer = transport.writable.getWriter();
  }

  // ---- reading

  private async fill(): Promise<void> {
    const { value, done } = await withTimeout(this.reader.read(), this.ioTimeoutMs, "imap read");
    if (done || !value) throw new ImapError("connection closed by server", "network");
    this.buf = this.buf.length ? concat([this.buf, value]) : value;
  }

  private async readLine(): Promise<Uint8Array> {
    for (;;) {
      const i = this.buf.indexOf(0x0a);
      if (i >= 0) {
        const line = this.buf.subarray(0, i + 1);
        this.buf = this.buf.subarray(i + 1);
        return line;
      }
      if (this.buf.length > 1_000_000) throw new ImapError("line too long", "protocol");
      await this.fill();
    }
  }

  private async readBytes(n: number): Promise<Uint8Array> {
    while (this.buf.length < n) await this.fill();
    const out = this.buf.subarray(0, n);
    this.buf = this.buf.subarray(n);
    return out;
  }

  /** One whole response, literals included, exactly as on the wire. */
  async readResponse(): Promise<Uint8Array> {
    const parts: Uint8Array[] = [];
    for (;;) {
      const line = await this.readLine();
      parts.push(line);
      const m = /\{(\d+)\+?\}\r?\n$/.exec(latin1(line.subarray(Math.max(0, line.length - 24))));
      if (!m) break;
      const n = Number(m[1]);
      if (n > 5_000_000) throw new ImapError("literal too large", "protocol");
      parts.push(await this.readBytes(n));
    }
    return concat(parts);
  }

  // ---- writing

  private async write(s: string | Uint8Array): Promise<void> {
    await withTimeout(this.writer.write(typeof s === "string" ? utf8(s) : s), this.ioTimeoutMs, "imap write");
  }

  /**
   * Sends a command. Each part is raw text or a literal (sent as {n} + bytes after the
   * server's "+" continuation). Returns the tagged status and the untagged responses.
   */
  async command(parts: (string | { literal: Uint8Array })[], onContinuation?: (text: string) => Uint8Array | null): Promise<Tagged> {
    const tag = `A${++this.tag}`;
    let pending: Uint8Array[] = [utf8(`${tag} `)];
    const untagged: Uint8Array[] = [];
    for (const p of parts) {
      if (typeof p === "string") {
        pending.push(utf8(p));
        continue;
      }
      pending.push(utf8(`{${p.literal.length}}\r\n`));
      await this.write(concat(pending));
      pending = [];
      for (;;) {
        const r = await this.readResponse();
        if (r[0] === 0x2b) break; // "+"
        if (latin1(r.subarray(0, tag.length + 1)) === `${tag} `) {
          throw new ImapError(`literal refused: ${latin1(r).trim()}`, "protocol");
        }
        untagged.push(r);
      }
      pending.push(p.literal);
    }
    pending.push(CRLF);
    await this.write(concat(pending));
    for (;;) {
      const r = await this.readResponse();
      if (r[0] === 0x2b) {
        const reply = onContinuation?.(latin1(r).slice(1).trim()) ?? new Uint8Array(0);
        await this.write(concat([reply, CRLF]));
        continue;
      }
      const head = latin1(r.subarray(0, Math.min(r.length, 512)));
      if (head.startsWith(`${tag} `)) {
        const m = /^\S+ (OK|NO|BAD)\b ?(.*)/i.exec(head.trimEnd());
        const status = (m?.[1]?.toUpperCase() ?? "BAD") as Tagged["status"];
        return { status, text: m?.[2] ?? head.trim(), untagged };
      }
      untagged.push(r);
    }
  }

  // ---- session

  async greeting(): Promise<void> {
    const g = latin1(await this.readResponse());
    if (/^\* BYE/i.test(g)) throw new ImapError(`server said BYE: ${g.trim()}`, "network");
    if (!/^\* (OK|PREAUTH)/i.test(g)) throw new ImapError(`unexpected greeting: ${g.trim().slice(0, 80)}`, "protocol");
    this.readCapabilityCode(g);
  }

  private readCapabilityCode(text: string): void {
    const m = /\[CAPABILITY ([^\]]*)\]/i.exec(text);
    if (m?.[1]) this.capabilities = new Set(m[1].toUpperCase().split(/\s+/));
  }

  async capability(): Promise<void> {
    const r = await this.command(["CAPABILITY"]);
    for (const u of r.untagged) {
      const t = latin1(u).trim();
      if (/^\* CAPABILITY /i.test(t)) this.capabilities = new Set(t.slice(13).toUpperCase().split(/\s+/));
    }
  }

  async login(username: string, password: string): Promise<void> {
    const r = await this.command(["LOGIN ", ...astring(username), " ", ...astring(password)]);
    if (r.status !== "OK") throw new ImapError(`login failed: ${r.text}`.slice(0, 200), "auth");
    this.readCapabilityCode(r.text);
  }

  /** SASL XOAUTH2, with the initial response inline when the server allows it (RFC 4959). */
  async authenticateXOAuth2(username: string, accessToken: string): Promise<void> {
    if (this.capabilities.size === 0) await this.capability();
    const blob = btoa(`user=${username}\x01auth=Bearer ${accessToken}\x01\x01`);
    const sasl = this.capabilities.has("SASL-IR");
    let sent = sasl;
    const r = await this.command([sasl ? `AUTHENTICATE XOAUTH2 ${blob}` : "AUTHENTICATE XOAUTH2"], () => {
      if (!sent) {
        sent = true;
        return utf8(blob);
      }
      return new Uint8Array(0); // the server sent its error JSON: answer empty, it then says NO
    });
    if (r.status !== "OK") throw new ImapError(`XOAUTH2 failed: ${r.text}`.slice(0, 200), "auth");
    this.readCapabilityCode(r.text);
  }

  /** EXAMINE (read-only: never changes flags). */
  async examine(mailbox: string): Promise<MailboxInfo> {
    const r = await this.command(["EXAMINE ", ...astring(mailbox)]);
    if (r.status !== "OK") throw new ImapError(`EXAMINE failed: ${r.text}`.slice(0, 200), "no");
    const info: MailboxInfo = { uidValidity: 0, uidNext: null, exists: 0 };
    for (const u of r.untagged) {
      const t = latin1(u);
      let m = /\[UIDVALIDITY (\d+)\]/i.exec(t);
      if (m) info.uidValidity = Number(m[1]);
      m = /\[UIDNEXT (\d+)\]/i.exec(t);
      if (m) info.uidNext = Number(m[1]);
      m = /^\* (\d+) EXISTS/i.exec(t);
      if (m) info.exists = Number(m[1]);
    }
    return info;
  }

  /**
   * Unread messages in a mailbox, from STATUS (UNSEEN): one command, no SELECT. Sent before
   * EXAMINE (RFC 3501 advises against STATUS on the selected mailbox). Null when refused.
   */
  async unseen(mailbox: string): Promise<number | null> {
    const r = await this.command(["STATUS ", ...astring(mailbox), " (UNSEEN)"]);
    if (r.status !== "OK") return null;
    for (const u of r.untagged) {
      const m = /^\* STATUS .*\bUNSEEN (\d+)/i.exec(latin1(u).trimEnd());
      if (m) return Number(m[1]);
    }
    return null;
  }

  /** Highest UID in the selected mailbox (0 when empty): for servers without UIDNEXT. */
  async highestUid(): Promise<number> {
    const r = await this.command(["UID FETCH * (UID)"]);
    let max = 0;
    for (const u of r.untagged) for (const f of parseFetch(u)) max = Math.max(max, f.uid ?? 0);
    return max;
  }

  /** Messages with UID > lastUid: flags and envelope only, never bodies. */
  async fetchNewSince(lastUid: number, withEnvelope = true): Promise<NewMessage[]> {
    const items = withEnvelope ? "(UID FLAGS ENVELOPE)" : "(UID FLAGS)";
    const r = await this.command([`UID FETCH ${lastUid + 1}:* ${items}`]);
    if (r.status !== "OK") return [];
    const out: NewMessage[] = [];
    for (const u of r.untagged) {
      for (const f of parseFetch(u)) {
        if (f.uid === undefined || f.uid <= lastUid) continue; // "n:*" also returns the last one
        out.push(toNewMessage(f.uid, f.flags, f.envelope));
      }
    }
    return out.sort((a, b) => a.uid - b.uid);
  }

  async logout(): Promise<void> {
    try {
      await withTimeout(this.command(["LOGOUT"]), 3000, "logout");
    } catch {
      // closing anyway
    }
  }

  async close(): Promise<void> {
    try {
      this.reader.releaseLock();
      this.writer.releaseLock();
    } catch {
      // already released
    }
    await this.transport.close();
  }
}

/** An IMAP astring: quoted when it can be, a literal when it holds 8-bit or line breaks. */
export function astring(s: string): (string | { literal: Uint8Array })[] {
  if (/^[\x20-\x7e]*$/.test(s)) return [`"${s.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`];
  return [{ literal: utf8(s) }];
}

// ---- response parsing

/** Parses IMAP data (atoms, numbers, quoted strings, literals, NIL, lists) from raw bytes. */
export function parseValues(b: Uint8Array, start = 0): { values: Value[]; end: number } {
  let i = start;
  const isAtomChar = (c: number) => c > 0x20 && c !== 0x28 && c !== 0x29 && c !== 0x7b && c !== 0x22 && c !== 0x7f;
  const parseList = (): Value[] => {
    const out: Value[] = [];
    for (;;) {
      while (i < b.length && (b[i] === 0x20 || b[i] === 0x0d || b[i] === 0x0a)) i++;
      if (i >= b.length) return out;
      const c = b[i] as number;
      if (c === 0x29) { i++; return out; } // ")"
      if (c === 0x28) { i++; out.push(parseList()); continue; }
      if (c === 0x22) { // quoted string
        i++;
        const bytes: number[] = [];
        while (i < b.length && b[i] !== 0x22) {
          if (b[i] === 0x5c && i + 1 < b.length) i++; // backslash escape
          bytes.push(b[i] as number);
          i++;
        }
        i++;
        out.push(new Uint8Array(bytes));
        continue;
      }
      if (c === 0x7b) { // {n}\r\n literal
        const close = b.indexOf(0x7d, i);
        const n = Number(latin1(b.subarray(i + 1, close)).replace("+", ""));
        let j = close + 1;
        if (b[j] === 0x0d) j++;
        if (b[j] === 0x0a) j++;
        out.push(b.subarray(j, j + n));
        i = j + n;
        continue;
      }
      const s = i;
      // Atoms may carry [section] parts (BODY[HEADER]): keep brackets inside the atom.
      let depth = 0;
      while (i < b.length && (isAtomChar(b[i] as number) || (depth > 0 && b[i] === 0x20))) {
        if (b[i] === 0x5b) depth++;
        if (b[i] === 0x5d) depth--;
        i++;
      }
      const atom = latin1(b.subarray(s, i));
      out.push(atom.toUpperCase() === "NIL" ? null : atom);
      if (i === s) i++; // never loop on an unexpected byte
    }
  };
  const values = parseList();
  return { values, end: i };
}

interface FetchItem {
  uid?: number;
  flags: string[];
  envelope: Value[] | null;
}

/** "* 12 FETCH (UID 34 FLAGS (\Seen) ENVELOPE (...))" → items. Ignores other responses. */
export function parseFetch(resp: Uint8Array): FetchItem[] {
  const head = latin1(resp.subarray(0, Math.min(resp.length, 64)));
  const m = /^\* \d+ FETCH \(/i.exec(head);
  if (!m) return [];
  const { values } = parseValues(resp, m[0].length);
  const item: FetchItem = { flags: [], envelope: null };
  for (let k = 0; k + 1 < values.length; k += 2) {
    const key = typeof values[k] === "string" ? (values[k] as string).toUpperCase() : "";
    const v = values[k + 1];
    if (key === "UID" && typeof v === "string") item.uid = Number(v);
    else if (key === "FLAGS" && Array.isArray(v)) item.flags = v.filter((x): x is string => typeof x === "string");
    else if (key === "ENVELOPE" && Array.isArray(v)) item.envelope = v;
  }
  return [item];
}

const text = (v: Value | undefined): string => (v instanceof Uint8Array ? utf8Decode(v) : typeof v === "string" ? v : "");
const raw = (v: Value | undefined): Uint8Array => (v instanceof Uint8Array ? v : typeof v === "string" ? utf8(v) : new Uint8Array(0));

function toNewMessage(uid: number, flags: string[], env: Value[] | null): NewMessage {
  const seen = flags.some((f) => f.toLowerCase() === "\\seen");
  // ENVELOPE: (date subject from sender reply-to to cc bcc in-reply-to message-id)
  const subject = env ? decodeHeader(raw(env[1])) : "";
  const fromList = env && Array.isArray(env[2]) ? env[2] : [];
  const first = Array.isArray(fromList[0]) ? fromList[0] : [];
  // address: (name adl mailbox host)
  const mailbox = text(first[2]);
  const host = text(first[3]);
  const fromAddr = host ? `${mailbox}@${host}` : mailbox;
  const name = decodeHeader(raw(first[0]));
  return { uid, seen, fromAddr, sender: name.trim() ? name : fromAddr, subject };
}
