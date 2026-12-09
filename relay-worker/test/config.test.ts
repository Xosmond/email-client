// A Worker deployed without its secrets must say which one is missing instead of a bare 500.
import { describe, expect, it, vi } from "vitest";
import { handle } from "../src/api";
import type { Env } from "../src/env";
import { runScheduled } from "../src/poll";

const env = { APNS_TEAM_ID: "T", APNS_TOPIC: "dev.example" } as unknown as Env;
const ctx = { waitUntil() {}, passThroughOnException() {} } as unknown as ExecutionContext;
const connect = () => {
  throw new Error("no sockets in this test");
};

describe("missing secrets", () => {
  it("names them on API calls", async () => {
    const log = vi.spyOn(console, "error").mockImplementation(() => {});
    const res = await handle(new Request("https://relay.test/v1/status"), env, ctx, connect);
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: "misconfigured", message: "secret not set: PSK, MASTER_KEY" });
    log.mockRestore();
  });

  it("keeps /healthz and unknown routes as they were", async () => {
    expect(await (await handle(new Request("https://relay.test/healthz"), env, ctx, connect)).text()).toBe("ok");
    expect((await handle(new Request("https://relay.test/nope"), env, ctx, connect)).status).toBe(404);
  });

  it("skips the minute check without touching D1", async () => {
    const log = vi.spyOn(console, "error").mockImplementation(() => {});
    await expect(runScheduled(env, connect)).resolves.toBeUndefined();
    expect(log).toHaveBeenCalledWith(JSON.stringify({ event: "secrets missing", missing: ["PSK", "MASTER_KEY"] }));
    log.mockRestore();
  });
});
