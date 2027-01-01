import { afterEach, describe, expect, it, vi } from "vitest";
import { apnsConfigured, sendAlert, type APNsEnv } from "../src/apns";

const incident = "cc682373-98cb-4d2b-a847-7e746ab84855";
const token = "ab".repeat(32);

async function fixture() {
  const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ]);
  if (!("privateKey" in keys)) throw new Error("P-256 unavailable");
  const exported = await crypto.subtle.exportKey("pkcs8", keys.privateKey);
  if (!(exported instanceof ArrayBuffer)) throw new Error("Expected PKCS#8 bytes");
  const pkcs8 = new Uint8Array(exported);
  const env: Required<APNsEnv> = {
    APNS_ENVIRONMENT: "sandbox",
    APNS_TEAM_ID: "ABCDE12345",
    APNS_KEY_ID: "12345ABCDE",
    APNS_TOPIC: "com.example.test",
    APNS_PRIVATE_KEY: `-----BEGIN PRIVATE KEY-----\n${btoa(String.fromCharCode(...pkcs8))}\n-----END PRIVATE KEY-----\n`,
  };
  return { env, publicKey: keys.publicKey };
}

function decode(segment: string) {
  return atob(segment.replaceAll("-", "+").replaceAll("_", "/"));
}

describe("Apple push provider", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("rejects missing or malformed settings and identifiers before contacting Apple", async () => {
    const { env } = await fixture();
    const post = vi.fn(async () => new Response(null));
    for (const bad of [
      {},
      { ...env, APNS_ENVIRONMENT: "test" },
      { ...env, APNS_TOPIC: "com.example\nX: 1" },
      { ...env, APNS_TEAM_ID: "" },
      { ...env, APNS_KEY_ID: "" },
      { ...env, APNS_PRIVATE_KEY: "broken" },
    ]) {
      expect(apnsConfigured(bad)).toBe(false);
      expect(await sendAlert(bad, token, incident, post)).toBe("failed");
    }
    const wrongKey = "-----BEGIN PRIVATE KEY-----\nYQ==\n-----END PRIVATE KEY-----";
    expect(await sendAlert({ ...env, APNS_PRIVATE_KEY: wrongKey }, token, incident, post)).toBe(
      "failed",
    );
    expect(await sendAlert(env, "a/../b", incident, post)).toBe("invalid");
    expect(await sendAlert(env, token, "invalid", post)).toBe("failed");
    expect(post).not.toHaveBeenCalled();
  });

  it("signs a short-lived, localized alert with no device or workload metadata", async () => {
    const { env, publicKey } = await fixture();
    const now = 1_800_000_000;
    vi.spyOn(Date, "now").mockReturnValue(now * 1000);
    const post = vi.fn(async (_url: string, _init: RequestInit) => new Response(null));
    expect(await sendAlert(env, token, incident, post)).toBe("sent");
    expect(post).toHaveBeenCalledTimes(1);
    const [url, init] = post.mock.calls[0];
    expect(url).toBe(`https://api.sandbox.push.apple.com/3/device/${token}`);
    expect(init.method).toBe("POST");
    expect(init.redirect).toBe("manual");
    expect(init.signal).toBeDefined();
    expect(JSON.parse(String(init.body))).toEqual({
      aps: {
        alert: { title: "Caffeinate", "loc-key": "CAFFEINATE_HEARTBEAT_MISSED" },
        sound: "default",
      },
    });
    const headers = new Headers(init.headers);
    expect(headers.get("apns-topic")).toBe(env.APNS_TOPIC);
    expect(headers.get("apns-push-type")).toBe("alert");
    expect(headers.get("apns-expiration")).toBe(String(now + 120));
    expect(headers.get("apns-id")).toBe(incident);
    expect(headers.get("apns-collapse-id")).toBe(incident);
    const auth = headers.get("authorization")!;
    expect(auth).toMatch(/^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    const [header, claims, signature] = auth.slice(7).split(".");
    expect(JSON.parse(decode(header))).toEqual({ alg: "ES256", kid: env.APNS_KEY_ID });
    expect(JSON.parse(decode(claims))).toEqual({ iss: env.APNS_TEAM_ID, iat: now });
    expect(
      await crypto.subtle.verify(
        { name: "ECDSA", hash: "SHA-256" },
        publicKey,
        Uint8Array.from(decode(signature), (c) => c.charCodeAt(0)),
        new TextEncoder().encode(`${header}.${claims}`),
      ),
    ).toBe(true);
  });

  it("reuses provider tokens for concurrent incidents and refreshes before expiry", async () => {
    const { env } = await fixture();
    env.APNS_ENVIRONMENT = "production";
    env.APNS_PRIVATE_KEY = env.APNS_PRIVATE_KEY.replaceAll("\n", "\\n");
    const now = 1_800_000_000_000;
    const clock = vi.spyOn(Date, "now").mockReturnValue(now);
    const post = vi.fn(async (_url: string, _init: RequestInit) => new Response(null));
    const send = () => sendAlert(env, token, crypto.randomUUID(), post);
    await Promise.all([send(), send()]);
    clock.mockReturnValue(now + 45 * 60_000);
    await send();
    const auth = post.mock.calls.map(([, init]) => new Headers(init.headers).get("authorization"));
    expect(post.mock.calls[0][0]).toBe(`https://api.push.apple.com/3/device/${token}`);
    expect(auth[0]).toBe(auth[1]);
    expect(auth[2]).not.toBe(auth[1]);
  });

  it("separates unusable recipients, transient errors, and provider failures", async () => {
    const { env } = await fixture();
    for (const [status, reason, expected] of [
      [400, "BadDeviceToken", "invalid"],
      [400, "DeviceTokenNotForTopic", "invalid"],
      [410, "Unregistered", "invalid"],
      [400, "BadTopic", "failed"],
      [403, "Forbidden", "failed"],
      [403, "ExpiredProviderToken", "retry"],
      [429, "TooManyRequests", "retry"],
      [429, "TooManyProviderTokenUpdates", "failed"],
      [503, "Shutdown", "retry"],
      [307, "redirect", "failed"],
    ] as const) {
      const response = new Response(JSON.stringify({ reason }), { status });
      const post = vi.fn(async () => response);
      expect(await sendAlert(env, token, incident, post)).toBe(expected);
      expect(post).toHaveBeenCalledTimes(1);
    }
    expect(
      await sendAlert(env, token, incident, async (url) => {
        throw new Error(url);
      }),
    ).toBe("retry");
  });
});
