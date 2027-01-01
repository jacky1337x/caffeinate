import { bindings, defineConfig, exports } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

// The self-hosting CLI never binds a custom domain. An operator using the
// separate hosted build must explicitly provide a domain they control.
export default defineConfig(({ mode }) => {
  const hosted = mode === "hosted" || mode === "hosted-alerts";
  const alerts = mode === "alerts" || mode === "hosted-alerts";
  const domain = hosted ? process.env.CAFFEINATE_HOSTED_DOMAIN?.trim() : undefined;
  if (hosted && !domain) throw new Error("Set CAFFEINATE_HOSTED_DOMAIN for a hosted build.");
  const name = hosted ? "caffeinate-hosted" : "caffeinate-relay";
  return {
    worker: {
      name,
      ...(domain ? { domains: [domain], workersDev: false } : {}),
      compatibilityDate: "2026-06-01",
      entrypoint,
      observability: { enabled: false },
      exports: {
        Relay: exports.durableObject({ storage: "sqlite" }),
        Watch: exports.durableObject({ storage: "sqlite" }),
      },
      env: {
        RELAYS: bindings.durableObject({ worker: name, exportName: "Relay" }),
        WATCHES: bindings.durableObject({ worker: name, exportName: "Watch" }),
        CONTACT_ALERTS: bindings.text(alerts ? "enabled" : "disabled"),
        CAFFEINATE_RELAY_TOKEN: bindings.secret(),
        ...(hosted
          ? {
              HOSTED_ISSUANCE: bindings.text("enabled"),
              CAFFEINATE_ISSUER_KEY: bindings.secret(),
              ISSUE_LIMIT: bindings.rateLimit({
                namespace: "879201",
                simple: { limit: 30, period: 60 },
              }),
            }
          : {}),
        ...(alerts
          ? {
              APNS_ENVIRONMENT: bindings.secret(),
              APNS_TOPIC: bindings.secret(),
              APNS_TEAM_ID: bindings.secret(),
              APNS_KEY_ID: bindings.secret(),
              APNS_PRIVATE_KEY: bindings.secret(),
            }
          : {}),
      },
    },
  };
});
