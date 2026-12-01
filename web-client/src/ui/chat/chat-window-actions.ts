import { type RefObject, useMemo } from "react";
import { providerTraits } from "../../protocol/agent-provider";
import { addressKey, codexDesktopLink } from "../../protocol/boundary";
import { neighbor, nextNeedingAttention } from "../../workspace/conversation-sidebar-navigation";
import type { ChatRename } from "../conversations/chat-rename-dialog";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";
import {
  type ChatCommand,
  type ChatWindowActions,
  chatCommands,
  conversationPosition,
} from "./chat-commands";
import type { ComposerHandle } from "./composer/composer";
import type { StatusPillsHandle } from "./transcript/status-pills";
import type { TranscriptHandle } from "./transcript/transcript";

export type ChatWindow = Readonly<{
  sidebarOpen: boolean;
  inspectorOpen: boolean;
  composer: RefObject<ComposerHandle | null>;
  transcript: RefObject<TranscriptHandle | null>;
  toggleSidebar(): void;
  toggleInspector(): void;
  changesOpen: boolean;
  statusPills: RefObject<StatusPillsHandle | null>;
  openChanges(): void;
  toggleChanges(): void;
  chooseFolder(): void;
  openSettings(): void;
  togglePalette(): void;
  focusSearch(): void;
  renameChat(rename: ChatRename): void;
}>;

