import { env, exports } from "cloudflare:workers";
import { evictDurableObject, runInDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, expect, it, vi } from "vitest";
import worker from "../src/index";
import type { Relay } from "../src/relay";
import { timeout, type Subscription, type Watch } from "../src/watch";

const id = "ab".repeat(16);
const deviceToken = "aa".repeat(32);
const subscribe = { action: "subscribe", id, deviceToken } as const;
const beat = { action: "beat", id } as const;
const room = () => (env.WATCHES as DurableObjectNamespace<Watch>).getByName(crypto.randomUUID());
const read = (stub: DurableObjectStub<Watch>) =>
  runInDurableObject(stub, (_, state) => state.storage.kv.get<Subscription>("watch"));

async function overdue(stub: DurableObjectStub<Watch>, expired = false) {
  await runInDurableObject(stub, (_, state) => {
    const sub = state.storage.kv.get<Subscription>("watch")!;
    if (expired) sub.expires = Date.now() - 1;
    else sub.lastBeat = Date.now() - timeout - 1;
    state.storage.kv.put("watch", sub);
  });
  expect(await runDurableObjectAlarm(stub)).toBe(true);
}

afterEach(() => vi.restoreAllMocks());

it("sends one minimal alert after eviction and rearms only after a fresh heartbeat", async () => {
  const attempt = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null));
  let stub = room();
  expect(await stub.apply(subscribe)).toEqual({ id, active: false });
  expect(await stub.apply(beat)).toEqual({ id, active: true });
  await runDurableObjectAlarm(stub);
  expect(attempt).not.toHaveBeenCalled();
  const name = stub.id.name!;
  await evictDurableObject(stub);
  stub = (env.WATCHES as DurableObjectNamespace<Watch>).getByName(name);
  await overdue(stub);
  const incident = (await read(stub))?.incident;
  expect(incident).toBeTruthy();
  expect(attempt).toHaveBeenCalledTimes(1);
  await runDurableObjectAlarm(stub);
  expect(attempt).toHaveBeenCalledTimes(1);
  expect((await read(stub))?.incident).toEqual(incident);
  await stub.apply(beat);
  expect((await read(stub))?.incident).toBeUndefined();
  await overdue(stub);
  expect(attempt).toHaveBeenCalledTimes(2);
  expect((await read(stub))?.incident).not.toEqual(incident);
});

it("never schedules a notification without both parties and purges expired subscriptions", async () => {
  const attempt = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null));
  const stub = room();
  expect(await stub.apply(beat)).toBeNull();
  expect(await runDurableObjectAlarm(stub)).toBe(false);
  await stub.apply(subscribe);
  await runDurableObjectAlarm(stub);
  await overdue(stub, true);
  expect(await read(stub)).toBeUndefined();
  expect(await runDurableObjectAlarm(stub)).toBe(false);
  await stub.apply(subscribe);
  await stub.apply(beat);
  await overdue(stub, true);
  expect(await read(stub)).toBeUndefined();
  expect(attempt).not.toHaveBeenCalled();
});

it("cancellation removes the alarm, and a stale refresh or beat cannot resubscribe", async () => {
  const stub = room();
  await stub.apply(subscribe);
  await stub.apply(beat);
  await stub.apply({ action: "cancel", id });
  expect(await runDurableObjectAlarm(stub)).toBe(false);
  expect(await stub.apply({ ...subscribe, action: "refresh" })).toBeNull();
  expect(await stub.apply(beat)).toBeNull();
  expect(await read(stub)).toBeUndefined();
});

it("drops invalid tokens but never repeats an uncertain delivery", async () => {
  const attempt = vi
    .spyOn(globalThis, "fetch")
    .mockResolvedValueOnce(new Response(null, { status: 410 }))
    .mockResolvedValueOnce(new Response(null, { status: 503 }));
  const stub = room();
  await stub.apply(subscribe);
  await stub.apply(beat);
  await overdue(stub);
  expect(await read(stub)).toBeUndefined();
  await stub.apply(subscribe);
  await stub.apply(beat);
  await overdue(stub);
  await runDurableObjectAlarm(stub);
  expect(attempt).toHaveBeenCalledTimes(2);
});

it("rejects excess metadata, query parameters and malformed requests before storage", async () => {
  const valid = { version: 1, watch: "cd".repeat(32), ...subscribe };
  async function issue(payload: unknown, suffix = "", token = "test".repeat(10)) {
    return exports.default.fetch("https://relay.example/v1/watch" + suffix, {
      method: "POST",
      headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
  }
  for (const bad of [
    { ...valid, name: "Mac" },
    { ...valid, watch: "" },
    { ...valid, version: 2 },
    { ...valid, id: null },
    { ...valid, action: "beat" },
    { ...valid, deviceToken: "1".repeat(2500) },
  ]) {
    expect((await issue(bad)).status).toBe(400);
  }
  expect((await issue(valid, "?debug")).status).toBe(400);
  expect((await issue(valid, "", "wrong")).status).toBe(401);
  const response = await issue(valid);
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({ version: 1, subscription: { id, active: false } });
});

it("drops a previously authorized subscription after a service token rotation", async () => {
  const attempt = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response(null));
  const stub = room();
  await stub.apply(subscribe);
  await stub.apply(beat);
  await runInDurableObject(stub, (_, state) => {
    const sub = state.storage.kv.get<Subscription>("watch")!;
    state.storage.kv.put("watch", { ...sub, tenant: "rotated" });
  });
  await overdue(stub);
  expect(await read(stub)).toBeUndefined();
  expect(attempt).not.toHaveBeenCalled();
});

it("keeps cancellation available when a hosted Worker rolls back to relay only", async () => {
  const watch = "ef".repeat(32);
  const issue = (command: object, overrides: Partial<Cloudflare.Env> = {}) =>
    worker.fetch(
      new Request("https://hosted.example/v1/watch", {
        method: "POST",
        headers: {
          Authorization: "Bearer " + env.CAFFEINATE_RELAY_TOKEN,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ version: 1, watch, ...command }),
      }),
      {
        ...env,
        ...overrides,
        RELAYS: env.RELAYS as DurableObjectNamespace<Relay>,
        WATCHES: env.WATCHES as DurableObjectNamespace<Watch>,
      },
    );
  const disabled = { CONTACT_ALERTS: "disabled" } as const;
  expect((await issue(subscribe, disabled)).status).toBe(501);
  expect((await issue(subscribe, { APNS_PRIVATE_KEY: undefined })).status).toBe(501);
  expect((await issue(subscribe)).status).toBe(200);
  expect(await (await issue(beat)).json()).toEqual({
    version: 1,
    subscription: { id, active: true },
  });
  expect((await issue(beat, disabled)).status).toBe(501);
  expect((await issue({ action: "cancel", id }, disabled)).status).toBe(200);
  expect(await (await issue({ action: "inspect" })).json()).toEqual({
    version: 1,
    subscription: null,
  });
});
