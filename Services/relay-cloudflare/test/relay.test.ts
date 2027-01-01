import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { Relay, routeHeader } from "../src/relay";

vi.mock("cloudflare:workers", () => ({
  DurableObject: class {
    constructor(readonly ctx: DurableObjectState) {}
  },
}));

type Frame = string | ArrayBuffer;
class Socket {
  static readonly OPEN = 1;
  readyState = Socket.OPEN;
  bufferedAmount = 0;
  binaryType = "blob";
  messages: Frame[] = [];
  attachment: unknown;
  serializeAttachment(value: unknown) {
    this.attachment = structuredClone(value);
  }
  deserializeAttachment() {
    return structuredClone(this.attachment);
  }
  send(frame: Frame) {
    this.messages.push(frame);
  }
  close() {
    this.readyState = 3;
  }
  get ws() {
    return this as unknown as WebSocket;
  }
  control() {
    return JSON.parse(this.messages.shift() as string);
  }
}

// Simulate object eviction by discarding the Relay instance and returning the
// runtime-owned sockets in a different order, with only their attachments.
class Fixture {
  sockets: Socket[] = [];
  deadline: number | null = null;
  ctx = {
    getWebSockets: () => this.sockets.slice().reverse(),
    acceptWebSocket: (socket: Socket) => this.sockets.push(socket),
    storage: {
      setAlarm: async (ms: number) => {
        this.deadline = ms;
      },
      deleteAlarm: async () => {
        this.deadline = null;
      },
    },
  } as unknown as DurableObjectState;
  relay = new Relay(this.ctx, {});
  wake() {
    this.relay = new Relay(this.ctx, {});
  }
  async upgrade(route?: string) {
    return this.relay.fetch(
      new Request("https://relay.example/v1/relay", {
        headers: { Upgrade: "websocket", ...(route ? { [routeHeader]: route } : {}) },
      }),
    );
  }
  async open(route?: string) {
    expect((await this.upgrade(route)).status).toBe(101);
    return this.sockets.at(-1)!;
  }
  async hello(role: "host" | "join", route: string) {
    const socket = await this.open();
    await this.relay.webSocketMessage(socket.ws, JSON.stringify({ role, version: 1, route }));
    return socket;
  }
  async host(route: string) {
    const socket = await this.hello("host", route);
    expect(socket.control()).toEqual({ version: 1, type: "registered" });
    return socket;
  }
  async pair(route: string) {
    const host = await this.host(route);
    this.wake();
    const phone = await this.hello("join", route);
    const ready = host.control();
    expect(ready).toEqual({
      version: 1,
      type: "ready",
      channel: expect.stringMatching(/^[a-f0-9]{32}$/),
    });
    expect(phone.control()).toEqual(ready);
    return { host, phone, channel: ready.channel };
  }
}

