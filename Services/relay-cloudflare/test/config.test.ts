import { afterEach, expect, it, vi } from "vitest";
import config from "../cloudflare.config";

// The Worker itself is exercised in workerd. Here only the build settings matter.
vi.mock("../src/index.ts", () => ({}));

afterEach(() => vi.unstubAllEnvs());

it.each(["hosted", "hosted-alerts"])("requires an explicit domain in %s mode", (mode) => {
  vi.stubEnv("CAFFEINATE_HOSTED_DOMAIN", "  ");
  expect(() => config({ mode, isPreview: false })).toThrow("CAFFEINATE_HOSTED_DOMAIN");
});

it.each([
  ["production", false, false],
  ["alerts", false, true],
  ["hosted", true, false],
  ["hosted-alerts", true, true],
] as const)(
  "keeps the intended Worker, object namespaces and secrets in %s",
  (mode, hosted, alerts) => {
    vi.stubEnv("CAFFEINATE_HOSTED_DOMAIN", " relay.example ");
    const { worker } = config({ mode, isPreview: false });
    const name = hosted ? "caffeinate-hosted" : "caffeinate-relay";
    expect(worker.name).toBe(name);
    expect(worker.domains).toEqual(hosted ? ["relay.example"] : undefined);
    expect(worker.workersDev).toBe(hosted ? false : undefined);
    expect(worker.observability.enabled).toBe(false);
    expect(worker.exports).toEqual({
      Relay: { type: "durable-object", storage: "sqlite" },
      Watch: { type: "durable-object", storage: "sqlite" },
    });
    const secret = { type: "secret" };
    expect(worker.env).toEqual({
      RELAYS: { type: "durable-object", worker: name, exportName: "Relay" },
      WATCHES: { type: "durable-object", worker: name, exportName: "Watch" },
      CONTACT_ALERTS: { type: "text", value: alerts ? "enabled" : "disabled" },
      CAFFEINATE_RELAY_TOKEN: secret,
      ...(hosted
        ? {
            HOSTED_ISSUANCE: { type: "text", value: "enabled" },
            CAFFEINATE_ISSUER_KEY: secret,
            ISSUE_LIMIT: {
              type: "rate-limit",
              namespace: "879201",
              simple: { limit: 30, period: 60 },
            },
          }
        : {}),
      ...(alerts
        ? {
            APNS_ENVIRONMENT: secret,
            APNS_TOPIC: secret,
            APNS_TEAM_ID: secret,
            APNS_KEY_ID: secret,
            APNS_PRIVATE_KEY: secret,
          }
        : {}),
    });
  },
);
