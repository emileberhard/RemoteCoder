import { afterEach, expect, test } from "bun:test";
import { draftHasContent } from "../src/workspace/composer-draft-store";
import { pasteToken } from "../src/workspace/composer-pastes";
import { userMessageText } from "../src/workspace/user-message-text";
import { pinContexts, pinnedVisual, unpinnedVisual, type VisualPin } from "../src/workspace/visual-context";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

const first = "a".repeat(64);
const second = "b".repeat(64);
const pin = (title: string, version: string, selector: string, label = selector): VisualPin => ({
  title,
  version,
  label,
  selector,
});

test("pins follow the native limits and a newer version replaces a visual's older pins", () => {
  let pins = pinnedVisual([], pin("Plan", first, "#a", `  ${"x".repeat(100)}\n`));
  expect(pins[0]?.label).toBe("x".repeat(80));
  pins = pinnedVisual(pins, pin("Plan", first, "#a"));
  expect(pins).toHaveLength(1);
  pins = pinnedVisual(pins, pin("Chart", first, "#c"));
  pins = pinnedVisual(pins, pin("Plan", second, "#b"));
  expect(pins.map((entry) => [entry.title, entry.version])).toEqual([
    ["Chart", first],
    ["Plan", second],
  ]);
  for (const index of [2, 3, 4, 5, 6, 7, 8, 9]) pins = pinnedVisual(pins, pin("Plan", second, `#p${index}`));
  expect(() => pinnedVisual(pins, pin("Plan", second, "#tenth"))).toThrow("nine pins");
  pins = pinnedVisual(pinnedVisual(pins, pin("Three", first, "#t")), pin("Four", first, "#f"));
  expect(() => pinnedVisual(pins, pin("Five", first, "#v"))).toThrow("four visuals");
  expect(unpinnedVisual(pins, "Plan", "#b").filter((entry) => entry.title === "Plan")).toHaveLength(8);
  expect(unpinnedVisual(pins, "Plan").some((entry) => entry.title === "Plan")).toBe(false);
});

test("pin contexts decode with numbered pins, errors and saved state", () => {
  const text = pinContexts([pin("Plan", second, "#a", "Total"), pin("Plan", second, "#b", "Rows")], () => ({
    errors: ["boom"],
    state: { revision: 3, path: "/state.json" },
  }));
  expect(userMessageText(`Look\n\n${text}`).visualContexts).toEqual([
    {
      title: "Plan",
      version: second,
      open: false,
      sent: false,
      pins: [
        { n: 1, label: "Total", selector: "#a" },
        { n: 2, label: "Rows", selector: "#b" },
      ],
      errors: ["boom"],
      state: { revision: 3, path: "/state.json" },
    },
  ]);
});

test("a draft's pins travel with the message and clear when it is accepted", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => (method === "turn/start" ? { turn: { id: "new-turn" } } : undefined);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  expect(await workspace.storesVisualState("mini")).toBe(true);
  workspace.updateDraft({ text: "Why is this red?", visualPins: [pin("Plan", first, "#total", "Total")] });
  await workspace.send();
  const input = harness.calls.find((call) => call.method === "turn/start")?.params.input as {
    text: string;
  }[];
  const message = userMessageText(input[0]?.text ?? "");
  expect(message.body).toBe("Why is this red?");
  expect(message.visualContexts).toMatchObject([
    { title: "Plan", version: first, sent: false, pins: [{ n: 1, label: "Total", selector: "#total" }] },
  ]);
  expect(workspace.draft.visualPins).toBeUndefined();
});

test("pins alone make a sendable message", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => (method === "turn/start" ? { turn: { id: "new-turn" } } : undefined);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  workspace.updateDraft({ visualPins: [pin("Plan", first, "#total", "Total")] });
  expect(draftHasContent(workspace.draft)).toBe(true);
  await workspace.send();
  const input = harness.calls.find((call) => call.method === "turn/start")?.params.input as {
    text: string;
  }[];
  expect(userMessageText(input[0]?.text ?? "").visualContexts[0]?.pins).toHaveLength(1);
});

test("pins and pasted-text chips travel together in one message", async () => {
  const { workspace, harness } = await setup();
  harness.handler = (method) => (method === "turn/start" ? { turn: { id: "new-turn" } } : undefined);
  await workspace.selectConversation({ hostId: "mini", threadId: "shared" });
  const paste = { id: crypto.randomUUID(), token: 1, text: "line\n".repeat(400) };
  workspace.updateDraft({
    text: `Explain ${pasteToken(paste)}`,
    pastes: [paste],
    visualPins: [pin("Plan", first, "#total", "Total")],
  });
  await workspace.send();
  const input = harness.calls.find((call) => call.method === "turn/start")?.params.input as {
    text: string;
  }[];
  const message = userMessageText(input[0]?.text ?? "");
  expect(message.inline).toMatchObject([
    { type: "text", text: "Explain " },
    { type: "paste", entry: { text: paste.text } },
  ]);
  expect(message.visualContexts).toMatchObject([{ title: "Plan", pins: [{ label: "Total" }] }]);
  expect(workspace.draft.pastes).toEqual([]);
  expect(workspace.draft.visualPins).toBeUndefined();
});
