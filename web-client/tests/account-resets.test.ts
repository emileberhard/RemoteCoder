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

function owner(storage: Storage, send: ResetSend) {
  const settled: string[] = [];
  const redemptions = new ResetRedemptions(
    storage,
    send,
    () => {},
    (provider) => settled.push(provider),
  );
  return { redemptions, settled };
}

test("a redemption stays on its gateway: a refusal fails it and an unknown outcome keeps its key", async () => {
  const calls: { hostId: string; body: unknown }[] = [];
  const storage = new MemoryStorage();
  const { redemptions, settled } = owner(storage, async (hostId, _path, body) => {
    calls.push({ hostId, body });
    return { status: 409, body: { error: { code: "reset_account_changed" } } };
  });
  await redemptions.use("claude", "acct", "Work", offer, "mini");
  expect(redemptions.snapshot.get(redemptionKey("claude", "acct"))).toEqual({
    phase: "failed",
    message: "Account changed. Refresh it before using a reset.",
  });

  const second = owner(storage, async (hostId, _path, body) => {
    calls.push({ hostId, body });
    throw new TypeError("Failed to fetch");
  });
  await second.redemptions.use("claude", "acct", "Work", offer, "linux");
  expect(calls.map((call) => call.hostId)).toEqual(["mini", "linux"]);
  expect(calls[1]?.body).toMatchObject({ idempotencyKey: expect.stringMatching(/^[0-9a-f-]{36}$/) });
  expect(second.redemptions.snapshot.get(redemptionKey("claude", "acct"))).toMatchObject({
    phase: "unconfirmed",
    message: unconfirmedMessage,
    attempt: { hostId: "linux" },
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

test("a 2xx reply without a known outcome stays unconfirmed and refreshes the account", async () => {
  for (const body of ["Reset used", { outcome: "accepted" }, null]) {
    const { redemptions, settled } = owner(new MemoryStorage(), async () => ({ status: 200, body }));
    await redemptions.use("codex", "default", "Codex", offer, "mini");
    expect(redemptions.snapshot.get(redemptionKey("codex", "default"))).toMatchObject({
      phase: "unconfirmed",
      message: unconfirmedMessage,
    });
    expect(settled).toEqual(["codex"]);
  }
});

test("an attempt is sent only after it is saved, and a full ledger refuses before sending", async () => {
  const sends: unknown[] = [];
  const send: ResetSend = async (_hostId, _path, body) => {
    sends.push(body);
    return { status: 502, body: {} };
  };
  const failing = new MemoryStorage();
  failing.setItem = () => {
    throw new Error("Quota exceeded");
  };
  const unsaved = owner(failing, send);
  await unsaved.redemptions.use("claude", "acct", "Work", offer, "mini");
  expect(unsaved.redemptions.snapshot.get(redemptionKey("claude", "acct"))).toEqual({
    phase: "failed",
    message: "Could not save reset attempt: Quota exceeded",
  });

  const storage = new MemoryStorage();
  const full = owner(storage, send);
  for (let index = 0; index < 128; index++)
    await full.redemptions.use("claude", `acct-${index}`, "Work", offer, "mini");
  expect(sends).toHaveLength(128);
  await full.redemptions.use("claude", "acct-128", "Work", offer, "mini");
  expect(sends).toHaveLength(128);
  expect(full.redemptions.snapshot.get(redemptionKey("claude", "acct-128"))).toEqual({
    phase: "failed",
    message: "Could not save reset attempt: Too many unconfirmed resets.",
  });
  expect(JSON.parse(storage.getItem("remotecoder.resetRedemptions.v1") ?? "[]")).toHaveLength(128);
});

test("Forget applies only to a refused retry, never to an unconfirmed or in-flight attempt", async () => {
  const storage = new MemoryStorage();
  let release: (value: { status: number; body: unknown }) => void = () => {};
  const { redemptions } = owner(storage, () => new Promise((resolve) => (release = resolve)));
  const using = redemptions.use("codex", "default", "Codex", offer, "mini");
  redemptions.forget("codex", "default");
  expect(redemptions.snapshot.get(redemptionKey("codex", "default"))?.phase).toBe("submitting");
  release({ status: 502, body: {} });
  await using;
  redemptions.forget("codex", "default");
  expect(redemptions.snapshot.get(redemptionKey("codex", "default"))?.phase).toBe("unconfirmed");
  const retrying = redemptions.retry("codex", "default");
  redemptions.forget("codex", "default");
  expect(redemptions.snapshot.get(redemptionKey("codex", "default"))?.phase).toBe("retrying");
  release({ status: 200, body: { outcome: "refused" } });
  await retrying;
  redemptions.forget("codex", "default");
  expect(redemptions.snapshot.get(redemptionKey("codex", "default"))?.phase).toBe("failed");
  expect(storage.getItem("remotecoder.resetRedemptions.v1")).toBe("[]");
});
