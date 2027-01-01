import { spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "vitest";

const account = "ab".repeat(16);
const apiToken = "test".repeat(10);
const credentials = { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: apiToken };
const endpoint = "wss://caffeinate-relay.somezone.workers.dev/v1/relay";

// No inherited credentials, user preferences, real cf executable or npm on PATH.
function project({ onTestFinished }) {
  const home = mkdtempSync(join(tmpdir(), "relay CLI "));
  onTestFinished(() => rmSync(home, { recursive: true, force: true }));
  const cwd = join(home, "worker");
  const bin = join(cwd, "node_modules/.bin");
  const saved = join(home, ".config/caffeinate/relay", account, "production.json");
  const imported = join(home, "external credentials.json");
  const trace = join(cwd, "trace");
  mkdirSync(bin, { recursive: true });
  mkdirSync(join(cwd, "scripts"));
  symlinkSync(process.execPath, join(bin, "node"));
  copyFileSync(new URL("../scripts/deploy.mjs", import.meta.url), join(cwd, "scripts/deploy.mjs"));
  writeFileSync(join(cwd, "package.json"), '{"private":true,"type":"module"}');
  writeFileSync(
    join(bin, "cf"),
    `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
const mode = args[args.indexOf("--mode") + 1];
const name = "caffeinate-relay";
const step = args[0] === "build" ? "build" : args[0] === "workers" ? "search"
  : args.includes("--dry-run") ? "preview" : "publish";
const { CLOUDFLARE_API_TOKEN: token, CLOUDFLARE_ACCOUNT_ID: id } = process.env;
const call = { step, args, authenticated: token === "${apiToken}" && id === "${account}",
  clean: !token && !id && !process.env.RELAY_SECRETS_FILE };
if (step === "publish") {
  const file = args[args.indexOf("--secrets-file") + 1];
  call.secrets = JSON.parse(fs.readFileSync(file, "utf8"));
  call.permissions = fs.statSync(file).mode & 0o777;
}
fs.appendFileSync("trace", JSON.stringify(call) + "\\n");
if (fs.existsSync("fail-" + step)) {
  console.error(token, call.secrets?.CAFFEINATE_RELAY_TOKEN);
  process.exit(9);
}
if (step === "build") {
  const root = ".cloudflare/output/v1/";
  fs.mkdirSync(root + "workers/default", { recursive: true });
  fs.writeFileSync(root + "config.json", JSON.stringify({ buildContext: { mode } }));
  const env = { CONTACT_ALERTS: { value: mode === "alerts" ? "enabled" : "disabled" },
    RELAYS: { worker: name }, WATCHES: { worker: name } };
  fs.writeFileSync(root + "workers/default/worker.config.json", JSON.stringify({ name, env }));
} else if (step === "search") {
  console.log(JSON.stringify(fs.existsSync("existing") ? [{ script_name: name }] : []));
} else if (step === "publish") {
  const record = { type: "deploy", worker_name: name, version_id: "abc",
    targets: ["https://caffeinate-relay.somezone.workers.dev"] };
  fs.writeFileSync(process.env.WRANGLER_OUTPUT_FILE_PATH, JSON.stringify(record) + "\\n");
}
`,
    { mode: 0o700 },
  );

  function run(flags, env = credentials) {
    writeFileSync(trace, "");
    const result = spawnSync(process.execPath, ["scripts/deploy.mjs", ...flags], {
      cwd,
      encoding: "utf8",
      timeout: 4000,
      env: { HOME: home, PATH: bin, ...env },
    });
    if (result.error) throw result.error;
    expect(result.signal).toBeNull();
    const calls = readFileSync(trace, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((line) => JSON.parse(line));
    const steps = calls.map((c) => c.step);
    const output = result.stdout + result.stderr;
    expect(output).not.toContain(apiToken);
    for (const call of calls) {
      expect(call.args.join(" ")).not.toContain(apiToken);
      expect(["build", "preview"].includes(call.step) ? call.clean : call.authenticated).toBe(true);
      if (call.secrets) {
        expect(call.permissions).toBe(0o600);
        expect(existsSync(call.args[call.args.indexOf("--secrets-file") + 1])).toBe(false);
        expect(output).not.toContain(call.secrets.CAFFEINATE_RELAY_TOKEN);
        expect(call.args.join(" ")).not.toContain(call.secrets.CAFFEINATE_RELAY_TOKEN);
        expect(output).not.toContain("BEGIN PRIVATE KEY");
      }
    }
    return { code: result.status, output, calls, steps };
  }
  return { run, saved, imported, mark: (name) => writeFileSync(join(cwd, name), "") };
}

test("dry run needs no account and never provisions credentials", (ctx) => {
  const { run, saved } = project(ctx);
  const result = run(["--dry-run"], {});
  expect(result.code).toBe(0);
  expect(result.steps).toEqual(["build", "preview"]);
  expect(result.calls[1].args).toContain("--prebuilt");
  expect(existsSync(saved)).toBe(false);
});

test("new deployment saves a private token and updates reuse it", (ctx) => {
  const { run, saved, mark } = project(ctx);
  const first = run(["--yes"]);
  expect(first.code).toBe(0);
  expect(first.steps).toEqual(["build", "preview", "search", "publish"]);
  expect(first.calls[2].args.slice(0, 5)).toEqual([
    "workers",
    "scripts",
    "search",
    "--name",
    "caffeinate-relay",
  ]);
  expect(first.output).toContain(endpoint);
  expect(statSync(saved).mode & 0o777).toBe(0o600);
  const settings = JSON.parse(readFileSync(saved, "utf8"));
  expect(settings.CAFFEINATE_RELAY_TOKEN).toMatch(/^[a-f0-9]{64}$/);
  expect(first.calls[3].secrets).toEqual(settings);
  mark("existing");
  expect(run(["--yes"]).steps).not.toContain("publish");
  const update = run(["--update", "--yes"]);
  expect(update.code).toBe(0);
  expect(update.calls.at(-1).secrets).toEqual(settings);
});

test("an update without saved or imported credentials cannot reset an existing relay", (ctx) => {
  const { run, saved, mark } = project(ctx);
  mark("existing");
  for (const flags of [["--yes"], ["--update", "--yes"]]) {
    const result = run(flags);
    expect(result.code).not.toBe(0);
    expect(result.steps).not.toContain("publish");
    expect(existsSync(saved)).toBe(false);
  }
});

test("alerts require a complete APNs file and are opt-in", (ctx) => {
  const { run, imported } = project(ctx);
  const env = { ...credentials, RELAY_SECRETS_FILE: imported };
  const token = { CAFFEINATE_RELAY_TOKEN: "cd".repeat(32) };
  writeFileSync(imported, JSON.stringify(token), { mode: 0o600 });
  expect(run(["--alerts", "--yes"], env).code).not.toBe(0);
  const settings = {
    ...token,
    APNS_TEAM_ID: "ABCDE12345",
    APNS_KEY_ID: "12345ABCDE",
    APNS_TOPIC: "com.example.test",
    APNS_ENVIRONMENT: "sandbox",
    APNS_PRIVATE_KEY: generateKeyPairSync("ec", { namedCurve: "prime256v1" }).privateKey.export({
      type: "pkcs8",
      format: "pem",
    }),
  };
  writeFileSync(imported, JSON.stringify(settings));
  expect(run(["--yes"], env).steps).not.toContain("publish");
  const result = run(["--alerts", "--yes"], env);
  expect(result.code).toBe(0);
  expect(result.calls.at(-1).secrets).toEqual(settings);
  for (const call of result.calls.filter((c) => c.step !== "search"))
    expect(call.args).toContain("alerts");
});

test("bad options and failed preflight stop before publication", (ctx) => {
  const { run, mark } = project(ctx);
  expect(run(["--unknown"]).code).not.toBe(0);
  mark("fail-preview");
  const result = run(["--yes"]);
  expect(result.code).not.toBe(0);
  expect(result.steps).toEqual(["build", "preview"]);
});

test("invalid imported credentials never reach the publish command", (ctx) => {
  const { run, imported } = project(ctx);
  const settings = { CAFFEINATE_RELAY_TOKEN: "cd".repeat(32), unexpected: "unexpected-key-value" };
  writeFileSync(imported, JSON.stringify(settings), { mode: 0o600 });
  const result = run(["--yes"], { ...credentials, RELAY_SECRETS_FILE: imported });
  expect(result.code).not.toBe(0);
  expect(result.steps).not.toContain("publish");
  expect(result.output).not.toContain(settings.CAFFEINATE_RELAY_TOKEN);
  expect(result.output).not.toContain(settings.unexpected);
});

test("failed publish does not print third-party errors containing credentials", (ctx) => {
  const { run, mark } = project(ctx);
  mark("fail-publish");
  const result = run(["--yes"]);
  expect(result.code).not.toBe(0);
  expect(result.steps.at(-1)).toBe("publish");
  expect(result.output).not.toContain(endpoint);
});