export function useChatWindowActions(chatWindow: ChatWindow): ChatWindowActions {
  const workspace = useWorkspace();
  const run = useRun();
  const snapshot = useSnapshot();
  const { sidebar, selected, agentNavigation } = snapshot;
  const conversation = workspace.selectedConversation;
  const host = workspace.selectedHost;
  const arrangement = workspace.drawerArrangement;
  const row = workspace.selectedConversationRowState;
  return useMemo<ChatWindowActions>(() => {
    const address = conversation?.address;
    const link = address && codexDesktopLink(address);
    const fast = workspace.choices().some((choice) => choice.id === workspace.draft.model && choice.fast);
    const visibleRows = () => sidebar.sections.flatMap((section) => section.rows);
    return {
      isEnabled(command: ChatCommand) {
        switch (command) {
          case "fork":
            return (
              conversation !== undefined && providerTraits(conversation.header.provider).forksConversations
            );
          case "changes":
            return conversation !== undefined && providerTraits(conversation.header.provider).tracksChanges;
          case "copyReference":
          case "toggleInspector":
            return Boolean(conversation);
          case "togglePin":
            return row?.isPinned != null;
          case "rename":
            return row?.canRename === true;
          case "regenerateName":
            return row?.canRegenerateName === true;
          case "settle":
            return row !== undefined && (row.settlement === "settled" || row.canSettle);
          case "markUnread":
            return row?.isUnread === false;
          case "stop":
            return Boolean(conversation?.activeTurnId);
          case "toggleFastMode":
            return fast;
          case "newChatInHomeFolder":
          case "chooseFolder":
          case "focusComposer":
          case "attachFile":
            return Boolean(host);
          case "collapseAllSections":
          case "expandAllSections":
            return !arrangement.query.trim() && sidebar.sections.some((section) => section.kind !== "chats");
          case "previousConversation":
          case "nextConversation":
            return visibleRows().length > 0;
          case "send": {
            const { draft } = workspace;
            return (
              Boolean(host) &&
              !workspace.isSubmitting &&
              !draft.uncertain &&
              Boolean(draft.text.trim() || draft.attachments.length)
            );
          }
          case "showAgents":
            return chatWindow.statusPills.current?.hasAgents() === true;
          case "findInConversation":
            return Boolean(conversation);
          case "findNext":
          case "findPrevious":
            return Boolean(conversation) && chatWindow.transcript.current?.hasFindMatches() === true;
          case "returnToParent":
            return (
              address !== undefined &&
              ((agentNavigation !== undefined && addressKey(address) === addressKey(agentNavigation.child)) ||
                workspace.agentParent(address) !== undefined)
            );
          default: {
            const position = conversationPosition(command);
            return position === undefined || visibleRows().length >= position;
          }
        }
      },
      title(command: ChatCommand) {
        switch (command) {
          case "changes":
            return chatWindow.changesOpen ? "Hide Changes" : "Review Changes";
          case "toggleSidebar":
            return chatWindow.sidebarOpen ? "Hide Sidebar" : "Show Sidebar";
          case "toggleInspector":
            return chatWindow.inspectorOpen ? "Hide Inspector" : "Show Inspector";
          case "togglePin":
            return row?.isPinned ? "Unpin" : "Pin";
          case "copyReference":
            return link ? "Copy Link" : "Copy Thread ID";
          case "settle":
            return row?.settlement === "settled" ? "Unsettle Conversation" : "Settle Conversation";
          default:
            return chatCommands[command].title;
        }
      },
      isOn(command: ChatCommand) {
        if (command === "toggleFastMode") return workspace.draft.fast;
        if (command === "unreadOnly") return arrangement.unreadOnly;
        return undefined;
      },
      run(command: ChatCommand) {
        if (!this.isEnabled(command)) return;
        const go = (target: typeof address) => target && run(() => workspace.selectConversation(target));
        switch (command) {
          case "newChat":
            return workspace.newConversation();
          case "newChatInHomeFolder":
            return run(() => workspace.newConversationInHome());
          case "fork":
            return run(() => workspace.fork());
          case "changes":
            return chatWindow.toggleChanges();
          case "chooseFolder":
            return chatWindow.chooseFolder();
          case "commandPalette":
            return chatWindow.togglePalette();
          case "searchConversations":
            return chatWindow.focusSearch();
          case "toggleSidebar":
            return chatWindow.toggleSidebar();
          case "toggleInspector":
            return chatWindow.toggleInspector();
          case "refresh":
            return run(() => workspace.refreshHistories());
          case "stop":
            return run(() => workspace.interrupt());
          case "focusComposer":
            return chatWindow.composer.current?.focus();
          case "attachFile":
            return chatWindow.composer.current?.attachFile();
          case "toggleFastMode":
            return run(() => workspace.chooseSpeed(workspace.draft.fast ? "standard" : "fast"));
          case "togglePin":
            if (!address || !row) return;
            if (row.isPinned) return run(() => workspace.unpinConversation(address));
            return run(() => workspace.pinConversation(address, row.title));
          case "rename":
            return address && row && chatWindow.renameChat({ address, name: row.title });
          case "regenerateName":
            return address && run(() => workspace.regenerateTitle(address));
          case "copyReference":
            return address && run(() => navigator.clipboard.writeText(link ?? address.threadId));
          case "settle":
            if (!address) return;
            return run(() =>
              row?.settlement === "settled"
                ? workspace.unsettleConversation(address)
                : workspace.settleConversation(address),
            );
          case "markUnread":
            return address && run(() => workspace.markConversationUnread(address));
          case "unreadOnly":
            return workspace.setDrawerUnreadOnly(!arrangement.unreadOnly);
          case "markAllRead":
            return run(() => workspace.markAllRead());
          case "collapseAllSections":
            return workspace.setAllSectionsFolded(true);
          case "expandAllSections":
            return workspace.setAllSectionsFolded(false);
          case "previousConversation":
            return go(neighbor("previous", selected, visibleRows()));
          case "nextConversation":
            return go(neighbor("next", selected, visibleRows()));
          case "nextNeedingAttention":
            return go(nextNeedingAttention(selected, workspace.unfoldedConversationRows()));
          case "returnToParent":
            return run(() => workspace.returnToAgentParent());
          case "findInConversation":
            return chatWindow.transcript.current?.find("open");
          case "findNext":
            return chatWindow.transcript.current?.find("next");
          case "findPrevious":
            return chatWindow.transcript.current?.find("previous");
          case "settings":
            return chatWindow.openSettings();
          case "send":
            return run(() => workspace.send());
          case "showAgents":
            return chatWindow.statusPills.current?.toggleAgents();
          default: {
            const position = conversationPosition(command);
            return position && go(visibleRows()[position - 1]?.address);
          }
        }
      },
    };
  }, [workspace, run, chatWindow, conversation, host, row, sidebar, selected, arrangement, agentNavigation]);
}
