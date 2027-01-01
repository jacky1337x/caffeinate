// One-command setup from the relay source checkout.
// Build with no Cloudflare credentials, then publish only that checked build.
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { createInterface } from "node:readline/promises";
import { Writable } from "node:stream";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const cf = join(root, "node_modules/.bin/cf");
const worker = "caffeinate-relay";
const flags = new Set(process.argv.slice(2));
const mode = flags.has("--alerts") ? "alerts" : "production";
const usage = "npm run deploy -- [--dry-run] [--alerts] [--update] [--yes]";
const dryRun = flags.has("--dry-run") || process.env.npm_config_dry_run === "true";

class SetupError extends Error {}
function stop(message) {
  throw new SetupError(message);
}

async function ask(label, hidden = false) {
  if (!process.stdin.isTTY || !process.stdout.isTTY) {
    stop(
      "Use an interactive terminal or set CLOUDFLARE_ACCOUNT_ID and pass --yes for unattended deployment.",
    );
  }
  const output = hidden
    ? new Writable({
        write(_chunk, _encoding, next) {
          next();
        },
      })
    : process.stdout;
  const input = createInterface({ input: process.stdin, output, terminal: true, historySize: 0 });
  try {
    if (hidden) process.stdout.write(label);
    return (await input.question(hidden ? "" : label)).trim();
  } finally {
    input.close();
    if (hidden) process.stdout.write("\n");
  }
}

const local = { ...process.env };
for (const key of Object.keys(local)) {
  if (
    /^(CLOUDFLARE_|WRANGLER_|APNS_|CF_API_|RELAY_SECRETS_FILE$|CAFFEINATE_RELAY_TOKEN$|CAFFEINATE_ISSUER_KEY$)/.test(
      key,
    )
  )
    delete local[key];
}

function run(command, args, message, env = local) {
  // Never forward CLI output from the authenticated steps: it can include
  // account metadata, service bindings, paths or API error responses.
  const result = spawnSync(command, args, {
    cwd: root,
    env,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
    maxBuffer: 8 * 1024 * 1024,
  });
  if (result.status !== 0) stop(message);
  return result.stdout;
}

function build() {
  if (!existsSync(cf)) {
    console.log("Installing the locked dependencies with npm ci…");
    run(
      "npm",
      ["ci", "--include=dev", "--no-audit", "--no-fund"],
      "Installation failed. Check the Node.js version and run npm ci.",
    );
  }
  console.log(`Checking ${worker} (${mode}) locally…`);
  run(
    cf,
    ["build", "--mode", mode],
    "Build failed. Run npm ci and npm run build to check the project.",
  );
  const output = join(root, ".cloudflare/output/v1");
  const config = JSON.parse(readFileSync(join(output, "config.json"), "utf8"));
  const project = JSON.parse(
    readFileSync(join(output, "workers/default/worker.config.json"), "utf8"),
  );
  if (
    project.name !== worker ||
    config.buildContext?.mode !== mode ||
    config.settings?.accountId ||
    project.env?.RELAYS?.worker !== worker ||
    project.env?.WATCHES?.worker !== worker ||
    project.env?.CONTACT_ALERTS?.value !== (mode === "alerts" ? "enabled" : "disabled")
  ) {
    stop("Unexpected build target or mode. Review cloudflare.config.ts before publishing.");
  }
  run(
    cf,
    ["deploy", "--dry-run", "--prebuilt", "--mode", mode],
    "cf deploy --dry-run failed. No upload was attempted.",
  );
}

function existsOnAccount(auth) {
  const result = run(
    cf,
    ["workers", "scripts", "search", "--name", worker, "--per-page", "100"],
    "Could not check existing Workers. Verify the account ID, API Token or cf login and Workers permissions.",
    auth,
  );
  let rows;
  try {
    rows = JSON.parse(result);
  } catch {
    /* stop below */
  }
  if (!Array.isArray(rows) || rows.some((row) => typeof row?.script_name !== "string")) {
    stop("Could not identify the current Worker. Check cf workers scripts search before retrying.");
  }
  if (rows.some((row) => row.script_name === worker || row.service_name === worker)) return true;
  if (rows.length >= 100) stop("Worker search is incomplete. Check the target in Cloudflare.");
  return false;
}

