import { generateKeyPairSync } from "node:crypto";
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vite-plus";
import { Response } from "miniflare";

const key = generateKeyPairSync("ec", { namedCurve: "prime256v1" }).privateKey;
export default defineConfig({
  plugins: [
    cloudflareTest({
      main: "./src/index.ts",
      miniflare: {
        cf: false,
        compatibilityDate: "2026-06-01",
        compatibilityFlags: ["nodejs_compat"],
        ratelimits: { ISSUE_LIMIT: { namespace_id: "879201", simple: { limit: 30, period: 60 } } },
        durableObjects: {
          WATCHES: { className: "Watch", useSQLite: true },
          RELAYS: { className: "Relay", useSQLite: true },
        },
        bindings: {
          CONTACT_ALERTS: "enabled",
          HOSTED_ISSUANCE: "enabled",
          CAFFEINATE_ISSUER_KEY: "ab".repeat(32),
          CAFFEINATE_RELAY_TOKEN: "test".repeat(10),
          APNS_ENVIRONMENT: "sandbox",
          APNS_TOPIC: "local.caffeinate.test",
          APNS_TEAM_ID: "TESTTEST01",
          APNS_KEY_ID: "TESTTEST02",
          APNS_PRIVATE_KEY: key.export({ type: "pkcs8", format: "pem" }),
        },
        outboundService: () => new Response(null, { status: 503 }),
      },
    }),
  ],
  test: { include: ["test/*.worker.test.ts"] },
});
