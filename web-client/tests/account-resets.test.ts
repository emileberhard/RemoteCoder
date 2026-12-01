import { expect, test } from "bun:test";
import {
  parseResets,
  ResetRedemptions,
  type ResetSend,
  redemptionKey,
  unconfirmedMessage,
} from "../src/workspace/account-resets";
import { MemoryStorage } from "./fixtures/workspace";

const offer = { id: "offer-1", title: "Weekly reset", remaining: 1, expiresAt: null };

function owner(storage: Storage, send: ResetSend, connected: readonly string[] = ["mini", "linux"]) {
  const settled: string[] = [];
  const redemptions = new ResetRedemptions(
    storage,
    () => ["mini", "linux"],
    (hostId) => connected.includes(hostId),
    send,
    () => {},
    (provider) => settled.push(provider),
  );
  return { redemptions, settled };
}

test("an unconfirmed redemption fails over with the same key and a later refusal never downgrades it", async () => {
  const calls: { hostId: string; body: unknown }[] = [];
  const storage = new MemoryStorage();
  const { redemptions, settled } = owner(storage, async (hostId, _path, body) => {
    calls.push({ hostId, body });
    if (hostId === "linux") throw new TypeError("Failed to fetch");
    return { status: 409, body: { error: { code: "reset_account_changed" } } };
  });
  await redemptions.use("claude", "acct", "Work", offer, "mini");
  expect(calls.map((call) => call.hostId)).toEqual(["mini"]);
  expect(redemptions.snapshot.get(redemptionKey("claude", "acct"))).toEqual({
    phase: "failed",
    message: "Account changed. Refresh it before using a reset.",
  });

  const second = owner(storage, async (hostId, _path, body) => {
    calls.push({ hostId, body });
    if (hostId === "mini") return { status: 500, body: {} };
    return { status: 409, body: { error: { code: "reset_account_changed" } } };
  });
  await second.redemptions.use("claude", "acct", "Work", offer, "mini");
  const keys = calls.slice(1).map((call) => (call.body as { idempotencyKey: string }).idempotencyKey);
  expect(calls.slice(1).map((call) => call.hostId)).toEqual(["mini", "linux"]);
  expect(new Set(keys).size).toBe(1);
  expect(keys[0]).toMatch(/^[0-9a-f-]{36}$/);
  expect(second.redemptions.snapshot.get(redemptionKey("claude", "acct"))).toMatchObject({
    phase: "unconfirmed",
    message: unconfirmedMessage,
  });
  expect(second.settled).toEqual(["claude"]);
  expect(settled).toEqual([]);
});

test("a restored attempt retries with its original key and a refused retry offers Forget", async () => {
  const storage = new MemoryStorage();
  const bodies: unknown[] = [];
  const first = owner(storage, async (_hostId, _path, body) => {
    bodies.push(body);
    return { status: 502, body: { error: { code: "upstream_timeout" } } };
  });
  await first.redemptions.use("codex", "default", "Codex", offer, "mini");

  const restored = owner(storage, async (_hostId, _path, body) => {
    bodies.push(body);
    return { status: 200, body: { outcome: "refused", reason: "cooldown" } };
  });
  expect(restored.redemptions.snapshot.get(redemptionKey("codex", "default"))?.phase).toBe("unconfirmed");
  await restored.redemptions.retry("codex", "default");
  expect(bodies.at(-1)).toEqual(bodies[0]);
  expect(bodies[0]).toMatchObject({ resetId: "offer-1", generation: 1 });
  expect(restored.redemptions.snapshot.get(redemptionKey("codex", "default"))).toMatchObject({
    phase: "retryRefused",
    message: "Reset is cooling down. Try again later. The original outcome is still unknown.",
  });
  restored.redemptions.forget("codex", "default");
  expect(owner(storage, async () => ({ status: 200, body: {} })).redemptions.snapshot.size).toBe(0);
});

test("a known reset outcome completes and malformed reset documents read as unavailable", async () => {
  const { redemptions, settled } = owner(new MemoryStorage(), async () => ({
    status: 200,
    body: { outcome: "reset" },
  }));
  await redemptions.use("claude", "acct", "Work", offer, "linux");
  expect(redemptions.snapshot.get(redemptionKey("claude", "acct"))).toEqual({
    phase: "completed",
    message: "Reset used",
  });
  expect(settled).toEqual(["claude"]);
  expect(parseResets({ state: "known", offers: [{ id: 3 }] })).toEqual({
    state: "unavailable",
    offers: null,
    error: "upstream_unavailable",
  });
  expect(parseResets(null)).toBeUndefined();
});
