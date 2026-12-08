// RFC 2047 encoded words in subjects and display names ("=?utf-8?Q?Ana_P=C3=A9rez?=").
import { latin1, utf8Decode } from "./util";

function decodeCharset(bytes: Uint8Array, charset: string): string {
  const cs = charset.toLowerCase().split("*")[0] ?? "utf-8"; // RFC 2231 language suffix
  if (cs === "utf-8" || cs === "utf8" || cs === "us-ascii") return utf8Decode(bytes);
  try {
    return new TextDecoder(cs).decode(bytes);
  } catch {
    // Runtimes without the full WHATWG encoding table: Latin-1 covers iso-8859-1 and is the
    // usual stand-in for windows-1252.
    if (/^(iso-8859-1|latin1|windows-1252|cp1252)$/.test(cs)) return latin1(bytes);
    return utf8Decode(bytes);
  }
}

function decodeQ(s: string): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < s.length; i++) {
    const c = s[i] as string;
    if (c === "_") out.push(0x20);
    else if (c === "=" && /^[0-9a-fA-F]{2}$/.test(s.slice(i + 1, i + 3))) {
      out.push(parseInt(s.slice(i + 1, i + 3), 16));
      i += 2;
    } else out.push(c.charCodeAt(0) & 0xff);
  }
  return new Uint8Array(out);
}

function decodeB(s: string): Uint8Array | null {
  try {
    return Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

const WORD = /=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?=/g;

/** Decodes a raw header value: encoded words, folded lines, 8-bit UTF-8 or Latin-1 bytes. */
export function decodeHeader(raw: Uint8Array): string {
  if (raw.length === 0) return "";
  // 8-bit headers: UTF-8 when valid, else Latin-1.
  let s: string;
  try {
    s = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(raw);
  } catch {
    s = latin1(raw);
  }
  s = s.replace(/\r?\n[ \t]*/g, " ");
  let out = "";
  let last = 0;
  let prevWasWord = false;
  for (const m of s.matchAll(WORD)) {
    const between = s.slice(last, m.index);
    // Whitespace between two encoded words is not displayed (RFC 2047 §6.2).
    if (!(prevWasWord && /^\s*$/.test(between))) out += between;
    const bytes = m[2]?.toUpperCase() === "B" ? decodeB(m[3] ?? "") : decodeQ(m[3] ?? "");
    out += bytes ? decodeCharset(bytes, m[1] ?? "utf-8") : m[0];
    last = (m.index ?? 0) + m[0].length;
    prevWasWord = true;
  }
  out += s.slice(last);
  return out.trim();
}
