import { env } from "cloudflare:workers";
import { runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { createHash, createHmac } from "node:crypto";
import { afterEach, expect, it, vi } from "vitest";
import { admit, generation } from "../src/admission";
import worker from "../src/index";
import { routeHeader, type Relay } from "../src/relay";
import type { Subscription, Watch } from "../src/watch";

const seed = "cd".repeat(32);
const route = createHash("sha256").update(Buffer.from(seed, "hex")).digest("hex");
const watch = createHash("sha256")
  .update("caffeinate/watch/auto/v1" + route)
  .digest("hex");
const base = "https://hosted.example";
const ip = "192.0.2.10";
const headers = { Authorization: "Enrollment " + seed, "CF-Connecting-IP": ip };
type Env = Parameters<typeof worker.fetch>[1];
type Init = RequestInit<IncomingRequestCfProperties>;
function dispatch(path: string, init: Init, overrides: Partial<Env> = {}) {
  return worker.fetch(new Request(base + path, init), {
    ...env,
    RELAYS: env.RELAYS as DurableObjectNamespace<Relay>,
    WATCHES: env.WATCHES as DurableObjectNamespace<Watch>,
    ...overrides,
  });
}
function enroll(overrides: Partial<Env> = {}, init: Init = {}) {
  return dispatch("/v1/issue", { method: "POST", headers, ...init }, overrides);
}
async function issue() {
  const response = await enroll();
  expect(response.status).toBe(200);
  expect(response.headers.get("Cache-Control")).toBe("no-store");
  const data = await response.json<{ token: string }>();
  expect(data).toEqual({ version: 1, token: expect.any(String), expiresIn: 3600 });
  return data.token;
}
function command(token: string, action = "inspect", extra = {}, overrides: Partial<Env> = {}) {
  return dispatch(
    "/v1/watch",
    {
      method: "POST",
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({ version: 1, watch, action, ...extra }),
    },
    overrides,
  );
}

afterEach(() => vi.restoreAllMocks());

it("does not open self-hosting or issue without a distinct key, source IP and working limiter", async () => {
  expect((await enroll({ HOSTED_ISSUANCE: undefined })).status).toBe(404);
  for (const config of [
    { CAFFEINATE_ISSUER_KEY: undefined },
    { CAFFEINATE_ISSUER_KEY: "malformed" },
    { CAFFEINATE_RELAY_TOKEN: env.CAFFEINATE_ISSUER_KEY },
    { ISSUE_LIMIT: undefined },
    {
      ISSUE_LIMIT: {
        limit: async () => {
          throw new Error("Unavailable");
        },
      },
    },
  ]) {
    expect((await enroll(config)).status).toBe(503);
  }
  expect((await enroll({}, { headers: { Authorization: headers.Authorization } })).status).toBe(
    503,
  );
  const limit = vi.fn(async () => ({ success: false }));
  const limited = await enroll({ ISSUE_LIMIT: { limit } });
  expect(limit).toHaveBeenCalledWith({ key: ip });
  expect(limited.status).toBe(429);
  expect(limited.headers.get("Retry-After")).toBe("60");
  expect(limited.headers.get("Cache-Control")).toBe("no-store");
  expect(await limited.text()).toBe("");
});

it("requires an exact Enrollment header, an empty POST, no origin and no query", async () => {
  for (const Authorization of [
    "Bearer " + seed,
    "Enrollment " + seed.toUpperCase(),
    "Enrollment " + seed.slice(2),
  ]) {
    expect((await enroll({}, { headers: { ...headers, Authorization } })).status).toBe(401);
  }
  expect((await enroll({}, { method: "GET" })).status).toBe(404);
  expect((await enroll({}, { body: "x" })).status).toBe(400);
  expect((await enroll({}, { headers: { ...headers, Origin: base } })).status).toBe(400);
  expect((await dispatch("/v1/issue?", { method: "POST", headers })).status).toBe(400);
});

it("uses a one-hour signed token, independently scoped from the operator and other pairs", async () => {
  const now = 1_800_000_000;
  const clock = vi.spyOn(Date, "now").mockReturnValue(now * 1000);
  const token = await issue();
  const message = `a1_${route}_${now + 3600}`;
  const signature = createHmac("sha256", Buffer.from(env.CAFFEINATE_ISSUER_KEY!, "hex"))
    .update(message)
    .digest("base64url");
  expect(token === message + "_" + signature).toBe(true);
  expect((await command(token)).status).toBe(200);
  expect((await command(token, "inspect", { watch: "ab".repeat(32) })).status).toBe(403);
  expect((await command(token.replace(route, "ab".repeat(32)))).status).toBe(401);
  expect((await command(token + "a")).status).toBe(401);
  expect(
    (await command(token, "inspect", {}, { CAFFEINATE_ISSUER_KEY: "ee".repeat(32) })).status,
  ).toBe(401);
  expect((await command(token, "inspect", {}, { HOSTED_ISSUANCE: undefined })).status).toBe(401);
  clock.mockReturnValue((now + 3600) * 1000);
  expect((await command(token)).status).toBe(401);
  expect((await command(env.CAFFEINATE_RELAY_TOKEN)).status).toBe(200);
});

it("carries subscriptions across renewals and discards stale issuer alarms", async () => {
  const id = "a1".repeat(16);
  const token = await issue();
  expect((await command(token, "subscribe", { id, deviceToken: "ef".repeat(32) })).status).toBe(
    200,
  );
  expect(await (await command(env.CAFFEINATE_RELAY_TOKEN)).json()).toEqual({
    version: 1,
    subscription: null,
  });
  vi.spyOn(Date, "now").mockReturnValue(Date.now() + 3600_000);
  const fresh = await issue();
  expect(fresh !== token).toBe(true);
  expect(await (await command(fresh, "beat", { id })).json()).toEqual({
    version: 1,
    subscription: { id, active: true },
  });
  const auth = await admit(
    new Request(base, { headers: { Authorization: "Bearer " + fresh } }),
    env,
  );
  const stub = (env.WATCHES as DurableObjectNamespace<Watch>).getByName(auth!.tenant + "/" + watch);
  const expected = await generation(env, true);
  expect(await generation({ ...env, HOSTED_ISSUANCE: undefined }, true)).toBeUndefined();
  const attempt = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null));
  await runInDurableObject(stub, (_, state) => {
    const saved = state.storage.kv.get<Subscription>("watch")!;
    expect(saved.tenant).toBe(expected);
    state.storage.kv.put("watch", { ...saved, tenant: "auto/old", lastBeat: Date.now() - 200_000 });
  });
  expect(await runDurableObjectAlarm(stub)).toBe(true);
  expect(
    await runInDurableObject(stub, (_, state) => state.storage.kv.get("watch")),
  ).toBeUndefined();
  expect(attempt).not.toHaveBeenCalled();
});

it("overwrites client-supplied route hints and never forwards the credentials to a relay", async () => {
  const token = await issue();
  for (const bearer of [token, env.CAFFEINATE_RELAY_TOKEN]) {
    const forward = vi.fn(async (_request: Request) => new Response(null));
    const relays = { getByName: () => ({ fetch: forward }) } as unknown as Env["RELAYS"];
    const response = await dispatch(
      "/v1/relay",
      {
        headers: {
          Authorization: "Bearer " + bearer,
          Upgrade: "websocket",
          [routeHeader]: "aa".repeat(32),
        },
      },
      { RELAYS: relays },
    );
    expect(response.status).toBe(200);
    const sanitized = forward.mock.calls[0][0].headers;
    expect(sanitized.has("Authorization")).toBe(false);
    expect(sanitized.get(routeHeader)).toBe(bearer === token ? route : null);
  }
});
