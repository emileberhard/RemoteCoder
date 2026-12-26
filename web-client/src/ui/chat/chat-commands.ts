import {
  ArrowUp,
  BellDot,
  ChevronDown,
  ChevronLeft,
  ChevronUp,
  CircleCheck,
  Command,
  Copy,
  Diff,
  Folder,
  FoldVertical,
  type LucideIcon,
  MailDot,
  MailOpen,
  MessageSquare,
  PanelLeft,
  PanelRight,
  Paperclip,
  Pencil,
  Pin,
  RotateCw,
  Search,
  Settings,
  Split,
  Square,
  SquarePen,
  TextCursorInput,
  UnfoldVertical,
  Users,
  WandSparkles,
  Zap,
} from "lucide-react";
import { useEffect } from "react";
import type { ShortcutOverrides, StoredShortcut } from "../../workspace/keyboard-shortcuts";

export type ChatCommand =
  | "newChat"
  | "newChatInHomeFolder"
  | "fork"
  | "changes"
  | "chooseFolder"
  | "commandPalette"
  | "searchConversations"
  | "toggleSidebar"
  | "toggleInspector"
  | "refresh"
  | "stop"
  | "focusComposer"
  | "attachFile"
  | "toggleFastMode"
  | "togglePin"
  | "rename"
  | "regenerateName"
  | "copyReference"
  | "settle"
  | "markUnread"
  | "unreadOnly"
  | "markAllRead"
  | "collapseAllSections"
  | "expandAllSections"
  | "previousConversation"
  | "nextConversation"
  | "nextNeedingAttention"
  | "returnToParent"
  | "findInConversation"
  | "findNext"
  | "findPrevious"
  | "settings"
  | "send"
  | "showAgents"
  | ConversationPositionCommand;
export type ConversationPositionCommand = `conversation${1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9}`;

type Shortcut = StoredShortcut;
type Definition = { title: string; Icon: LucideIcon; shortcut?: Shortcut; inPalette: boolean };

export const chatCommands: Record<ChatCommand, Definition> = {
  newChat: { title: "New Chat", Icon: SquarePen, inPalette: true },
  newChatInHomeFolder: {
    title: "New Chat in Home Folder",
    Icon: SquarePen,
    shortcut: { key: "n", option: true },
    inPalette: true,
  },
  fork: { title: "Fork Conversation", Icon: Split, inPalette: true },
  changes: {
    title: "Review Changes",
    Icon: Diff,
    shortcut: { key: "d", shift: true },
    inPalette: true,
  },
  chooseFolder: {
    title: "Choose Folder…",
    Icon: Folder,
    shortcut: { key: "o" },
    inPalette: true,
  },
  searchConversations: {
    title: "Search Conversations…",
    Icon: Search,
    shortcut: { key: "f", shift: true },
    inPalette: true,
  },
  commandPalette: {
    title: "Command Palette…",
    Icon: Command,
    shortcut: { key: "k" },
    inPalette: false,
  },
  toggleSidebar: {
    title: "Show Sidebar",
    Icon: PanelLeft,
    shortcut: { key: "b" },
    inPalette: true,
  },
  toggleInspector: {
    title: "Show Inspector",
    Icon: PanelRight,
    shortcut: { key: "b", option: true },
    inPalette: true,
  },
  refresh: { title: "Refresh", Icon: RotateCw, inPalette: true },
  send: { title: "Send", Icon: ArrowUp, shortcut: { key: "Enter" }, inPalette: true },
  stop: { title: "Stop", Icon: Square, shortcut: { key: "." }, inPalette: true },
  focusComposer: { title: "Focus Composer", Icon: TextCursorInput, inPalette: true },
  attachFile: { title: "Attach File…", Icon: Paperclip, inPalette: true },
  toggleFastMode: { title: "Fast Mode", Icon: Zap, inPalette: true },
  togglePin: { title: "Pin", Icon: Pin, inPalette: true },
  rename: { title: "Rename…", Icon: Pencil, inPalette: true },
  regenerateName: { title: "Regenerate Name", Icon: WandSparkles, inPalette: true },
  copyReference: { title: "Copy Thread ID", Icon: Copy, inPalette: true },
  showAgents: { title: "Show Subagents", Icon: Users, shortcut: { key: "j", option: true }, inPalette: true },
  settle: {
    title: "Settle Conversation",
    Icon: CircleCheck,
    shortcut: { key: "s", shift: true },
    inPalette: true,
  },
  markUnread: { title: "Mark as Unread", Icon: MailDot, inPalette: true },
  unreadOnly: { title: "Unread Only", Icon: MailDot, inPalette: true },
  markAllRead: { title: "Mark All as Read", Icon: MailOpen, inPalette: true },
  collapseAllSections: { title: "Collapse All Sections", Icon: FoldVertical, inPalette: true },
  expandAllSections: { title: "Expand All Sections", Icon: UnfoldVertical, inPalette: true },
  previousConversation: {
    title: "Previous Conversation",
    Icon: ChevronUp,
    shortcut: { key: "ArrowUp", option: true },
    inPalette: true,
  },
  nextConversation: {
    title: "Next Conversation",
    Icon: ChevronDown,
    shortcut: { key: "ArrowDown", option: true },
    inPalette: true,
  },
  nextNeedingAttention: {
    title: "Next Needing Attention",
    Icon: BellDot,
    shortcut: { key: "u", shift: true },
    inPalette: true,
  },
  returnToParent: {
    title: "Back to Parent Conversation",
    Icon: ChevronLeft,
    shortcut: { key: "[" },
    inPalette: true,
  },
  findInConversation: {
    title: "Find in Conversation…",
    Icon: Search,
    shortcut: { key: "f" },
    inPalette: true,
  },
  findNext: { title: "Find Next", Icon: ChevronDown, shortcut: { key: "g" }, inPalette: false },
  findPrevious: {
    title: "Find Previous",
    Icon: ChevronUp,
    shortcut: { key: "g", shift: true },
    inPalette: false,
  },
  settings: { title: "Settings…", Icon: Settings, shortcut: { key: "," }, inPalette: true },
  ...conversationPositions(),
};

