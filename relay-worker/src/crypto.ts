// Protocol §2 (request signature) and §3 (sealing), plus the at-rest encryption of
// account secrets. Same constructions as relay/src/crypto.rs.
import { chacha20poly1305, xchacha20poly1305 } from "@noble/ciphers/chacha.js";
import { b64decode, b64urlDecode, hex, fromHex, utf8 } from "./util";

const SEAL_INFO = "gato-seal-v1";
const SEAL_AAD_PREFIX = "gato-seal-v1:";
const MASTER_AAD_PREFIX = "gato-master-v1:";

export function decodeKey(b64url: string): Uint8Array {
  const k = b64urlDecode(b64url);
  if (!k || k.length !== 32) throw new Error("key must be 32 bytes as base64url (43 chars)");
  return k;
}

export async function sha256Hex(data: Uint8Array): Promise<string> {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", data)));
}

/** `ts + "\n" + METHOD + "\n" + path + "\n" + hex(sha256(body))` */
export async function signingMessage(ts: string, method: string, path: string, body: Uint8Array): Promise<string> {
  return `${ts}\n${method.toUpperCase()}\n${path}\n${await sha256Hex(body)}`;
}

async function hmac(key: Uint8Array, msg: Uint8Array): Promise<Uint8Array> {
  const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, msg));
}

export async function signRequest(psk: Uint8Array, ts: string, method: string, path: string, body: Uint8Array): Promise<string> {
  return hex(await hmac(psk, utf8(await signingMessage(ts, method, path, body))));
}

function constantTimeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= (a[i] ?? 0) ^ (b[i] ?? 0);
  return d === 0;
}

export async function verifyRequest(
  psk: Uint8Array, ts: string, method: string, path: string, body: Uint8Array, signatureHex: string,
): Promise<boolean> {
  const given = fromHex(signatureHex);
  if (!given) return false;
  const expected = await hmac(psk, utf8(await signingMessage(ts, method, path, body)));
  return constantTimeEqual(expected, given);
}

/** HKDF-SHA256(ikm = PSK, salt = empty, info = "gato-seal-v1", L = 32). */
export async function sealKey(psk: Uint8Array): Promise<Uint8Array> {
  const ikm = await crypto.subtle.importKey("raw", psk, "HKDF", false, ["deriveBits"]);
  const bits = await crypto.subtle.deriveBits(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: utf8(SEAL_INFO) }, ikm, 256);
  return new Uint8Array(bits);
}

/** CryptoKit `ChaChaPoly.SealedBox.combined` (nonce 12 || ct || tag 16), base64. */
export async function sealWithNonce(psk: Uint8Array, accountId: string, nonce: Uint8Array, plaintext: Uint8Array): Promise<string> {
  const ct = chacha20poly1305(await sealKey(psk), nonce, utf8(SEAL_AAD_PREFIX + accountId)).encrypt(plaintext);
  const out = new Uint8Array(nonce.length + ct.length);
  out.set(nonce);
  out.set(ct, nonce.length);
  let s = "";
  for (const x of out) s += String.fromCharCode(x);
  return btoa(s);
}

/** Opens a seal from the app. Null if it does not open for this account. */
export async function unseal(psk: Uint8Array, accountId: string, sealed: string): Promise<Uint8Array | null> {
  const box = b64decode(sealed);
  if (!box || box.length < 12 + 16) return null;
  try {
    return chacha20poly1305(await sealKey(psk), box.subarray(0, 12), utf8(SEAL_AAD_PREFIX + accountId))
      .decrypt(box.subarray(12));
  } catch {
    return null;
  }
}

/** XChaCha20-Poly1305 with the master key, bound to the account id. */
export function masterEncrypt(masterKey: Uint8Array, accountId: string, plaintext: Uint8Array): { ct: Uint8Array; nonce: Uint8Array } {
  const nonce = crypto.getRandomValues(new Uint8Array(24));
  const ct = xchacha20poly1305(masterKey, nonce, utf8(MASTER_AAD_PREFIX + accountId)).encrypt(plaintext);
  return { ct, nonce };
}

export function masterDecrypt(masterKey: Uint8Array, accountId: string, ct: Uint8Array, nonce: Uint8Array): Uint8Array {
  return xchacha20poly1305(masterKey, nonce, utf8(MASTER_AAD_PREFIX + accountId)).decrypt(ct);
}
