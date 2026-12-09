export interface Env {
  DB: D1Database;
  /** base64url, 32 bytes: the PSK the app was paired with. */
  PSK: string;
  /** base64url, 32 bytes: encrypts account secrets at rest. */
  MASTER_KEY: string;
  /** APNs auth key (.p8, PEM). */
  APNS_KEY_P8: string;
  APNS_KEY_ID: string;
  APNS_TEAM_ID: string;
  /** Bundle id used as apns-topic when a device registered none. */
  APNS_TOPIC: string;
}

/** Secrets without which nothing works (the APNs ones only disable pushes). */
export function missingSecrets(env: Env): string[] {
  return (["PSK", "MASTER_KEY"] as const).filter((name) => !env[name]);
}

export const VERSION = "0.1.0";
export const MAILBOX = "INBOX";