function conversationPositions() {
  return Object.fromEntries(
    [1, 2, 3, 4, 5, 6, 7, 8, 9].map((position) => [
      `conversation${position}`,
      {
        title: `Conversation ${position}`,
        Icon: MessageSquare,
        shortcut: { key: String(position), control: true },
        inPalette: false,
      },
    ]),
  ) as Record<ConversationPositionCommand, Definition>;
}
export function conversationPosition(command: ChatCommand) {
  const match = /^conversation([1-9])$/.exec(command);
  return match ? Number(match[1]) : undefined;
}

export type ChatWindowActions = {
  isEnabled(command: ChatCommand): boolean;
  title(command: ChatCommand): string;
  isOn(command: ChatCommand): boolean | undefined;
  run(command: ChatCommand): void;
};

const mac = /Mac|iPhone|iPad/.test(navigator.platform);
const repeatable = new Set<ChatCommand>(["previousConversation", "nextConversation"]);

const shortcutTitles: Partial<Record<ChatCommand, string>> = {
  toggleSidebar: "Toggle Left Sidebar",
  toggleInspector: "Toggle Right Sidebar",
  togglePin: "Pin or Unpin Conversation",
  settle: "Settle or Unsettle Conversation",
};
export const shortcutTitle = (command: ChatCommand) => shortcutTitles[command] ?? chatCommands[command].title;
export const commandShortcut = (command: ChatCommand, overrides: ShortcutOverrides) =>
  command in overrides ? (overrides[command] ?? undefined) : chatCommands[command].shortcut;
const keySymbols: Record<string, string> = {
  Enter: "↩",
  ArrowUp: "↑",
  ArrowDown: "↓",
  ArrowLeft: "←",
  ArrowRight: "→",
  Backspace: "⌫",
  " ": "Space",
};
export function shortcutLabel(shortcut: Shortcut) {
  const key =
    keySymbols[shortcut.key] ?? (shortcut.key.length === 1 ? shortcut.key.toUpperCase() : shortcut.key);
  if (mac)
    return `${shortcut.control ? "⌃" : ""}${shortcut.option ? "⌥" : ""}${shortcut.shift ? "⇧" : ""}⌘${key}`;
  return ["Ctrl", shortcut.control || shortcut.option ? "Alt" : "", shortcut.shift ? "Shift" : "", key]
    .filter(Boolean)
    .join("+");
}
export function conflictingCommand(shortcut: Shortcut, command: ChatCommand, overrides: ShortcutOverrides) {
  return (Object.keys(chatCommands) as ChatCommand[]).find((candidate) => {
    const binding = candidate !== command && commandShortcut(candidate, overrides);
    return binding && shortcutLabel(binding) === shortcutLabel(shortcut);
  });
}
export type RecordedKey =
  { shortcut: Shortcut } | { clear: true } | { cancel: true } | { invalid: true } | undefined;