beforeEach(() => {
  vi.stubGlobal("WebSocket", Socket);
  vi.stubGlobal(
    "WebSocketPair",
    class {
      0 = new Socket();
      1 = new Socket();
    },
  );
  vi.stubGlobal(
    "Response",
    class {
      status: number;
      constructor(_: null, opts: ResponseInit) {
        this.status = opts.status!;
      }
    },
  );
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const a = "a".repeat(64);
const b = "b".repeat(64);
const hello = JSON.stringify({ version: 1, route: a, role: "host" });

it("requires one bounded text hello with the three v1 fields exactly once", async () => {
  const f = new Fixture();
  for (const frame of [
    new ArrayBuffer(33),
    "{",
    "[]",
    "{}",
    hello + "{}",
    hello.padEnd(1025),
    hello.replace(a, a.toUpperCase()),
    hello.replace("host", "unknown"),
    hello.replace("1", "1.0"),
    hello.replace("1", '"1"'),
    hello.replace("}", ',"extra":0}'),
    hello.replace("}", ',"role":"host"}'),
    hello.replace("}", ',"\\u0072ole":"host"}'),
  ]) {
    const socket = await f.open();
    await f.relay.webSocketMessage(socket.ws, frame);
    expect(socket.control()).toEqual({ version: 1, type: "error", code: "invalid" });
    expect(socket.readyState).toBe(3);
  }
  const socket = await f.open();
  await f.relay.webSocketMessage(socket.ws, hello.replace("1", "2"));
  expect(socket.control().code).toBe("version");
  expect((await f.hello("join", a)).control().code).toBe("offline");
  expect(f.deadline).toBeNull();
});

it("restores the earliest deadline and refuses a late hello even before alarm delivery", async () => {
  const now = vi.spyOn(Date, "now").mockReturnValue(100);
  const f = new Fixture();
  const first = await f.open();
  now.mockReturnValue(200);
  const last = await f.open();
  expect(f.deadline).toBe(5100);
  f.wake();
  now.mockReturnValue(5100);
  await f.relay.alarm();
  expect(first.readyState).toBe(3);
  expect(last.readyState).toBe(Socket.OPEN);
  expect(f.deadline).toBe(5200);
  now.mockReturnValue(5201);
  await f.relay.webSocketMessage(last.ws, hello);
  expect(last.readyState).toBe(3);
  expect(f.deadline).toBeNull();
  const host = await f.host(a);
  await f.relay.alarm();
  expect(host.readyState).toBe(Socket.OPEN);
});

it("restores both directions, preserves ordering and isolates channel generations", async () => {
  const f = new Fixture();
  const { host, phone, channel } = await f.pair(a);
  const other = await f.pair(b);
  f.wake();
  expect(other.channel).not.toBe(channel);
  expect((await f.hello("host", a)).control().code).toBe("busy");
  expect((await f.hello("join", a)).control().code).toBe("busy");
  const small = new ArrayBuffer(33),
    large = new ArrayBuffer(1048608);
  await f.relay.webSocketMessage(phone.ws, small);
  await f.relay.webSocketMessage(phone.ws, large);
  await f.relay.webSocketMessage(other.host.ws, small);
  expect(host.messages).toEqual([small, large]);
  expect(other.phone.messages).toEqual([small]);
  expect(phone.messages).toHaveLength(0);
  expect(host.attachment).toEqual({ role: "host", route: a, channel });
  host.close();
  await f.relay.webSocketClose(host.ws);
  expect(phone.readyState).toBe(3);
  const next = await f.pair(a);
  expect(next.channel).not.toBe(channel);
  await f.relay.webSocketError(phone.ws);
  await f.relay.webSocketMessage(host.ws, small);
  expect(next.phone.messages).toHaveLength(0);
  await f.relay.webSocketMessage(next.host.ws, large);
  expect(next.phone.messages).toEqual([large]);
});

it("discards orphaned half-channels on wake", async () => {
  const f = new Fixture();
  const left = await f.pair(a);
  const right = await f.pair(b);
  left.host.close();
  right.phone.close();
  f.wake();
  expect(left.phone.readyState).toBe(3);
  expect(right.host.readyState).toBe(3);
  expect((await f.hello("join", a)).control().code).toBe("offline");
  await f.host(b);
});

it("does not splice different channel generations after wake", async () => {
  const f = new Fixture();
  const { host, phone } = await f.pair(a);
  phone.attachment = { role: "join", route: a, channel: "ab".repeat(16) };
  f.wake();
  expect(host.readyState).toBe(3);
  expect(phone.readyState).toBe(3);
  await f.host(a);
});

it("closes only the affected room for invalid or premature data", async () => {
  const f = new Fixture();
  const { phone } = await f.pair(b);
  const waiting = await f.host(a);
  await f.relay.webSocketMessage(waiting.ws, new ArrayBuffer(33));
  expect(waiting.readyState).toBe(3);
  for (const frame of ["text", new ArrayBuffer(32), new ArrayBuffer(1048609)]) {
    const pair = await f.pair(a);
    await f.relay.webSocketMessage(pair.host.ws, frame);
    expect(pair.host.readyState).toBe(3);
    expect(pair.phone.readyState).toBe(3);
    expect(pair.phone.messages).toHaveLength(0);
  }
  expect(phone.readyState).toBe(Socket.OPEN);
});

it("drops both ends on an overflowing or failed write", async () => {
  const f = new Fixture();
  for (const overflow of [false, true]) {
    const pair = await f.pair(a);
    if (overflow) pair.phone.bufferedAmount = 8 * 1048608;
    else
      vi.spyOn(pair.phone, "send").mockImplementation(() => {
        throw new Error("closed");
      });
    await f.relay.webSocketMessage(pair.host.ws, new ArrayBuffer(33));
    expect(pair.phone.messages).toHaveLength(0);
    expect(pair.phone.readyState).toBe(3);
    expect(pair.host.readyState).toBe(3);
  }
});

it("bounds registered and pending sockets independently and reclaims capacity", async () => {
  const f = new Fixture();
  for (let i = 0; i < 64; i++) await f.host(i.toString(16).padStart(64, "0"));
  expect((await f.hello("host", a)).control().code).toBe("capacity");
  await f.relay.webSocketError(f.sockets[0].ws);
  await f.host(a);
  for (let i = 0; i < 80; i++) await f.open();
  expect((await f.upgrade()).status).toBe(503);
  await f.relay.webSocketClose(f.sockets.at(-1)!.ws);
  await f.open();
});

it("keeps a pair's pending socket limit and route restriction through hibernation", async () => {
  const f = new Fixture();
  const host = await f.open(a);
  const wrongHost = await f.open(a);
  const wrongJoin = await f.open(a);
  const phone = await f.open(a);
  f.wake();
  expect((await f.upgrade(a)).status).toBe(503);
  for (const [socket, role] of [
    [wrongHost, "host"],
    [wrongJoin, "join"],
  ] as const) {
    await f.relay.webSocketMessage(socket.ws, JSON.stringify({ version: 1, role, route: b }));
    expect(socket.control().code).toBe("invalid");
    expect(socket.readyState).toBe(3);
  }
  await f.relay.webSocketMessage(host.ws, hello);
  expect(host.control().type).toBe("registered");
  f.wake();
  await f.relay.webSocketMessage(phone.ws, JSON.stringify({ version: 1, role: "join", route: a }));
  expect(phone.control()).toEqual(host.control());
  f.wake();
  const frame = new ArrayBuffer(33);
  await f.relay.webSocketMessage(phone.ws, frame);
  expect(host.messages).toEqual([frame]);
});
