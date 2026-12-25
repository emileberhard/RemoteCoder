import { decodeTarget } from "../execution-context";
import { conversationFragment } from "../workspace/conversation-link";
import type { Snapshot, Workspace } from "../workspace/workspace";

const selectionKey = "remotecoder.web.selection";
const pendingKey = "remotecoder.web.conversationLink";

export class WorkspaceEntry {
  private ready = false;
  private opening?: { fragment: string; from: string };
  private saved: string | null;

  constructor(
    private readonly workspace: Workspace,
    private readonly tab: Window,
    private readonly focus: (key: string) => void,
  ) {
    this.saved = tab.sessionStorage.getItem(selectionKey);
  }

  saveSelection(snapshot: Snapshot) {
    if (!this.ready || snapshot !== this.workspace.getSnapshot()) return;
    const { selected, drafts } = snapshot;
    const { threadId, ...target } = selected ?? { threadId: undefined };
    const draft = this.workspace.draftKey;
    if (this.opening && this.opening.from !== draft) this.tab.sessionStorage.removeItem(pendingKey);
    const value = JSON.stringify(threadId ? { target, threadId } : drafts.has(draft) ? { draft } : null);
    if (value === this.saved) return;
    this.tab.sessionStorage.setItem(selectionKey, value);
    this.saved = value;
  }

  static captureLink({ location, history, sessionStorage }: Window) {
    const fragment = location.hash;
    if (!fragment.startsWith(conversationFragment)) return;
    history.replaceState(history.state, "", location.pathname + location.search);
    sessionStorage.setItem(pendingKey, fragment);
    return fragment;
  }

  capture() {
    const fragment = WorkspaceEntry.captureLink(this.tab);
    if (this.ready && fragment) return this.open(fragment);
  }

  async enterWorkspace() {
    const initial = this.workspace.getSnapshot();
    await this.workspace.loadHosts();
    this.ready = true;
    const current = this.workspace.getSnapshot();
    const pending = this.tab.sessionStorage.getItem(pendingKey);
    if (current.selected !== initial.selected || current.newDraftId !== initial.newDraftId) {
      this.tab.sessionStorage.removeItem(pendingKey);
      this.saveSelection(current);
      return this.workspace.refreshHistories();
    }
    await Promise.all([
      pending ? this.open(pending) : this.restoreSelection(),
      this.workspace.refreshHistories(),
    ]);
  }

  private async open(fragment: string) {
    if (fragment === this.opening?.fragment) return;
    const opening = { fragment, from: this.workspace.draftKey };
    this.opening = opening;
    try {
      const key = await this.workspace.openConversationLink(fragment);
      if (this.opening === opening && key && key === this.workspace.draftKey) {
        this.saveSelection(this.workspace.getSnapshot());
        this.focus(key);
      }
    } catch (error) {
      if (this.opening === opening) this.workspace.report(error);
    } finally {
      if (this.opening === opening) {
        this.opening = undefined;
        this.tab.sessionStorage.removeItem(pendingKey);
      }
    }
  }

  private async restoreSelection() {
    try {
      const saved = JSON.parse(this.saved ?? "null");
      if (typeof saved?.draft === "string" && this.workspace.getSnapshot().drafts.has(saved.draft))
        await this.workspace.selectDraft(saved.draft);
      else if (typeof saved?.threadId === "string")
        await this.workspace.selectConversation({ ...decodeTarget(saved.target), threadId: saved.threadId });
    } catch {
      this.tab.sessionStorage.removeItem(selectionKey);
    }
  }
}