export function recordedKey(
  event: Pick<KeyboardEvent, "key" | "code" | "metaKey" | "ctrlKey" | "altKey" | "shiftKey">,
): RecordedKey {
  if (["Meta", "Control", "Alt", "Shift", "CapsLock"].includes(event.key)) return undefined;
  if (event.key === "Escape") return { cancel: true };
  const primary = mac ? event.metaKey : event.ctrlKey;
  if (!primary && !event.altKey && (event.key === "Backspace" || event.key === "Delete"))
    return { clear: true };
  if (!primary) return { invalid: true };
  return {
    shortcut: {
      key: eventKey(event),
      ...(mac && event.ctrlKey ? { control: true as const } : {}),
      ...(event.altKey ? { option: true as const } : {}),
      ...(event.shiftKey ? { shift: true as const } : {}),
    },
  };
}

function eventKey(event: Pick<KeyboardEvent, "key" | "code">) {
  if (/^[a-z0-9]$/i.test(event.key)) return event.key.toLowerCase();
  const code = /^(?:Key([A-Z])|Digit([0-9]))$/.exec(event.code);
  if (code) return (code[1] ?? code[2] ?? "").toLowerCase();
  return event.key.length === 1 ? event.key.toLowerCase() : event.key;
}
export function shortcutMatches(
  event: Pick<KeyboardEvent, "key" | "code" | "metaKey" | "ctrlKey" | "altKey" | "shiftKey">,
  shortcut: Shortcut,
): boolean {
  const primary = mac ? event.metaKey : event.ctrlKey;
  const extra = mac
    ? event.ctrlKey === Boolean(shortcut.control) && event.altKey === Boolean(shortcut.option)
    : event.altKey === Boolean(shortcut.control || shortcut.option);
  return (
    primary &&
    extra &&
    event.shiftKey === Boolean(shortcut.shift) &&
    eventKey(event) === (shortcut.key.length === 1 ? shortcut.key.toLowerCase() : shortcut.key)
  );
}

export function isChatNavigationKey(event: KeyboardEvent) {
  if (
    event.defaultPrevented ||
    event.isComposing ||
    event.shiftKey ||
    event.altKey ||
    event.metaKey ||
    event.ctrlKey ||
    !/^(?:[1-9]|ArrowUp|ArrowDown)$/.test(event.key)
  )
    return false;
  const target = event.target;
  if (!(target instanceof HTMLElement)) return false;
  if (target instanceof HTMLTextAreaElement)
    return target.matches(".composer-input > textarea") && target.value.length === 0;
  return (
    !target.isContentEditable && !target.closest("input, select, [role=slider], [role=listbox], .inspector")
  );
}

export function useCommandShortcuts(actions: ChatWindowActions, overrides: ShortcutOverrides) {
  useEffect(() => {
    const listener = (event: KeyboardEvent) => {
      for (const command of Object.keys(chatCommands) as ChatCommand[]) {
        const shortcut = commandShortcut(command, overrides);
        if (!shortcut || !shortcutMatches(event, shortcut)) continue;
        if (event.defaultPrevented) return;
        event.preventDefault();
        if (event.repeat && !repeatable.has(command)) return;
        const modal = document.querySelector("dialog:modal");
        if (
          modal &&
          command !== "commandPalette" &&
          !(command === "changes" && modal.querySelector(".changes-review"))
        )
          return;
        if (actions.isEnabled(command)) actions.run(command);
        return;
      }
    };
    window.addEventListener("keydown", listener);
    return () => window.removeEventListener("keydown", listener);
  }, [actions, overrides]);
}
