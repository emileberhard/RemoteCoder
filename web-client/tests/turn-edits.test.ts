import { afterEach, expect, test } from "bun:test";
import fixture from "../../protocol-fixtures/changes/turn-edits.json";
import { type TurnEdits, turnEdits } from "../src/protocol/boundary";
import { newestTurnEdits } from "../src/workspace/change-footprint";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("turn edits decode every shared record and reject a file outside its checkouts", () => {
  for (const record of Object.values(fixture)) expect(turnEdits(record)).toEqual(record as TurnEdits);
  expect(() => turnEdits({ ...fixture.twoFiles, checkouts: [] })).toThrow();
});

test("a conversation takes a turn's edits from history and keeps only newer updates", async () => {
  const { workspace, harness } = await setup();
  const { turnId } = fixture.twoFiles;
  harness.handler = (method) =>
    method === "thread/items/list"
      ? {
          data: [
            {
              turnId,
              isComplete: true,
              rcTurnEdits: fixture.twoFiles,
              item: { type: "agentMessage", id: "answer", text: "Done" },
            },
          ],
          nextCursor: null,
        }
      : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const edits = () => workspace.selectedConversation?.edits.get(turnId);
  expect(edits()).toEqual(fixture.twoFiles as TurnEdits);
  const undone = { ...fixture.undone, turnId, revision: fixture.twoFiles.revision + 1 };
  harness.emit("edits/updated", { threadId: "shared", edits: undone });
  harness.emit("edits/updated", { threadId: "shared", edits: fixture.twoFiles });
  expect(edits()).toEqual(undone as TurnEdits);
});

test("the pill follows the newest turn and hides once that turn changed nothing", async () => {
  const { workspace, harness } = await setup();
  const entry = (turnId: string, id: string, rcTurnEdits?: object) => ({
    turnId,
    isComplete: true,
    ...(rcTurnEdits ? { rcTurnEdits: { ...rcTurnEdits, turnId } } : {}),
    item: { type: "agentMessage", id, text: "Done" },
  });
  harness.handler = (method) =>
    method === "thread/items/list"
      ? { data: [entry("newer", "b"), entry("older", "a", fixture.twoFiles)], nextCursor: null }
      : undefined;
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const shown = () => {
    const conversation = workspace.selectedConversation;
    return conversation && newestTurnEdits(conversation)?.revision;
  };
  expect(shown()).toBeUndefined();
  const update = (record: object, revision: number) =>
    harness.emit("edits/updated", { threadId: "shared", edits: { ...record, turnId: "newer", revision } });
  update(fixture.twoFiles, 1);
  expect(shown()).toBe(1);
  update(fixture.undone, 2);
  expect(shown()).toBeUndefined();
  update({ ...fixture.undone, complete: false }, 3);
  expect(shown()).toBe(3);
});
