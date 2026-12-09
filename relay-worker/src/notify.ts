// Sends one alert to every registered device and records each attempt.
import { badgePayload, buildPayload, providerToken, sendPush, testPayload, type Alert, type AlertContext, type Preview } from "./apns";
import * as db from "./db";
import type { Env } from "./env";
import { isoNow } from "./util";

const JWT_KEY = "apns_jwt";
const JWT_MAX_AGE_MS = 50 * 60 * 1000;
/** The badge every device was last sent, so an unchanged count is not pushed again. */
export const BADGE_KEY = "badge_sent";

export class Notifier {
  private bearer: string | null = null;

  constructor(private env: Env, private now: () => number = Date.now) {}

  private configured(): boolean {
    return Boolean(this.env.APNS_KEY_P8 && this.env.APNS_KEY_ID && this.env.APNS_TEAM_ID);
  }

  /** Apple rejects provider tokens refreshed too often: reuse one for 50 minutes across runs. */
  private async token(): Promise<string> {
    if (this.bearer) return this.bearer;
    const cached = await db.getMeta(this.env.DB, JWT_KEY);
    if (cached && this.now() - cached.updated_at < JWT_MAX_AGE_MS) return (this.bearer = cached.value);
    const fresh = await providerToken(this.env.APNS_KEY_P8, this.env.APNS_KEY_ID, this.env.APNS_TEAM_ID, this.now());
    await db.setMeta(this.env.DB, JWT_KEY, fresh, this.now());
    return (this.bearer = fresh);
  }

  /**
   * Pushes to every device; returns how many APNs accepted. `record: false` (badge-only pushes)
   * keeps the history to alerts: only failures and unregistered devices are written.
   */
  async send(accountId: string | null, uid: number | null, payloadFor: (p: Preview) => unknown, record = true): Promise<number> {
    const devices = await db.listDevices(this.env.DB);
    if (devices.length === 0) return 0;
    if (!this.configured()) {
      for (const d of devices) await db.insertNotification(this.env.DB, accountId, uid, null, "failed: apns_not_configured", isoNow(this.now()));
      return 0;
    }
    let delivered = 0;
    for (const d of devices) {
      let outcome = await sendPush(await this.token(), d.env, d.apns_token, d.bundle_id || this.env.APNS_TOPIC, payloadFor(d.preview));
      if (outcome.kind === "failed" && outcome.badToken) {
        // Expired or invalid provider token: mint a new one once and retry.
        this.bearer = null;
        await db.deleteMeta(this.env.DB, JWT_KEY);
        outcome = await sendPush(await this.token(), d.env, d.apns_token, d.bundle_id || this.env.APNS_TOPIC, payloadFor(d.preview));
      }
      const at = isoNow(this.now());
      if (outcome.kind === "sent") {
        delivered++;
        if (record) await db.insertNotification(this.env.DB, accountId, uid, outcome.apnsId, "sent", at);
      } else if (outcome.kind === "gone") {
        await db.deleteDevice(this.env.DB, d.apns_token);
        await db.insertNotification(this.env.DB, accountId, uid, null, `device_gone: ${outcome.reason}`, at);
      } else {
        await db.insertNotification(this.env.DB, accountId, uid, null, `failed: ${outcome.reason}`.slice(0, 200), at);
      }
    }
    return delivered;
  }

  notifyAlert(ctx: AlertContext, alert: Alert, badge?: number): Promise<number> {
    return this.send(ctx.accountId, alert.uid, (p) => buildPayload(ctx, alert, p, badge));
  }

  /** Sets the icon's number on every device if it changed since the last push that carried it. */
  async syncBadge(): Promise<boolean> {
    const total = await db.badgeTotal(this.env.DB);
    const last = await db.getMeta(this.env.DB, BADGE_KEY);
    if (last?.value === String(total)) return false;
    if ((await db.listDevices(this.env.DB)).length === 0 || !this.configured()) return false;
    // Nothing accepted (APNs or network down): leave the mark so the next run tries again.
    if ((await this.send(null, null, () => badgePayload(total), false)) === 0) return false;
    await this.badgeSent(total);
    return true;
  }

  /** Remembers the badge every device now shows (after an alert or badge push carrying it). */
  async badgeSent(total: number): Promise<void> {
    await db.setMeta(this.env.DB, BADGE_KEY, String(total), this.now());
  }

  notifyTest(): Promise<number> {
    return this.send(null, null, () => testPayload());
  }
}
