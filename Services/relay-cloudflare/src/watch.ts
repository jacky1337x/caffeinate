import { DurableObject } from "cloudflare:workers";
import { sendAlert, type APNsEnv } from "./apns";

interface WatchEnv extends APNsEnv {
  CAFFEINATE_RELAY_TOKEN: string;
  CONTACT_ALERTS?: string;
}

export async function tenantID(token: string): Promise<string> {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
  return Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export type Action = "inspect" | "subscribe" | "refresh" | "beat" | "cancel";
export interface Command {
  action: Action;
  id?: string;
  deviceToken?: string;
}

export interface Subscription {
  id: string;
  token: string;
  tenant: string;
  lastBeat?: number;
  expires: number;
  incident?: string;
}

export const timeout = 180_000;
const day = 86_400_000;

export function nextDeadline(state: Subscription): number {
  return state.lastBeat === undefined || state.incident ? state.expires : state.lastBeat + timeout;
}

// A refresh cannot subscribe. A stale cancellation or heartbeat cannot affect
// another subscription, even if the same pair later enables alerts again.
function update(
  state: Subscription | undefined,
  cmd: Command,
  now: number,
  tenant?: string,
): Subscription | undefined {
  if (state && state.expires <= now) state = undefined;
  if (cmd.action === "subscribe" && cmd.id !== state?.id) {
    return { id: cmd.id!, token: cmd.deviceToken!, tenant: tenant!, expires: now + day };
  }
  if (!state || state.id !== cmd.id) return state;
  switch (cmd.action) {
    case "cancel":
      return undefined;
    case "subscribe":
    case "refresh":
      return { ...state, token: cmd.deviceToken! };
    case "beat":
      return {
        id: state.id,
        token: state.token,
        tenant: state.tenant,
        lastBeat: now,
        expires: now + 7 * day,
      };
    case "inspect":
      return state;
  }
}

// One opaque observation ID per pair. No event history or device status.
// Synchronous KV on the SQLite object keeps state + alarm writes in one turn.
export class Watch extends DurableObject<WatchEnv> {
  private async save(state: Subscription | undefined) {
    const storage = this.ctx.storage;
    if (state) {
      storage.kv.put("watch", state);
      await storage.setAlarm(nextDeadline(state));
    } else {
      storage.kv.delete("watch");
      await storage.deleteAlarm();
    }
  }

  async apply(cmd: Command): Promise<{ id: string; active: boolean } | null> {
    const tenant =
      cmd.action === "subscribe" ? await tenantID(this.env.CAFFEINATE_RELAY_TOKEN) : undefined;
    const old = this.ctx.storage.kv.get<Subscription>("watch");
    const state = update(old, cmd, Date.now(), tenant);
    if (old !== state) await this.save(state);
    if (!state || (cmd.id && cmd.id !== state.id)) return null;
    return { id: state.id, active: state.lastBeat !== undefined };
  }

  async alarm(): Promise<void> {
    // A deployment may have disabled alerts or rotated its access token
    // while this instance was dormant. Never deliver for an old tenant.
    const tenant =
      this.env.CAFFEINATE_RELAY_TOKEN && (await tenantID(this.env.CAFFEINATE_RELAY_TOKEN));
    const current = () => this.ctx.storage.kv.get<Subscription>("watch");
    const state = current();
    if (!state) return;
    const now = Date.now();
    if (state.expires <= now || this.env.CONTACT_ALERTS !== "enabled" || state.tenant !== tenant)
      return this.save(undefined);
    if (nextDeadline(state) > now) {
      await this.ctx.storage.setAlarm(nextDeadline(state));
      return;
    }
    // Commit the incident before external I/O. At most one delivery attempt
    // per outage, including when the alarm is retried following a restart.
    const incident = crypto.randomUUID();
    await this.save({ ...state, incident });
    await this.ctx.storage.sync();
    if (current()?.incident !== incident) return;
    const result = await sendAlert(this.env, state.token, incident);
    const after = current();
    if (result === "invalid" && after?.incident === incident && after.token === state.token) {
      await this.save(undefined);
    }
  }
}
