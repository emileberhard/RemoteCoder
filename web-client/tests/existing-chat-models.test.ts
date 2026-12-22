import { afterEach, expect, test } from "bun:test";
import { RpcError } from "../src/gateway";
import { conversationHeader } from "../src/workspace/conversation-header";
import {
  conversationProviderChoices,
  conversationRouteName,
  offersConversationRoute,
} from "../src/workspace/router-routes";
import { cleanupWorkspaces, header, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const COPILOT = "copilot/gpt-6.2-sol";
const selection = (model: string) => ({
  provider: "codex",
  model,
  effort: "high",
  route: null,
  serviceTier: null,
  summary: null,
});
const chat = (model: string) => ({
  threadId: "chat",
  cwd: "/workspace",
  revision: 4,
  observationMode: "gateway",
  switched: true,
  actions: ["switch", "start"],
  active: null,
  selection: selection(model),
});
const listedModel = (id: string, extra = {}) => ({
  id,
  model: id,
  displayName: id,
  description: "",
  hidden: false,
  isDefault: false,
  inputModalities: ["text"],
  supportedReasoningEfforts: [{ reasoningEffort: "high", description: "" }],
  defaultReasoningEffort: "high",
  additionalSpeedTiers: [],
  serviceTiers: [],
  upgrade: null,
  ...extra,
});

async function openChat(model: string, save: (params: Record<string, unknown>) => unknown) {
  const { workspace, harness } = await setup();
  harness.handler = (method, params) => {
    if (method === "thread/list")
      return { data: [{ ...header("chat"), rcConversation: chat(model) }], nextCursor: null };
    if (method === "conversation/resolve") return chat(model);
    if (method === "conversation/settings/update") return save(params);
    if (method === "model/list")
      return {
        data: [
          listedModel("test-model"),
          listedModel(COPILOT, {
            modelProvider: "copilot",
            modelProviderName: "Copilot",
            agentProvider: "codex",
          }),
        ],
        nextCursor: null,
      };
  };
  harness.emit("daemon/ready", { capabilities: { conversationSwitching: true } });
  await workspace.retryModelSettings();
  await workspace.refreshHost("mini");
  await workspace.selectConversation({ hostId: "mini", threadId: "chat" });
  const choice = (id: string) => workspace.choices().find((entry) => entry.id === id);
  return { workspace, choice };
}

for (const [current, next, notice] of [
  ["test-model", COPILOT, "Runs on Copilot"],
  [COPILOT, "test-model", undefined],
] as const)
  test(`a chat on ${current} saves ${next} without naming an inference route`, async () => {
    const saves: Record<string, unknown>[] = [];
    const { workspace, choice } = await openChat(current, (params) => {
      saves.push(params);
      return { status: "saved", conversation: { ...chat(next), revision: 5 } };
    });
    await workspace.chooseModel(choice(next));
    expect(saves).toHaveLength(1);
    expect(saves[0]?.selection).toEqual({
      provider: "codex",
      model: next,
      effort: "high",
      serviceTier: null,
      summary: null,
    });
    expect(workspace.draft.model).toBe(next);
    expect(workspace.providerNotice(choice(next))).toBe(notice);
  });

test("a refused choice puts the saved model back in the picker", async () => {
  const { workspace, choice } = await openChat("test-model", () => {
    throw new RpcError("refused", -32602);
  });
  await workspace.chooseModel(choice(COPILOT));
  expect(workspace.draft.model).toBe("test-model");
  expect(workspace.settingsFeedback).toMatchObject({ kind: "failure" });
});

test("a switched chat shows its own inference route while its model can use one", () => {
  const choices = conversationProviderChoices({
    routes: { claude_chat: "subscription" },
    route_options: { codex: [{ id: "subscription", name: "ChatGPT" }], claude: [], gemini: [] },
  });
  const thread = (actions: string[]) =>
    conversationHeader(
      {
        ...header("claude_chat"),
        rcConversation: { ...chat("test-model"), threadId: "claude_chat", actions },
      },
      "claude",
    );
  expect(conversationRouteName(choices, thread(["switch", "route"]))).toBe("ChatGPT");
  expect(offersConversationRoute(choices, thread(["switch", "route"]))).toBe(true);
  expect(conversationRouteName(choices, thread(["switch"]))).toBeUndefined();
  expect(offersConversationRoute(choices, thread(["switch"]))).toBe(false);
});
