// gato-relay on Cloudflare Workers: the HTTP API plus a cron that checks every mailbox each minute.
import { connect } from "cloudflare:sockets";
import { handle } from "./api";
import type { Env } from "./env";
import type { Transport } from "./imap";
import { runScheduled, type Connect } from "./poll";

/** Implicit TLS (port 993), certificate verified by the runtime. */
const tcpConnect: Connect = async (host, port): Promise<Transport> => {
  const socket = connect({ hostname: host, port }, { secureTransport: "on", allowHalfOpen: false });
  await socket.opened;
  return { readable: socket.readable, writable: socket.writable, close: () => socket.close() };
};

export default {
  fetch(req: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    return handle(req, env, ctx, tcpConnect);
  },
  scheduled(_event: ScheduledController, env: Env, ctx: ExecutionContext): void {
    ctx.waitUntil(runScheduled(env, tcpConnect));
  },
} satisfies ExportedHandler<Env>;
