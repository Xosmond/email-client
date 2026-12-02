//! Test vectors from docs/relay-protocol.md §4 (computed with CryptoKit).

use gato_relay::crypto::*;

fn psk() -> [u8; 32] {
    let v = hex::decode("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f").unwrap();
    v.try_into().unwrap()
}

const ACCOUNT: &str = "7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d";

#[test]
fn psk_base64url() {
    assert_eq!(encode_key(&psk()), "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8");
    assert_eq!(
        decode_key_file(b"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8").unwrap(),
        psk()
    );
}

#[test]
fn hmac_vector_1() {
    let body = br#"{"kind":"gmail","label":"Personal"}"#;
    assert_eq!(
        sha256_hex(body),
        "881f4b60a9c21bd38cfccec8ae94b74bd3e077add098fa7aa52b06dfebe03167"
    );
    let path = format!("/v1/accounts/{ACCOUNT}");
    let sig = sign_request(&psk(), "1796170000", "PUT", &path, body);
    assert_eq!(sig, "2b1d6b23bbebc186770a284216391053c93144ec896ba0ac7fb69ee186064b83");
    assert!(verify_request(&psk(), "1796170000", "PUT", &path, body, &sig));
    assert!(!verify_request(&psk(), "1796170000", "PUT", &path, b"{}", &sig));
    assert!(!verify_request(&psk(), "1796170001", "PUT", &path, body, &sig));
}

#[test]
fn hmac_vector_2_empty_body() {
    assert_eq!(
        sha256_hex(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    let sig = sign_request(&psk(), "1796170000", "GET", "/v1/status", b"");
    assert_eq!(sig, "ccb6bd895832dbdd550244c70accf260e8b5a5f8520641317e03bc1c7abb10ef");
    assert!(verify_request(&psk(), "1796170000", "GET", "/v1/status", b"", &sig));
    assert!(!verify_request(&psk(), "1796170000", "POST", "/v1/status", b"", &sig));
}

#[test]
fn seal_vector() {
    assert_eq!(
        hex::encode(seal_key(&psk())),
        "5c8343d1f47e1f0f9bc40fbc96a34f1efc04e1d5b430186c96e9d440c6593f6a"
    );
    assert_eq!(seal_aad(ACCOUNT), "gato-seal-v1:7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d");
    let nonce: [u8; 12] = hex::decode("000102030405060708090a0b").unwrap().try_into().unwrap();
    let sealed = seal_with_nonce(&psk(), ACCOUNT, &nonce, b"abcd efgh ijkl mnop");
    assert_eq!(
        sealed,
        "AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs="
    );
    assert_eq!(unseal(&psk(), ACCOUNT, &sealed).unwrap(), b"abcd efgh ijkl mnop");
}

#[test]
fn seal_with_wrong_aad_is_rejected() {
    let sealed = "AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=";
    assert!(unseal(&psk(), "00000000-0000-4000-8000-000000000000", sealed).is_err());
    let mut other_psk = psk();
    other_psk[0] ^= 1;
    assert!(unseal(&other_psk, ACCOUNT, sealed).is_err());
    // Tampered ciphertext
    let mut raw = base64_decode(sealed);
    raw[14] ^= 0x80;
    assert!(unseal(&psk(), ACCOUNT, &base64_encode(&raw)).is_err());
    assert!(unseal(&psk(), ACCOUNT, "not base64!").is_err());
    assert!(unseal(&psk(), ACCOUNT, "AAEC").is_err());
}

#[test]
fn random_seal_roundtrip() {
    let a = seal(&psk(), ACCOUNT, b"app password");
    let b = seal(&psk(), ACCOUNT, b"app password");
    assert_ne!(a, b, "fresh nonce every time");
    assert_eq!(unseal(&psk(), ACCOUNT, &a).unwrap(), b"app password");
}

#[test]
fn master_key_roundtrip() {
    let master = random_key();
    let (ct, nonce) = master_encrypt(&master, ACCOUNT, b"refresh-token-123");
    assert_eq!(nonce.len(), 24);
    assert_eq!(ct.len(), "refresh-token-123".len() + 16);
    assert_eq!(
        master_decrypt(&master, ACCOUNT, &ct, &nonce).unwrap(),
        b"refresh-token-123"
    );
    // Bound to the account and the key.
    assert!(master_decrypt(&master, "00000000-0000-4000-8000-000000000000", &ct, &nonce).is_err());
    assert!(master_decrypt(&random_key(), ACCOUNT, &ct, &nonce).is_err());
    let mut bad = ct.clone();
    bad[0] ^= 1;
    assert!(master_decrypt(&master, ACCOUNT, &bad, &nonce).is_err());
}

fn base64_decode(s: &str) -> Vec<u8> {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.decode(s).unwrap()
}
fn base64_encode(b: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(b)
}
