import { afterEach, expect, test } from "bun:test";
import { cleanupWorkspaces, header, model, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("only a Daybreak Blue model is marked and has its turns request the cyber access program", async () => {
  const { workspace, harness } = await setup();
  const catalog: unknown[] = [model];
  harness.handler = (method, params) => {
    if (method === "model/list") return { data: catalog, nextCursor: null };
    if (method === "turn/start") return { turn: { id: "turn-1", status: "inProgress" } };
    if (method === "thread/read" || method === "thread/resume")
      return { thread: header(String(params.threadId)) };
  };
  const send = async (text: string) => {
    harness.calls = [];
    workspace.updateDraft({ text });
    await workspace.send();
    return harness.calls.find((call) => call.method === "turn/start")?.params;
  };
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const plain = await send("Hello");
  expect(plain).toMatchObject({ threadId: "shared" });
  expect(plain).not.toHaveProperty("cyberAccessProgram");
  harness.emit("turn/completed", { threadId: "shared", turn: { id: "turn-1", status: "completed" } });
  catalog[0] = { ...model, availableAccessPrograms: { cyber: ["standard", "daybreakBlue"] } };
  await workspace.refreshModelCatalog();
  expect(workspace.choices().find((entry) => entry.id === model.id)?.daybreakBlue).toBe(true);
  expect((await send("Scan this"))?.cyberAccessProgram).toBe("daybreakBlue");
});
