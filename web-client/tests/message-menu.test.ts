import { afterEach, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { RpcError } from "../src/gateway";
import { renderedPlainText } from "../src/ui/chat/bubbles/rendered-plain-text";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("Copy reads rendered text without code toolbars, keeping list and block structure", () => {
  const window = new Window({ settings: { disableJavaScriptEvaluation: true } });
  const root = window.document.createElement("div");
  root.innerHTML =
    '<h2>Plan</h2><p>Use <strong>two</strong> steps:</p><ol><li>First</li><li>Second</li></ol><ul><li>note</li></ul><div class="code-block"><div class="code-toolbar"><span>rust</span><button>Copy</button></div><pre><code>fn main() {}</code></pre></div><div data-placed-visual><p>Chart</p></div><p>Done.</p>';
  expect(renderedPlainText(root as unknown as Element)).toBe(
    "Plan\n\nUse two steps:\n\n1. First\n2. Second\n\n- note\n\nfn main() {}\n\nDone.",
  );
  window.close();
});

test("Remove discards only a message that was not sent", async () => {
  const { workspace, harness } = await setup();
  workspace.updateDraft({ model: "test-model", text: "Rejected prompt" });
  harness.handler = (method) => {
    if (method === "turn/start") throw new RpcError("Rejected input", -32602);
  };
  await expect(workspace.send()).rejects.toThrow("Rejected input");
  const conversation = workspace.selectedConversation;
  const row = conversation?.rows[0];
  expect(row?.delivery).toBe("failed");
  if (!conversation || !row) throw new Error("missing failed row");
  workspace.removeNotSent(conversation.address, row.entry.item.id);
  expect(workspace.selectedConversation?.rows).toHaveLength(0);
  expect(workspace.draft.text).toBe("Rejected prompt");
  expect(() => workspace.removeNotSent(conversation.address, row.entry.item.id)).toThrow(
    "Only a message that was not sent can be removed",
  );
});
