export interface APNsEnv {
  APNS_ENVIRONMENT?: string;
  APNS_TOPIC?: string;
  APNS_TEAM_ID?: string;
  APNS_KEY_ID?: string;
  APNS_PRIVATE_KEY?: string;
}

type Provider = Required<APNsEnv>;
type Delivery = "sent" | "invalid" | "retry" | "failed";
type Post = (url: string, init: RequestInit) => Promise<Response>;

function keyBody(pem: string): string | undefined {
  const normalized = pem.replaceAll("\\n", "\n").trim();
  return /^-----BEGIN PRIVATE KEY-----([a-zA-Z0-9+/=\r\n]+)-----END PRIVATE KEY-----$/
    .exec(normalized)?.[1]
    ?.replace(/[\r\n]/g, "");
}

export function apnsConfigured(env: APNsEnv): env is Provider {
  return (
    (env.APNS_ENVIRONMENT === "sandbox" || env.APNS_ENVIRONMENT === "production") &&
    /^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*$/.test(env.APNS_TOPIC ?? "") &&
    /^[A-Z0-9]{10}$/.test(env.APNS_TEAM_ID ?? "") &&
    /^[A-Z0-9]{10}$/.test(env.APNS_KEY_ID ?? "") &&
    !!keyBody(env.APNS_PRIVATE_KEY ?? "")
  );
}

function base64URL(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

async function sign(env: Provider, issued: number): Promise<string> {
  const body = keyBody(env.APNS_PRIVATE_KEY)!;
  const key = await crypto.subtle.importKey(
    "pkcs8",
    Uint8Array.from(atob(body), (c) => c.charCodeAt(0)),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const encoder = new TextEncoder();
  const header = base64URL(encoder.encode(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID })));
  const claims = base64URL(encoder.encode(JSON.stringify({ iss: env.APNS_TEAM_ID, iat: issued })));
  const input = `${header}.${claims}`;
  const signature = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    encoder.encode(input),
  );
  return `${input}.${base64URL(new Uint8Array(signature))}`;
}

// Share even concurrent signings for this environment. Apple permits token
// refresh every 20–60 minutes. Never persist provider JWTs in object storage.
const providers = new WeakMap<Provider, { issued: number; jwt: Promise<string> }>();

function providerToken(env: Provider, now: number): Promise<string> {
  const cached = providers.get(env);
  if (cached && now >= cached.issued && now - cached.issued < 45 * 60) return cached.jwt;
  const jwt = sign(env, now);
  providers.set(env, { issued: now, jwt });
  return jwt;
}

// One attempt per call. The alarm owns retry scheduling and must check that
// the incident and subscription are still active before another attempt.
export async function sendAlert(
  env: APNsEnv,
  token: string,
  incident: string,
  post: Post = fetch,
): Promise<Delivery> {
  if (!apnsConfigured(env)) return "failed";
  if (!/^(?:[0-9a-f]{2}){1,512}$/i.test(token)) return "invalid";
  if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(incident)) return "failed";
  const host =
    env.APNS_ENVIRONMENT === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
  const now = Math.floor(Date.now() / 1000);
  let jwt: string;
  try {
    jwt = await providerToken(env, now);
  } catch {
    providers.delete(env);
    return "failed";
  }

  try {
    const response = await post(`https://${host}/3/device/${token}`, {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(8_000),
      headers: {
        authorization: `bearer ${jwt}`,
        "content-type": "application/json",
        "apns-topic": env.APNS_TOPIC,
        "apns-push-type": "alert",
        "apns-priority": "10",
        "apns-expiration": String(now + 120),
        "apns-id": incident.toLowerCase(),
        "apns-collapse-id": incident.toLowerCase(),
      },
      body: JSON.stringify({
        aps: {
          alert: { title: "Caffeinate", "loc-key": "CAFFEINATE_HEARTBEAT_MISSED" },
          sound: "default",
        },
      }),
    });
    if (response.status === 200) return "sent";
    if (response.status === 410) return "invalid";
    if (response.status >= 500) return "retry";
    const error = (await response.json().catch(() => null)) as { reason?: string } | null;
    if (
      response.status === 400 &&
      (error?.reason === "BadDeviceToken" || error?.reason === "DeviceTokenNotForTopic")
    ) {
      return "invalid";
    }
    if (response.status === 429 && error?.reason === "TooManyRequests") return "retry";
    if (response.status === 403 && error?.reason === "ExpiredProviderToken") {
      providers.delete(env);
      return "retry";
    }
    return "failed";
  } catch {
    // Fetch exceptions may include the full device URL. Don't log or return them.
    return "retry";
  }
}