function serviceCredentials(file, existing, external) {
  if (!existsSync(file)) {
    if (external || existing || mode === "alerts") {
      stop(
        "Set RELAY_SECRETS_FILE to the original private JSON file. Updates must reuse the relay token. Alerts also require APNs credentials.",
      );
    }
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    const token = randomBytes(32).toString("hex");
    writeFileSync(file, JSON.stringify({ CAFFEINATE_RELAY_TOKEN: token }) + "\n", {
      flag: "wx",
      mode: 0o600,
    });
  }
  const stat = lstatSync(file);
  if (!stat.isFile() || stat.mode & 0o077 || stat.size > 16384) {
    stop("Use a private, regular JSON file (chmod 600) for the relay credentials.");
  }
  let fields;
  try {
    fields = JSON.parse(readFileSync(file, "utf8"));
  } catch {
    stop("Invalid relay credentials JSON.");
  }
  const keys = ["CAFFEINATE_RELAY_TOKEN"];
  if (mode === "alerts")
    keys.push("APNS_ENVIRONMENT", "APNS_TOPIC", "APNS_TEAM_ID", "APNS_KEY_ID", "APNS_PRIVATE_KEY");
  if (
    !fields ||
    Object.keys(fields).length !== keys.length ||
    keys.some((k) => typeof fields[k] !== "string") ||
    !/^[A-Za-z0-9_-]{32,128}$/.test(fields.CAFFEINATE_RELAY_TOKEN)
  ) {
    stop(
      "Check RELAY_SECRETS_FILE. Use only the fields for this mode in README.md. Never include a Cloudflare API Token.",
    );
  }
  if (
    mode === "alerts" &&
    (!["production", "sandbox"].includes(fields.APNS_ENVIRONMENT) ||
      !/^[A-Z0-9]{10}$/.test(fields.APNS_TEAM_ID) ||
      !/^[A-Z0-9]{10}$/.test(fields.APNS_KEY_ID) ||
      !/^[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*$/.test(fields.APNS_TOPIC) ||
      !fields.APNS_PRIVATE_KEY.trim().startsWith("-----BEGIN PRIVATE KEY-----") ||
      !fields.APNS_PRIVATE_KEY.trim().endsWith("-----END PRIVATE KEY-----"))
  ) {
    stop("Check the APNs settings in RELAY_SECRETS_FILE before deploying with --alerts.");
  }
  return fields;
}

function reportEndpoint(report) {
  // cf 1.4 appends a structured deployment record. Do not infer an endpoint
  // from preview URLs or from the account ID if that record is unavailable.
  if (existsSync(report)) {
    for (const line of readFileSync(report, "utf8").split("\n")) {
      let record;
      try {
        record = JSON.parse(line);
      } catch {
        continue;
      }
      if (
        record.type !== "deploy" ||
        record.worker_name !== worker ||
        !record.version_id ||
        !Array.isArray(record.targets)
      )
        continue;
      for (const target of record.targets) {
        if (
          typeof target === "string" &&
          /^https:\/\/caffeinate-relay\.[a-z0-9-]+\.workers\.dev\/?$/i.test(target)
        ) {
          console.log(`Relay URL: wss://${new URL(target).hostname}/v1/relay`);
          return;
        }
      }
    }
  }
  console.log(
    "No workers.dev endpoint confirmed. Check the active domain in Cloudflare and use wss://<domain>/v1/relay.",
  );
}

async function main() {
  if (flags.has("--help")) return console.log(usage);
  if ([...flags].some((f) => !["--alerts", "--update", "--yes", "--dry-run"].includes(f)))
    stop(usage);
  build();
  if (dryRun) return console.log("Dry run passed. No Cloudflare account access or deployment.");
  if (flags.has("--yes") && !process.env.CLOUDFLARE_ACCOUNT_ID)
    stop("Set CLOUDFLARE_ACCOUNT_ID before using --yes.");
  const account = (
    process.env.CLOUDFLARE_ACCOUNT_ID || (await ask("Cloudflare Account ID: "))
  ).toLowerCase();
  if (!/^[a-f0-9]{32}$/.test(account)) stop("Use the 32-character Cloudflare Account ID.");
  const auth = { ...local, CLOUDFLARE_ACCOUNT_ID: account };
  if (process.env.CLOUDFLARE_AUTH_PROFILE)
    auth.CLOUDFLARE_AUTH_PROFILE = process.env.CLOUDFLARE_AUTH_PROFILE;
  const token =
    process.env.CLOUDFLARE_API_TOKEN ||
    (flags.has("--yes")
      ? ""
      : await ask("Cloudflare API Token (hidden, Enter for existing cf login): ", true));
  if (token) auth.CLOUDFLARE_API_TOKEN = token;
  const existing = existsOnAccount(auth);
  if (existing && !flags.has("--update"))
    stop(
      "Worker already exists. Check its traffic and original credentials before using --update.",
    );
  if (!existing && flags.has("--update"))
    stop("Worker not found. Check the account before creating a new deployment.");
  const external = process.env.RELAY_SECRETS_FILE;
  const file = external
    ? resolve(external)
    : join(homedir(), ".config/caffeinate/relay", account, mode + ".json");
  console.log(
    `${existing ? "Update" : "Create"} ${worker} on ${account} · ${mode} · 100% traffic. Cloudflare charges may apply.`,
  );
  if (existing && mode === "production")
    console.log("Relay only: this update disables iPhone alerts.");
  if (!flags.has("--yes") && !/^y(es)?$/i.test(await ask("Deploy / 确认发布? [y/N] ")))
    return console.log("Cancelled.");
  const secrets = serviceCredentials(file, existing, Boolean(external));
  if (token && token === secrets.CAFFEINATE_RELAY_TOKEN)
    stop("The Cloudflare API Token and relay token must be different.");
  const dir = mkdtempSync(join(tmpdir(), "caffeinate-deploy-"));
  try {
    const input = join(dir, "secrets.json");
    const report = join(dir, "result.ndjson");
    writeFileSync(input, JSON.stringify(secrets), { flag: "wx", mode: 0o600 });
    console.log(`Private relay credentials: ${file}`);
    run(
      cf,
      ["deploy", "--prebuilt", "--mode", mode, "--secrets-file", input],
      "Deployment not confirmed. Check the Worker in Cloudflare before retrying. Keep your existing relay token.",
      { ...auth, WRANGLER_OUTPUT_FILE_PATH: report },
    );
    reportEndpoint(report);
    console.log(
      "On Mac, open Caffeinate → Network & Relay. Use CAFFEINATE_RELAY_TOKEN from the private file, not the Cloudflare API Token.",
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

main().catch((error) => {
  console.error(
    error instanceof SetupError
      ? error.message
      : "Deployment stopped. Check the project files and local permissions.",
  );
  process.exitCode = 1;
});
