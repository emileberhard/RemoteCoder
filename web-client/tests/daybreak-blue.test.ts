import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, model, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("a Daybreak Blue model is marked and its turns request the cyber access program", async () => {
  const { workspace, harness } = await setup();
  const cyber = { ...model, availableAccessPrograms: { cyber: ["standard", "daybreakBlue"] } };
  harness.handler = (method, params) => {
    if (method === "model/list") return { data: [cyber], nextCursor: null };
    if (method === "turn/start") return { turn: { id: "turn-1", status: "inProgress" } };
    if (method === "thread/resume") return { thread: { id: params.threadId } };
  };
  harness.calls = [];
  await workspace.retryModelSettings();
  const choice = workspace.choices().find((entry) => entry.id === model.id);
  expect(choice?.daybreakBlue).toBe(true);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ text: "Scan this" });
  await workspace.send();
  const start = harness.calls.find((call) => call.method === "turn/start")?.params;
  expect(start?.cyberAccessProgram).toBe("daybreakBlue");
});

test("models without Daybreak Blue send no cyber access program", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method, params) => {
    if (method === "turn/start") return { turn: { id: "turn-1", status: "inProgress" } };
    if (method === "thread/resume") return { thread: { id: params.threadId } };
  };
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ text: "Hello" });
  await workspace.send();
  expect(harness.calls.find((call) => call.method === "turn/start")?.params).not.toHaveProperty(
    "cyberAccessProgram",
  );
});
