import { DurableObject } from "cloudflare:workers";

const maxRoutes = 64;
const maxSockets = 2 * maxRoutes + 16;
const pairSockets = 4;
export const routeHeader = "X-Caffeinate-Authorized-Route";
const helloTimeout = 5_000;
const minFrame = 33;
const maxFrame = 1_048_608;

type Hello = { role: "host" | "join"; route: string };
type Attachment =
  | { role: "pending"; deadline: number; allowedRoute?: string }
  | (Hello & { channel: string | null });
type Room = { host: WebSocket; join?: WebSocket; channel: string | null };
type Rejection = "invalid" | "version" | "busy" | "capacity" | "offline";

function parseHello(data: string | ArrayBuffer): Hello | "invalid" | "version" {
  if (
    typeof data !== "string" ||
    data.length > 1024 ||
    new TextEncoder().encode(data).length > 1024
  ) {
    return "invalid";
  }
  // The three allowed fields and their values cannot contain a literal colon.
  // Count separators before JSON.parse can discard a duplicate key. The only
  // numeric field must use the integer syntax accepted by the Go relay.
  if (data.split(":").length !== 4 || !/:\s*-?\d+\s*[,}]/.test(data)) return "invalid";
  try {
    const value = JSON.parse(data);
    if (
      !value ||
      !Number.isSafeInteger(value.version) ||
      (value.role !== "host" && value.role !== "join") ||
      typeof value.route !== "string" ||
      !/^[0-9a-f]{64}$/.test(value.route)
    )
      return "invalid";
    return value.version === 1 ? { role: value.role, route: value.route } : "version";
  } catch {
    return "invalid";
  }
}

