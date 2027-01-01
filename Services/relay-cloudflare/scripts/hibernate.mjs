// Exercise the built Worker in local workerd. No test hooks in the Worker,
// Cloudflare account, APNs credentials or reachable outbound services needed.
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { Miniflare, Response, convertV4MiniflareOptions } from "miniflare";
import WebSocket from "ws";

const base = new URL("../.cloudflare/output/v1/workers/default/", import.meta.url);
const config = JSON.parse(readFileSync(new URL("worker.config.json", base)));
const token = randomBytes(32).toString("hex");
const tenant = createHash("sha256").update(token).digest("hex");
const route = randomBytes(32).toString("hex");
const issuer = randomBytes(32);
const runtime = new Miniflare(
  convertV4MiniflareOptions({
    name: config.name,
    cf: false,
    modules: true,
    modulesRoot: fileURLToPath(new URL("bundle/", base)),
    scriptPath: fileURLToPath(new URL("bundle/index.js", base)),
    host: "127.0.0.1",
    port: 0,
    compatibilityDate: config.compatibilityDate,
    durableObjects: { RELAYS: { className: "Relay", useSQLite: true } },
    ratelimits: { ISSUE_LIMIT: { namespace_id: "879201", simple: { limit: 30, period: 60 } } },
    bindings: {
      CAFFEINATE_RELAY_TOKEN: token,
      HOSTED_ISSUANCE: "enabled",
      CAFFEINATE_ISSUER_KEY: issuer.toString("hex"),
    },
    outboundService: () => new Response(null, { status: 503 }),
  }),
);

const sockets = [];
const wait = (socket, event) => once(socket, event, { signal: AbortSignal.timeout(5000) });
const evict = (webSockets, name = tenant) =>
  runtime.unsafeEvictDurableObject(config.name, "Relay", { name, webSockets });

async function connect(bearer = token) {
  const { port } = await runtime.ready;
  const socket = new WebSocket(`ws://127.0.0.1:${port}/v1/relay`, {
    headers: { Authorization: "Bearer " + bearer },
  });
  sockets.push(socket);
  await wait(socket, "open");
  return socket;
}

async function control(socket) {
  const [message, binary] = await wait(socket, "message");
  assert.equal(binary, false);
  return JSON.parse(message);
}

async function transfer(sender, receiver) {
  const frame = randomBytes(256);
  const received = wait(receiver, "message");
  sender.send(frame);
  const [data, binary] = await received;
  assert.equal(binary, true);
  assert.deepEqual(data, frame);
}

try {
  const host = await connect();
  const registration = control(host);
  host.send(JSON.stringify({ version: 1, role: "host", route }));
  assert.deepEqual(await registration, { version: 1, type: "registered" });

  // First recover a waiting Mac, then recover the fully paired channel.
  await evict("hibernate");
  const phone = await connect();
  const replies = Promise.all([control(host), control(phone)]);
  phone.send(JSON.stringify({ version: 1, role: "join", route }));
  const [ready, joined] = await replies;
  assert.equal(ready.version, 1);
  assert.equal(ready.type, "ready");
  assert.match(ready.channel, /^[a-f0-9]{32}$/);
  assert.deepEqual(joined, ready);

  await evict("hibernate");
  await transfer(phone, host);
  await evict("hibernate");
  await transfer(host, phone);

  // A forced close of the same object must drop both original connections.
  // This also catches a stale tenant calculation that made eviction a no-op.
  const disconnected = Promise.all(sockets.map((socket) => wait(socket, "close")));
  await evict("close");
  await disconnected;
  const seed = randomBytes(32);
  const scopedRoute = createHash("sha256").update(seed).digest("hex");
  const scopedTenant =
    "auto/" + createHash("sha256").update(issuer).digest("hex") + "/" + scopedRoute;
  const { port } = await runtime.ready;
  const response = await fetch(`http://127.0.0.1:${port}/v1/issue`, {
    method: "POST",
    headers: { Authorization: "Enrollment " + seed.toString("hex") },
    signal: AbortSignal.timeout(5000),
  });
  assert.equal(response.status, 200);
  const { token: bearer } = await response.json();
  const pending = await connect(bearer);
  await evict("hibernate", scopedTenant);
  const denied = control(pending);
  pending.send(JSON.stringify({ version: 1, role: "host", route }));
  assert.equal((await denied).code, "invalid");
  const scopedHost = await connect(bearer);
  const registered = control(scopedHost);
  scopedHost.send(JSON.stringify({ version: 1, role: "host", route: scopedRoute }));
  assert.equal((await registered).type, "registered");
  const closed = wait(scopedHost, "close");
  await evict("close", scopedTenant);
  await closed;
  console.log(
    "Relay passed workerd hibernation before and after registration, scoped admission and forced close.",
  );
} finally {
  for (const socket of sockets) socket.terminate();
  await runtime.dispose();
}
