import { apnsConfigured, type APNsEnv } from "./apns";
import { admit, issue, reject, watchID, type AdmissionEnv } from "./admission";
import { Relay, routeHeader } from "./relay";
import { Watch, type Command } from "./watch";

export { Relay, Watch };

interface Env extends APNsEnv, AdmissionEnv {
  CONTACT_ALERTS?: string;
  RELAYS: DurableObjectNamespace<Relay>;
  WATCHES: DurableObjectNamespace<Watch>;
}

async function watchCommand(request: Request): Promise<{ watch: string; cmd: Command } | null> {
  if (request.headers.get("content-type") !== "application/json" || !request.body) return null;
  const size = Number(request.headers.get("content-length"));
  if (!Number.isInteger(size) || size < 0 || size > 2048) return null;
  // Some proxies omit Content-Length. Bound the actual bytes in both cases.
  const buffer = new Uint8Array(2048);
  let used = 0;
  for await (const chunk of request.body) {
    if (used + chunk.byteLength > buffer.length) return null;
    buffer.set(chunk, used);
    used += chunk.byteLength;
  }
  const body = new TextDecoder("utf-8", { fatal: true }).decode(buffer.subarray(0, used));
  const fields = JSON.parse(body);
  if (
    !fields ||
    fields.version !== 1 ||
    typeof fields.watch !== "string" ||
    !/^[0-9a-f]{64}$/.test(fields.watch)
  )
    return null;
  const { action, watch, id, deviceToken } = fields;
  if (!["inspect", "subscribe", "refresh", "beat", "cancel"].includes(action)) return null;
  const keys = ["action", "version", "watch"];
  if (action !== "inspect") {
    if (typeof id !== "string" || !/^[0-9a-f]{32}$/.test(id)) return null;
    keys.push("id");
  }
  if (action === "subscribe" || action === "refresh") {
    if (typeof deviceToken !== "string" || !/^(?:[a-f0-9]{2}){1,512}$/.test(deviceToken))
      return null;
    keys.push("deviceToken");
  }
  if (
    Object.keys(fields).some((k) => !keys.includes(k)) ||
    body.split(":").length !== keys.length + 1
  )
    return null;
  return { watch, cmd: { action, id, deviceToken } };
}

export default {
  async fetch(request, env): Promise<Response> {
    const url = new URL(request.url);
    if (url.protocol !== "https:" && !["127.0.0.1", "[::1]", "localhost"].includes(url.hostname))
      return reject(400);
    if (request.url.includes("?") || request.headers.has("Origin")) return reject(400);
    const relay =
      request.method === "GET" &&
      url.pathname === "/v1/relay" &&
      request.headers.get("Upgrade")?.toLowerCase() === "websocket";
    const watch = request.method === "POST" && url.pathname === "/v1/watch";
    try {
      if (request.method === "POST" && url.pathname === "/v1/issue")
        return await issue(request, env);
      if (!relay && !watch) return reject(404);
      const admission = await admit(request, env);
      if (!admission) return reject(401);
      const { tenant, route } = admission;
      if (relay) {
        // The v1 route arrives after the upgrade. Keep each bounded relay
        // namespace isolated by admission token, never forward the Bearer.
        const sanitized = new Request(request);
        sanitized.headers.delete("Authorization");
        sanitized.headers.delete(routeHeader);
        if (route) sanitized.headers.set(routeHeader, route);
        return await env.RELAYS.getByName(tenant).fetch(sanitized);
      }
      const input = await watchCommand(request).catch(() => null);
      if (!input) return reject(400);
      if (route && input.watch !== (await watchID(route))) return reject(403);
      if (
        (env.CONTACT_ALERTS !== "enabled" || !apnsConfigured(env)) &&
        input.cmd.action !== "cancel"
      )
        return reject(501);
      const subscription = await env.WATCHES.getByName(tenant + "/" + input.watch).apply(
        input.cmd,
        !!route,
      );
      return Response.json(
        { version: 1, subscription },
        { headers: { "Cache-Control": "no-store" } },
      );
    } catch {
      return reject(503);
    }
  },
} satisfies ExportedHandler<Env>;
