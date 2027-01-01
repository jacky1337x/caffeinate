// Same launch and readiness contract as the Go executable. The Swift test
// process supplies a fresh admission token and restarts us on an ephemeral port.
import { Miniflare, Response, convertV4MiniflareOptions } from "miniflare";
import { fileURLToPath } from "node:url";
import { generateKeyPairSync, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
const match = /^127\.0\.0\.1:(\d+)$/.exec(process.argv[3] || "");
if (!match || process.argv[2] !== "-listen" || !process.env.CAFFEINATE_RELAY_TOKEN) process.exit(2);
const base = new URL("../.cloudflare/output/v1/workers/default/", import.meta.url);
const config = JSON.parse(readFileSync(new URL("worker.config.json", base)));
const issue = process.env.CAFFEINATE_TEST_ISSUE === "1";
const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
const runtime = new Miniflare(
  convertV4MiniflareOptions({
    cf: false,
    modules: true,
    modulesRoot: fileURLToPath(new URL("bundle/", base)),
    scriptPath: fileURLToPath(new URL("bundle/index.js", base)),
    host: "127.0.0.1",
    port: Number(match[1]),
    compatibilityDate: config.compatibilityDate,
    ratelimits: issue
      ? { ISSUE_LIMIT: { namespace_id: "879201", simple: { limit: 30, period: 60 } } }
      : {},
    durableObjects: {
      RELAYS: { className: "Relay", useSQLite: true },
      WATCHES: { className: "Watch", useSQLite: true },
    },
    bindings: {
      CONTACT_ALERTS: "enabled",
      CAFFEINATE_RELAY_TOKEN: process.env.CAFFEINATE_RELAY_TOKEN,
      ...(issue
        ? { HOSTED_ISSUANCE: "enabled", CAFFEINATE_ISSUER_KEY: randomBytes(32).toString("hex") }
        : {}),
      APNS_ENVIRONMENT: "sandbox",
      APNS_TOPIC: "test.caffeinate.local",
      APNS_TEAM_ID: "TESTTEST01",
      APNS_KEY_ID: "TESTTEST02",
      APNS_PRIVATE_KEY: privateKey.export({ format: "pem", type: "pkcs8" }),
    },
    outboundService: () => new Response(null, { status: 503 }),
  }),
);
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.once(signal, async () => {
    await runtime.dispose();
    process.exit(0);
  });
}
const address = await runtime.ready;
process.stdout.write("listening 127.0.0.1:" + address.port + "\n");
