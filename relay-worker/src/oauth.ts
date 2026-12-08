// Refresh-token flows for Microsoft (Outlook) and Google (Gmail). Public clients, no secret.
// Same requests as relay/src/oauth.rs.
export const OUTLOOK_SCOPE = "https://outlook.office.com/IMAP.AccessAsUser.All offline_access";
export const GOOGLE_TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token";

export type Provider = { kind: "microsoft"; tenant: string } | { kind: "google" };

export class OAuthError extends Error {
  /** rejected: the user must sign in again in the app. Otherwise retry later. */
  constructor(message: string, readonly rejected: boolean) {
    super(message);
  }
}

export interface AccessToken {
  token: string;
  expiresAt: number; // Unix ms
  /** Set when the provider rotated the refresh token. */
  newRefreshToken: string | null;
}

export const validTenant = (t: string) => t.length > 0 && t.length <= 128 && /^[A-Za-z0-9.-]+$/.test(t);
export const validClientId = (id: string) => id.length > 0 && id.length <= 200 && /^[A-Za-z0-9._-]+$/.test(id);

const form = (pairs: [string, string][]) =>
  pairs.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join("&");

export function refreshRequest(provider: Provider, clientId: string, refreshToken: string): { url: string; body: string } {
  if (provider.kind === "microsoft") {
    if (!validTenant(provider.tenant)) throw new OAuthError("invalid tenant", true);
    return {
      url: `https://login.microsoftonline.com/${provider.tenant}/oauth2/v2.0/token`,
      body: form([["client_id", clientId], ["grant_type", "refresh_token"], ["refresh_token", refreshToken], ["scope", OUTLOOK_SCOPE]]),
    };
  }
  // Google keeps the scopes granted at consent; it takes no scope here.
  return {
    url: GOOGLE_TOKEN_ENDPOINT,
    body: form([["client_id", clientId], ["grant_type", "refresh_token"], ["refresh_token", refreshToken]]),
  };
}

export async function refresh(provider: Provider, clientId: string, refreshToken: string, now = Date.now()): Promise<AccessToken> {
  const { url, body } = refreshRequest(provider, clientId, refreshToken);
  const name = provider.kind === "google" ? "google" : "outlook";
  let resp: Response;
  try {
    resp = await fetch(url, { method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body });
  } catch {
    throw new OAuthError(`${name} token endpoint unreachable`, false);
  }
  const data = (await resp.json().catch(() => ({}))) as Record<string, unknown>;
  if (resp.ok && typeof data.access_token === "string") {
    const secs = Math.max(60, typeof data.expires_in === "number" ? data.expires_in : 3600);
    const rotated = typeof data.refresh_token === "string" && data.refresh_token && data.refresh_token !== refreshToken
      ? data.refresh_token : null;
    return { token: data.access_token, expiresAt: now + secs * 1000, newRefreshToken: rotated };
  }
  const code = typeof data.error === "string" ? data.error : "";
  if (resp.status >= 400 && resp.status < 500 &&
      ["invalid_grant", "invalid_client", "unauthorized_client", "interaction_required"].includes(code)) {
    throw new OAuthError(`${name}: ${code}`, true);
  }
  throw new OAuthError(`${name} token endpoint ${resp.status}`, false);
}
