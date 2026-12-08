//! Refresh-token flows for Microsoft (Outlook) and Google (Gmail), and the
//! XOAUTH2 SASL authenticator. Both are public clients: no client secret.

use serde::Deserialize;
use std::time::{Duration, Instant};

pub const OUTLOOK_SCOPE: &str = "https://outlook.office.com/IMAP.AccessAsUser.All offline_access";
pub const GOOGLE_TOKEN_ENDPOINT: &str = "https://oauth2.googleapis.com/token";

/// Who issued the refresh token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Provider<'a> {
    Microsoft { tenant: &'a str },
    Google,
}

impl Provider<'_> {
    fn name(&self) -> &'static str {
        match self {
            Provider::Microsoft { .. } => "outlook",
            Provider::Google => "google",
        }
    }
}

/// Google client ids look like `123-abc.apps.googleusercontent.com`.
pub fn valid_client_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 200
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_'))
}

/// URL and form body of the refresh request.
pub fn refresh_request(
    provider: Provider<'_>,
    client_id: &str,
    refresh_token: &str,
) -> Result<(String, String), OAuthError> {
    match provider {
        Provider::Microsoft { tenant } => {
            if !valid_tenant(tenant) {
                return Err(OAuthError::Rejected("invalid tenant".into()));
            }
            Ok((
                token_endpoint(tenant),
                form_encode(&[
                    ("client_id", client_id),
                    ("grant_type", "refresh_token"),
                    ("refresh_token", refresh_token),
                    ("scope", OUTLOOK_SCOPE),
                ]),
            ))
        }
        // Google keeps the scopes granted at consent; it takes no scope here.
        Provider::Google => Ok((
            GOOGLE_TOKEN_ENDPOINT.to_string(),
            form_encode(&[
                ("client_id", client_id),
                ("grant_type", "refresh_token"),
                ("refresh_token", refresh_token),
            ]),
        )),
    }
}

#[derive(Debug)]
pub enum OAuthError {
    /// The refresh token was rejected (invalid_grant, consent revoked...). The
    /// user has to sign in again in the app.
    Rejected(String),
    /// Network / 5xx / unparseable answer: retry later.
    Transient(String),
}

#[derive(Debug, Clone)]
pub struct AccessToken {
    pub token: String,
    pub expires_at: Instant,
    /// Set when the provider rotated the refresh token (Microsoft does; Google rarely).
    pub new_refresh_token: Option<String>,
}

#[derive(Deserialize)]
struct TokenResponse {
    access_token: String,
    #[serde(default)]
    expires_in: Option<u64>,
    #[serde(default)]
    refresh_token: Option<String>,
}

#[derive(Deserialize)]
struct ErrorResponse {
    #[serde(default)]
    error: String,
}

/// Tenants are GUIDs, domains or common/organizations/consumers.
pub fn valid_tenant(t: &str) -> bool {
    !t.is_empty() && t.len() <= 128 && t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.')
}

pub fn token_endpoint(tenant: &str) -> String {
    format!("https://login.microsoftonline.com/{tenant}/oauth2/v2.0/token")
}

pub async fn refresh(
    http: &reqwest::Client,
    provider: Provider<'_>,
    client_id: &str,
    refresh_token: &str,
) -> Result<AccessToken, OAuthError> {
    let (url, body) = refresh_request(provider, client_id, refresh_token)?;
    let resp = http
        .post(url)
        .header("content-type", "application/x-www-form-urlencoded")
        .body(body)
        .timeout(Duration::from_secs(30))
        .send()
        .await
        .map_err(|_| OAuthError::Transient("token endpoint unreachable".into()))?;
    let status = resp.status();
    let bytes = resp
        .bytes()
        .await
        .map_err(|_| OAuthError::Transient("token endpoint read failed".into()))?;
    if status.is_success() {
        let t: TokenResponse =
            serde_json::from_slice(&bytes).map_err(|_| OAuthError::Transient("unexpected token response".into()))?;
        let secs = t.expires_in.unwrap_or(3600).max(60);
        return Ok(AccessToken {
            token: t.access_token,
            expires_at: Instant::now() + Duration::from_secs(secs),
            new_refresh_token: t.refresh_token.filter(|r| r != refresh_token && !r.is_empty()),
        });
    }
    let code = serde_json::from_slice::<ErrorResponse>(&bytes)
        .map(|e| e.error)
        .unwrap_or_default();
    if status.is_client_error()
        && matches!(
            code.as_str(),
            "invalid_grant" | "invalid_client" | "unauthorized_client" | "interaction_required"
        )
    {
        Err(OAuthError::Rejected(format!("{}: {code}", provider.name())))
    } else {
        Err(OAuthError::Transient(format!(
            "{} token endpoint {}",
            provider.name(),
            status.as_u16()
        )))
    }
}

fn form_encode(pairs: &[(&str, &str)]) -> String {
    pairs
        .iter()
        .map(|(k, v)| format!("{}={}", pct(k), pct(v)))
        .collect::<Vec<_>>()
        .join("&")
}

/// Percent-encodes everything except RFC 3986 unreserved characters.
pub fn pct(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// SASL XOAUTH2. On failure the server sends a JSON challenge; RFC says the
/// client answers with an empty response, so only the first call carries
/// credentials.
pub struct XOAuth2 {
    pub user: String,
    pub access_token: String,
    pub sent: bool,
}

impl async_imap::Authenticator for XOAuth2 {
    type Response = String;
    fn process(&mut self, _challenge: &[u8]) -> String {
        if self.sent {
            return String::new();
        }
        self.sent = true;
        format!("user={}\x01auth=Bearer {}\x01\x01", self.user, self.access_token)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use async_imap::Authenticator;

    #[test]
    fn xoauth2_string() {
        let mut a = XOAuth2 {
            user: "yo@outlook.com".into(),
            access_token: "tok".into(),
            sent: false,
        };
        assert_eq!(a.process(b""), "user=yo@outlook.com\x01auth=Bearer tok\x01\x01");
        assert_eq!(a.process(b"{\"status\":\"401\"}"), "");
    }

    #[test]
    fn tenants() {
        assert!(valid_tenant("common"));
        assert!(valid_tenant("contoso.onmicrosoft.com"));
        assert!(valid_tenant("9188040d-6c67-4c5b-b112-36a304b66dad"));
        assert!(!valid_tenant("common/../x"));
        assert!(!valid_tenant(""));
    }

    #[test]
    fn refresh_requests() {
        let (url, body) = refresh_request(Provider::Microsoft { tenant: "common" }, "abc", "r t").unwrap();
        assert_eq!(url, "https://login.microsoftonline.com/common/oauth2/v2.0/token");
        assert!(body.starts_with("client_id=abc&grant_type=refresh_token&refresh_token=r%20t&scope="));
        let (url, body) = refresh_request(Provider::Google, "1-x.apps.googleusercontent.com", "1//r").unwrap();
        assert_eq!(url, GOOGLE_TOKEN_ENDPOINT);
        assert_eq!(
            body,
            "client_id=1-x.apps.googleusercontent.com&grant_type=refresh_token&refresh_token=1%2F%2Fr"
        );
        assert!(refresh_request(Provider::Microsoft { tenant: "a/../b" }, "abc", "r").is_err());
        assert!(valid_client_id("123-abc.apps.googleusercontent.com"));
        assert!(!valid_client_id("a b"));
    }

    #[test]
    fn form() {
        assert_eq!(
            form_encode(&[("scope", OUTLOOK_SCOPE)]),
            "scope=https%3A%2F%2Foutlook.office.com%2FIMAP.AccessAsUser.All%20offline_access"
        );
    }
}
