import { afterEach, expect, test } from "bun:test";
import { modelImpaired, providerHealth, providerWarning } from "../src/workspace/provider-health";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const unavailable = { codex: { state: "unavailable", reason: "Codex app-server is not running" } };

test("absent or malformed health stays unknown, and only complete entries decode", () => {
  expect(providerHealth(undefined)).toBeUndefined();
  expect(providerHealth([])).toBeUndefined();
  const health = providerHealth({
    codex: { state: "fallback", reason: "Signed out", fallback: "copilot" },
    claude: { state: "unavailable" },
    antigravity: { state: "ready" },
  });
  expect(health?.get("codex")).toEqual({ state: "fallback", route: "copilot", reason: "Signed out" });
  expect(health?.has("claude")).toBe(false);
  expect(providerWarning(health, { provider: "codex" }, true)).toBe("New chats run on Copilot");
  expect(providerWarning(health, { provider: "codex" }, false)).toBe("Signed out");
  expect(modelImpaired(health, { provider: "codex", modelProvider: "copilot" })).toBe(false);
});

test("a new chat moves to a working provider while Codex is unavailable and shows why", async () => {
  const { workspace, harness } = await setup();
  expect(workspace.draft.provider).toBe("codex");
  harness.emit("gateway/providerHealth", { providers: unavailable });
  expect(workspace.draft.provider).toBe("claude");
  const choice = workspace
    .choices()
    .find((entry) => entry.id === workspace.draft.model && entry.provider === "claude");
  expect(workspace.providerNotice(choice)).toBe("Codex app-server is not running");
  const codex = workspace.choices().find((entry) => entry.provider === "codex");
  if (!codex) throw new Error("Missing Codex choice");
  expect(workspace.modelImpaired(codex)).toBe(true);
  harness.emit("gateway/providerHealth", { providers: { codex: { state: "ready" } } });
  expect(workspace.draft.provider).toBe("codex");
  expect(workspace.modelImpaired(codex)).toBe(false);
});

test("a model the user chose stays when health changes", async () => {
  const { workspace, harness } = await setup();
  const codex = workspace.choices().find((entry) => entry.provider === "codex");
  await workspace.chooseModel(codex);
  harness.emit("gateway/providerHealth", { providers: unavailable });
  expect(workspace.draft.provider).toBe("codex");
  expect(workspace.providerNotice(codex)).toBe("Codex app-server is not running");
});
