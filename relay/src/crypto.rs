//! Cryptography shared with the app (docs/relay-protocol.md §1–§3) plus the
//! at-rest encryption of account secrets with the server master key.

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Nonce, XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

type HmacSha256 = Hmac<Sha256>;

pub const KEY_LEN: usize = 32;
const SEAL_INFO: &[u8] = b"gato-seal-v1";
const SEAL_AAD_PREFIX: &str = "gato-seal-v1:";
const MASTER_AAD_PREFIX: &str = "gato-master-v1:";
const SEAL_NONCE_LEN: usize = 12;
const TAG_LEN: usize = 16;

#[derive(Debug)]
pub struct CryptoError(pub &'static str);

impl std::fmt::Display for CryptoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.0)
    }
}
impl std::error::Error for CryptoError {}

/// 32 random bytes.
pub fn random_key() -> [u8; KEY_LEN] {
    let mut k = [0u8; KEY_LEN];
    getrandom::getrandom(&mut k).expect("OS RNG unavailable");
    k
}

pub fn encode_key(key: &[u8; KEY_LEN]) -> String {
    URL_SAFE_NO_PAD.encode(key)
}

/// Parses a key file: base64url without padding (43 chars, protocol §1), or
/// exactly 32 raw bytes. Surrounding whitespace is ignored for the text form.
pub fn decode_key_file(bytes: &[u8]) -> Result<[u8; KEY_LEN], CryptoError> {
    let text = std::str::from_utf8(bytes).ok().map(str::trim);
    if let Some(t) = text
        && let Ok(v) = URL_SAFE_NO_PAD.decode(t)
        && v.len() == KEY_LEN
    {
        let mut k = [0u8; KEY_LEN];
        k.copy_from_slice(&v);
        return Ok(k);
    }
    if bytes.len() == KEY_LEN {
        let mut k = [0u8; KEY_LEN];
        k.copy_from_slice(bytes);
        return Ok(k);
    }
    Err(CryptoError("key file must hold 32 bytes as base64url (43 chars)"))
}

pub fn sha256_hex(data: &[u8]) -> String {
    hex::encode(Sha256::digest(data))
}

/// `ts + "\n" + METHOD + "\n" + path + "\n" + hex(sha256(body))`
pub fn signing_message(ts: &str, method: &str, path: &str, body: &[u8]) -> String {
    format!("{ts}\n{}\n{path}\n{}", method.to_ascii_uppercase(), sha256_hex(body))
}

fn hmac_raw(psk: &[u8; KEY_LEN], msg: &[u8]) -> [u8; 32] {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(psk).expect("HMAC accepts any key length");
    mac.update(msg);
    mac.finalize().into_bytes().into()
}

/// Lowercase hex HMAC-SHA256 signature of a request (protocol §2).
pub fn sign_request(psk: &[u8; KEY_LEN], ts: &str, method: &str, path: &str, body: &[u8]) -> String {
    hex::encode(hmac_raw(psk, signing_message(ts, method, path, body).as_bytes()))
}

/// Constant-time check of a hex signature. Malformed hex is just a mismatch.
pub fn verify_request(
    psk: &[u8; KEY_LEN],
    ts: &str,
    method: &str,
    path: &str,
    body: &[u8],
    signature_hex: &str,
) -> bool {
    let expected = hmac_raw(psk, signing_message(ts, method, path, body).as_bytes());
    let Ok(given) = hex::decode(signature_hex) else {
        return false;
    };
    given.len() == expected.len() && bool::from(expected.ct_eq(&given[..]))
}

/// HKDF-SHA256(ikm = PSK, salt = empty, info = "gato-seal-v1", L = 32).
pub fn seal_key(psk: &[u8; KEY_LEN]) -> [u8; KEY_LEN] {
    let hk = Hkdf::<Sha256>::new(None, psk);
    let mut out = [0u8; KEY_LEN];
    hk.expand(SEAL_INFO, &mut out).expect("32 is a valid HKDF length");
    out
}

pub fn seal_aad(account_id: &str) -> String {
    format!("{SEAL_AAD_PREFIX}{account_id}")
}