function newChannel(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function close(socket: WebSocket) {
  if (socket.readyState === WebSocket.OPEN) socket.close(1000);
}

// Admission and tenant selection happen before the upgrade reaches this object.
// All state needed after hibernation lives on the sockets. No frame is persisted.
export class Relay extends DurableObject<unknown> {
  private readonly sockets = new Map<WebSocket, Attachment>();
  private readonly rooms = new Map<string, Room>();
  private scheduled = Infinity;

  constructor(ctx: DurableObjectState, env: unknown) {
    super(ctx, env);
    for (const socket of ctx.getWebSockets()) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      const meta: Attachment | null = socket.deserializeAttachment();
      if (!meta) {
        close(socket);
        continue;
      }
      this.sockets.set(socket, meta);
      if (meta.role === "pending") this.scheduled = Math.min(this.scheduled, meta.deadline);
      if (meta.role === "host") this.rooms.set(meta.route, { host: socket, channel: meta.channel });
    }
    // getWebSockets() has no ordering guarantee. A surviving half-channel must
    // never be paired with a newly registered socket on the same route.
    for (const [socket, meta] of this.sockets) {
      if (meta.role !== "join") continue;
      const room = this.rooms.get(meta.route);
      if (room && !room.join && room.channel && room.channel === meta.channel) room.join = socket;
      else this.drop(socket);
    }
    for (const room of this.rooms.values()) {
      if (room.channel && !room.join) this.drop(room.host);
    }
  }

  async fetch(request: Request): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket")
      return new Response(null, { status: 400 });
    const allowedRoute = request.headers.get(routeHeader) ?? undefined;
    if (this.sockets.size >= (allowedRoute ? pairSockets : maxSockets))
      return new Response(null, { status: 503 });
    const { 0: client, 1: server } = new WebSocketPair();
    server.binaryType = "arraybuffer";
    this.ctx.acceptWebSocket(server);
    // A pending hello can arrive after hibernation. Persist its scope on the
    // socket until registration replaces it with the validated route.
    this.attach(server, { role: "pending", deadline: Date.now() + helloTimeout, allowedRoute });
    await this.schedule();
    return new Response(null, { status: 101, webSocket: client });
  }

  private attach(socket: WebSocket, meta: Attachment) {
    socket.serializeAttachment(meta);
    this.sockets.set(socket, meta);
  }

  private drop(socket: WebSocket) {
    const meta = this.sockets.get(socket);
    this.sockets.delete(socket);
    if (meta && meta.role !== "pending") {
      const room = this.rooms.get(meta.route);
      if (room && (room.host === socket || room.join === socket)) {
        this.rooms.delete(meta.route);
        const other = room.host === socket ? room.join : room.host;
        if (other) {
          this.sockets.delete(other);
          close(other);
        }
      }
    }
    close(socket);
  }

  private reject(socket: WebSocket, code: Rejection) {
    socket.send(JSON.stringify({ version: 1, type: "error", code }));
    this.drop(socket);
  }

  private register(socket: WebSocket, data: string | ArrayBuffer, allowedRoute?: string) {
    const hello = parseHello(data);
    if (typeof hello === "string") return this.reject(socket, hello);
    if (allowedRoute && hello.route !== allowedRoute) return this.reject(socket, "invalid");
    const room = this.rooms.get(hello.route);
    if (hello.role === "host") {
      if (room) return this.reject(socket, "busy");
      if (this.rooms.size >= maxRoutes) return this.reject(socket, "capacity");
      this.attach(socket, { ...hello, channel: null });
      this.rooms.set(hello.route, { host: socket, channel: null });
      socket.send(JSON.stringify({ version: 1, type: "registered" }));
      return;
    }
    if (!room || room.host.readyState !== WebSocket.OPEN) return this.reject(socket, "offline");
    if (room.join) return this.reject(socket, "busy");
    const channel = newChannel();
    this.attach(socket, { ...hello, channel });
    room.join = socket;
    room.channel = channel;
    this.attach(room.host, { role: "host", route: hello.route, channel });
    const ready = JSON.stringify({ version: 1, type: "ready", channel });
    room.host.send(ready);
    socket.send(ready);
  }

  webSocketMessage(socket: WebSocket, data: ArrayBuffer | string) {
    const meta = this.sockets.get(socket);
    if (!meta) return;
    if (meta.role === "pending") {
      try {
        if (Date.now() >= meta.deadline) this.drop(socket);
        else this.register(socket, data, meta.allowedRoute);
      } catch {
        this.drop(socket);
      }
      return this.schedule();
    }

    const room = this.rooms.get(meta.route);
    const other = room?.host === socket ? room.join : room?.join === socket ? room.host : undefined;
    if (
      !other ||
      room?.channel !== meta.channel ||
      other.readyState !== WebSocket.OPEN ||
      !(data instanceof ArrayBuffer) ||
      data.byteLength < minFrame ||
      data.byteLength > maxFrame ||
      other.bufferedAmount + data.byteLength > 8 * maxFrame
    ) {
      return this.drop(socket);
    }
    // Synchronous forwarding preserves message order and does not enqueue a
    // retry that might escape the lifetime of this channel.
    try {
      other.send(data);
    } catch {
      this.drop(socket);
    }
  }

  webSocketClose(socket: WebSocket) {
    const pending = this.sockets.get(socket)?.role === "pending";
    this.drop(socket);
    if (pending) return this.schedule();
  }

  webSocketError(socket: WebSocket) {
    return this.webSocketClose(socket);
  }

  private async schedule() {
    let next = Infinity;
    for (const meta of this.sockets.values()) {
      if (meta.role === "pending") next = Math.min(next, meta.deadline);
    }
    if (next === this.scheduled) return;
    this.scheduled = next;
    if (next === Infinity) await this.ctx.storage.deleteAlarm();
    else await this.ctx.storage.setAlarm(next);
  }

  async alarm() {
    this.scheduled = Infinity;
    const now = Date.now();
    for (const [socket, meta] of this.sockets) {
      if (meta.role === "pending" && meta.deadline <= now) this.drop(socket);
    }
    await this.schedule();
  }
}
