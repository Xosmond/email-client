// The shared test vectors of docs/relay-protocol.md §4 (computed with CryptoKit).
import { describe, expect, it } from "vitest";
import { masterDecrypt, masterEncrypt, sealKey, sealWithNonce, signRequest, unseal, verifyRequest } from "../src/crypto";
import { b64urlDecode, fromHex, hex, utf8 } from "../src/util";

const psk = fromHex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")!;
const account = "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d";

describe("protocol vectors", () => {
  it("decodes the PSK from base64url", () => {
    expect(hex(b64urlDecode("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")!)).toBe(hex(psk));
  });

  it("HMAC 1: PUT with a body", async () => {
    const sig = await signRequest(psk, "1796170000", "PUT", `/v1/accounts/${account}`, utf8('{"kind":"gmail","label":"Personal"}'));
    expect(sig).toBe("2b1d6b23bbebc186770a284216391053c93144ec896ba0ac7fb69ee186064b83");
  });

  it("HMAC 2: GET with an empty body", async () => {
    const sig = await signRequest(psk, "1796170000", "GET", "/v1/status", new Uint8Array(0));
    expect(sig).toBe("ccb6bd895832dbdd550244c70accf260e8b5a5f8520641317e03bc1c7abb10ef");
    expect(await verifyRequest(psk, "1796170000", "get", "/v1/status", new Uint8Array(0), sig)).toBe(true);
    expect(await verifyRequest(psk, "1796170001", "GET", "/v1/status", new Uint8Array(0), sig)).toBe(false);
    expect(await verifyRequest(psk, "1796170000", "GET", "/v1/status", new Uint8Array(0), "zz")).toBe(false);
  });

  it("seal key and seal", async () => {
    expect(hex(await sealKey(psk))).toBe("5c8343d1f47e1f0f9bc40fbc96a34f1efc04e1d5b430186c96e9d440c6593f6a");
    const sealed = await sealWithNonce(psk, account, fromHex("000102030405060708090a0b")!, utf8("abcd efgh ijkl mnop"));
    expect(sealed).toBe("AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=");
  });

  it("unseal only opens for its account", async () => {
    const sealed = "AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=";
    expect(new TextDecoder().decode((await unseal(psk, account, sealed))!)).toBe("abcd efgh ijkl mnop");
    expect(await unseal(psk, "00000000-0000-0000-0000-000000000000", sealed)).toBeNull();
    expect(await unseal(psk, account, "not base64!")).toBeNull();
  });

  it("master key encryption is bound to the account", () => {
    const key = crypto.getRandomValues(new Uint8Array(32));
    const { ct, nonce } = masterEncrypt(key, account, utf8("refresh-token"));
    expect(new TextDecoder().decode(masterDecrypt(key, account, ct, nonce))).toBe("refresh-token");
    expect(() => masterDecrypt(key, "other", ct, nonce)).toThrow();
  });
});
