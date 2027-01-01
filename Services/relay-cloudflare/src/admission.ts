export interface AdmissionEnv {
  CAFFEINATE_RELAY_TOKEN?: string;
  HOSTED_ISSUANCE?: string;
  CAFFEINATE_ISSUER_KEY?: string;
  ISSUE_LIMIT?: RateLimit;
}

const lifetime = 3600;
const bytes = new TextEncoder();
const noStore = { "Cache-Control": "no-store" };
export const reject = (status: number) => new Response(null, { status, headers: noStore });

function unhex(value: string) {
  return Uint8Array.from(value.match(/../g)!, (pair) => parseInt(pair, 16));
}

async function digest(value: Uint8Array<ArrayBuffer>) {
  const hash = await crypto.subtle.digest("SHA-256", value);
  return Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function issuer(env: AdmissionEnv) {
  const key = env.CAFFEINATE_ISSUER_KEY;
  if (env.HOSTED_ISSUANCE !== "enabled" || !key || !/^[0-9a-f]{64}$/.test(key)) return;
  if (key !== env.CAFFEINATE_RELAY_TOKEN) return key;
}

// The generation stays stable across hourly renewals. Existing subscriptions
// keep the original SHA-256 of the operator token for backwards compatibility.
export async function generation(env: AdmissionEnv, automatic: boolean) {
  if (automatic) {
    const key = issuer(env);
    if (key) return "auto/" + (await digest(unhex(key)));
  } else if (env.CAFFEINATE_RELAY_TOKEN) {
    return digest(bytes.encode(env.CAFFEINATE_RELAY_TOKEN));
  }
}

async function sign(key: string, message: string) {
  const secret = await crypto.subtle.importKey(
    "raw",
    unhex(key),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", secret, bytes.encode(message));
  return btoa(String.fromCharCode(...new Uint8Array(signature)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

export async function issue(request: Request, env: AdmissionEnv): Promise<Response> {
  if (env.HOSTED_ISSUANCE !== "enabled") return reject(404);
  const key = issuer(env);
  const ip = request.headers.get("CF-Connecting-IP");
  if (!key || !ip || !env.ISSUE_LIMIT) return reject(503);
  if (!(await env.ISSUE_LIMIT.limit({ key: ip })).success) {
    return new Response(null, { status: 429, headers: { ...noStore, "Retry-After": "60" } });
  }
  if ((request.headers.get("Content-Length") ?? "0") !== "0") return reject(400);
  const match = /^Enrollment ([0-9a-f]{64})$/.exec(request.headers.get("Authorization") ?? "");
  if (!match) return reject(401);
  // A zero-length POST can have a non-null stream. Reject the first byte
  // even when a proxy forwarded a chunked request without Content-Length.
  if (request.body) {
    for await (const chunk of request.body) if (chunk.byteLength) return reject(400);
  }
  const route = await digest(unhex(match[1]));
  const message = `a1_${route}_${Math.floor(Date.now() / 1000) + lifetime}`;
  const token = message + "_" + (await sign(key, message));
  return Response.json({ version: 1, token, expiresIn: lifetime }, { headers: noStore });
}

export interface Admission {
  tenant: string;
  route?: string;
}

export async function admit(request: Request, env: AdmissionEnv): Promise<Admission | undefined> {
  const auth = request.headers.get("Authorization") ?? "";
  const legacy = env.CAFFEINATE_RELAY_TOKEN;
  if (legacy && /^[a-zA-Z0-9_-]{32,128}$/.test(legacy)) {
    const expected = bytes.encode("Bearer " + legacy);
    const actual = bytes.encode(auth);
    if (actual.length === expected.length && crypto.subtle.timingSafeEqual(actual, expected))
      return { tenant: await digest(bytes.encode(legacy)) };
  }
  const key = issuer(env);
  if (!key) return;
  const match = /^Bearer (a1_([0-9a-f]{64})_([0-9]{10}))_([A-Za-z0-9_-]{43})$/.exec(auth);
  if (!match) return;
  const [, message, route, expiry, signature] = match;
  const remaining = Number(expiry) - Math.floor(Date.now() / 1000);
  if (remaining <= 0 || remaining > lifetime) return;
  const expected = await sign(key, message);
  if (!crypto.subtle.timingSafeEqual(bytes.encode(signature), bytes.encode(expected))) return;
  const tenant = await generation(env, true);
  if (tenant) return { tenant: tenant + "/" + route, route };
}

export function watchID(route: string) {
  return digest(bytes.encode("caffeinate/watch/auto/v1" + route));
}
