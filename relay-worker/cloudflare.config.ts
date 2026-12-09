// gato-relay on Cloudflare: one Worker (HTTP API + a check every minute) and one D1 database.
// `cf deploy` applies everything here (bindings, vars, cron, domains): change it here, not in the dashboard.
//
// Secrets (never in this file), set once per Worker; see README.md:
//   PSK          base64url, the same PSK the app was paired with (infra/docker/secrets/relay/psk)
//   MASTER_KEY   base64url, 32 bytes; encrypts account secrets at rest
//   APNS_KEY_P8  the .p8 file contents (PEM)
//   APNS_KEY_ID  the 10-character key id of that .p8
import { bindings, defineConfig, triggers } from "cf/config";

export default defineConfig({
	worker: {
		name: "gato-relay",
		compatibilityDate: "2026-11-15",
		entrypoint: "src/index.ts",
		workersDev: true,
		domains: ["mail.moscoso.dev"],
		observability: {
			enabled: true,
		},
		triggers: [
			triggers.scheduled({
				schedule: "* * * * *",
			}),
		],
		env: {
			APNS_TEAM_ID: bindings.text("Z5ZEL8HREW"),
			APNS_TOPIC: bindings.text("dev.moscoso.gato"),
			DB: bindings.d1({
				name: "gato-relay",
				id: "f8f41816-6c2f-4479-96a1-25ad335a2653",
			}),
		},
	},
});
