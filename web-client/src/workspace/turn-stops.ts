import { RequestTimeout, RpcError } from "../gateway";
import { type Address, addressKey } from "../protocol/boundary";

export type StopState = "hidden" | "ready" | "stopping";
export type StopFailure = { key: string; message: string };

type Stopping = { turnId: string; acknowledgedAt?: number };

export class TurnStops {
  private readonly stopping = new Map<string, Stopping>();
  private failure?: StopFailure;
  private clock = 0;

  get now() {
    return this.clock;
  }
  state(address: Address, activeTurnId: string | null | undefined): StopState {
    if (typeof activeTurnId !== "string") return "hidden";
    return this.stopping.get(addressKey(address))?.turnId === activeTurnId ? "stopping" : "ready";
  }
  failureFor(address: Address | undefined) {
    return address && this.failure?.key === addressKey(address) ? this.failure.message : undefined;
  }
  begin(address: Address, turnId: string, running: (key: string) => string | null | undefined) {
    const key = addressKey(address);
    if (this.stopping.get(key)?.turnId === turnId) return false;
    for (const [other, entry] of this.stopping)
      if (running(other) !== entry.turnId) this.stopping.delete(other);
    this.stopping.set(key, { turnId });
    if (this.failure?.key === key) this.failure = undefined;
    return true;
  }
  acknowledge(address: Address, turnId: string) {
    const entry = this.stopping.get(addressKey(address));
    if (entry?.turnId === turnId) entry.acknowledgedAt = ++this.clock;
  }
  release(address: Address, turnId: string) {
    const key = addressKey(address);
    if (this.stopping.get(key)?.turnId === turnId) this.stopping.delete(key);
  }
  fail(address: Address, error: unknown) {
    this.failure = { key: addressKey(address), message: stopFailureMessage(error) };
  }
  dismissFailure() {
    this.failure = undefined;
  }
  reopen(address: Address, turnId: string, requestedAt: number, stillRunning: boolean) {
    const entry = this.stopping.get(addressKey(address));
    if (!entry || entry.turnId !== turnId || entry.acknowledgedAt === undefined) return;
    if (stillRunning && requestedAt >= entry.acknowledgedAt) this.release(address, turnId);
  }
}

export function stopTurnNotRunning(error: unknown) {
  return (
    error instanceof RpcError &&
    typeof error.data === "object" &&
    error.data !== null &&
    (error.data as Record<string, unknown>).kind === "turnNotRunning"
  );
}

function stopFailureMessage(error: unknown) {
  if (error instanceof RpcError) return `Couldn't stop the agent: ${error.message}`;
  if (error instanceof RequestTimeout)
    return "The gateway didn't confirm the Stop, so the agent may still be running.";
  return "Couldn't reach the gateway, so the agent may still be running.";
}