/// Seal with an explicit nonce. Only tests (and `seal`) should call this.
pub fn seal_with_nonce(
    psk: &[u8; KEY_LEN],
    account_id: &str,
    nonce: &[u8; SEAL_NONCE_LEN],
    plaintext: &[u8],
) -> String {
    let cipher = ChaCha20Poly1305::new((&seal_key(psk)).into());
    let aad = seal_aad(account_id);
    let ct = cipher
        .encrypt(
            Nonce::from_slice(nonce),
            Payload {
                msg: plaintext,
                aad: aad.as_bytes(),
            },
        )
        .expect("ChaCha20-Poly1305 encryption cannot fail");
    let mut combined = Vec::with_capacity(SEAL_NONCE_LEN + ct.len());
    combined.extend_from_slice(nonce);
    combined.extend_from_slice(&ct);
    STANDARD.encode(combined)
}

/// What the app does: `ChaChaPoly.seal(...).combined`, base64 standard.
pub fn seal(psk: &[u8; KEY_LEN], account_id: &str, plaintext: &[u8]) -> String {
    let mut nonce = [0u8; SEAL_NONCE_LEN];
    getrandom::getrandom(&mut nonce).expect("OS RNG unavailable");
    seal_with_nonce(psk, account_id, &nonce, plaintext)
}

/// Opens a seal from the app. Fails on bad base64, wrong PSK, wrong account
/// (AAD) or any tampering.
pub fn unseal(psk: &[u8; KEY_LEN], account_id: &str, sealed_b64: &str) -> Result<Vec<u8>, CryptoError> {
    let combined = STANDARD
        .decode(sealed_b64.trim())
        .map_err(|_| CryptoError("seal is not valid base64"))?;
    if combined.len() < SEAL_NONCE_LEN + TAG_LEN {
        return Err(CryptoError("seal too short"));
    }
    let (nonce, ct) = combined.split_at(SEAL_NONCE_LEN);
    let cipher = ChaCha20Poly1305::new((&seal_key(psk)).into());
    let aad = seal_aad(account_id);
    cipher
        .decrypt(
            Nonce::from_slice(nonce),
            Payload {
                msg: ct,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| CryptoError("seal does not open"))
}

/// At-rest encryption with the master key (XChaCha20-Poly1305, 24-byte random
/// nonce, AAD bound to the account id). Returns (ciphertext||tag, nonce).
pub fn master_encrypt(master: &[u8; KEY_LEN], account_id: &str, plaintext: &[u8]) -> (Vec<u8>, Vec<u8>) {
    let mut nonce = [0u8; 24];
    getrandom::getrandom(&mut nonce).expect("OS RNG unavailable");
    let cipher = XChaCha20Poly1305::new(master.into());
    let aad = format!("{MASTER_AAD_PREFIX}{account_id}");
    let ct = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: plaintext,
                aad: aad.as_bytes(),
            },
        )
        .expect("XChaCha20-Poly1305 encryption cannot fail");
    (ct, nonce.to_vec())
}

pub fn master_decrypt(
    master: &[u8; KEY_LEN],
    account_id: &str,
    ciphertext: &[u8],
    nonce: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if nonce.len() != 24 {
        return Err(CryptoError("bad nonce length"));
    }
    let cipher = XChaCha20Poly1305::new(master.into());
    let aad = format!("{MASTER_AAD_PREFIX}{account_id}");
    cipher
        .decrypt(
            XNonce::from_slice(nonce),
            Payload {
                msg: ciphertext,
                aad: aad.as_bytes(),
            },
        )
        .map_err(|_| CryptoError("stored secret does not decrypt (wrong master key?)"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn psk() -> [u8; 32] {
        let mut k = [0u8; 32];
        for (i, b) in k.iter_mut().enumerate() {
            *b = i as u8;
        }
        k
    }

    #[test]
    fn key_file_formats() {
        let k = psk();
        assert_eq!(encode_key(&k), "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8");
        assert_eq!(
            decode_key_file(b"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8\n").unwrap(),
            k
        );
        assert_eq!(decode_key_file(&k).unwrap(), k);
        assert!(decode_key_file(b"short").is_err());
    }

    #[test]
    fn verify_rejects_garbage() {
        let k = psk();
        let sig = sign_request(&k, "1", "GET", "/v1/status", b"");
        assert!(verify_request(&k, "1", "GET", "/v1/status", b"", &sig));
        assert!(!verify_request(&k, "1", "GET", "/v1/status", b"", "zz"));
        assert!(!verify_request(&k, "1", "GET", "/v1/status", b"", &sig[..10]));
        assert!(!verify_request(&k, "2", "GET", "/v1/status", b"", &sig));
    }
}
