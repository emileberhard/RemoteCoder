import {
  Bell,
  BellOff,
  CircleCheck,
  Copy,
  CornerUpLeft,
  Link,
  MailDot,
  MailOpen,
  MessageSquareText,
  Pencil,
  Pin,
  PinOff,
  Undo2,
  Users,
  WandSparkles,
  Waypoints,
} from "lucide-react";
import { providerForThread, providerTraits } from "../../protocol/agent-provider";
import { type Address, codexDesktopLink } from "../../protocol/boundary";
import type { ConversationSidebarRow } from "../../workspace/conversation-sidebar-projection";
import { chatCommands } from "../chat/chat-commands";
import { MenuItem } from "../design-system/menu";
import { useRun, useWorkspace } from "../workspace-context";
import type { ChatRename } from "./chat-rename-dialog";

export function ConversationRowMenu({
  row,
  open,
  renameChat,
  settle,
  moveUnder,
  chooseInferenceProvider,
}: {
  row: ConversationSidebarRow;
  open(address: Address): void;
  moveUnder(address: Address): void;
  chooseInferenceProvider(address: Address): void;
  renameChat(rename: ChatRename): void;
  settle(row: ConversationSidebarRow): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const { address, title } = row;
  const link = codexDesktopLink(address);
  const ForkIcon = chatCommands.fork.Icon;
  return (
    <>
      <MenuItem icon={<MessageSquareText size={16} />} onSelect={() => open(address)}>
        Open conversation
      </MenuItem>
      {row.canRename && (
        <MenuItem icon={<Pencil size={16} />} onSelect={() => renameChat({ address, name: title })}>
          Rename
        </MenuItem>
      )}
      {row.isPinned ? (
        <MenuItem
          icon={<PinOff size={16} />}
          onSelect={() => run(() => workspace.unpinConversation(address))}
        >
          Unpin
        </MenuItem>
      ) : (
        <MenuItem
          icon={<Pin size={16} />}
          disabled={row.isPinned === null}
          onSelect={() => run(() => workspace.pinConversation(address, title))}
        >
          Pin
        </MenuItem>
      )}
      {row.canRegenerateName && (
        <MenuItem
          icon={<WandSparkles size={16} />}
          onSelect={() => run(() => workspace.regenerateTitle(address))}
        >
          Regenerate Name
        </MenuItem>
      )}
      <MenuItem icon={<Users size={16} />} onSelect={() => moveUnder(address)}>
        Move under…
      </MenuItem>
      {row.canChooseInferenceProvider && (
        <MenuItem icon={<Waypoints size={16} />} onSelect={() => chooseInferenceProvider(address)}>
          Inference Provider…
        </MenuItem>
      )}
      {row.isUnread ? (
        <MenuItem
          icon={<MailOpen size={16} />}
          onSelect={() => run(() => workspace.markConversationRead(address))}
        >
          Mark as Read
        </MenuItem>
      ) : (
        <MenuItem
          icon={<MailDot size={16} />}
          disabled={row.isUnread === null}
          onSelect={() => run(() => workspace.markConversationUnread(address))}
        >
          Mark as Unread
        </MenuItem>
      )}
      {row.notifications === "muted" ? (
        <MenuItem icon={<Bell size={16} />} onSelect={() => run(() => workspace.unmuteConversation(address))}>
          Unmute
        </MenuItem>
      ) : (
        row.notifications === "enabled" && (
          <MenuItem
            icon={<BellOff size={16} />}
            onSelect={() => run(() => workspace.muteConversation(address))}
          >
            Mute
          </MenuItem>
        )
      )}
      {providerTraits(providerForThread(address.threadId)).forksConversations && (
        <MenuItem icon={<ForkIcon size={16} />} onSelect={() => run(() => workspace.fork(address))}>
          Fork
        </MenuItem>
      )}
      {row.forkSource && (
        <MenuItem icon={<CornerUpLeft size={16} />} onSelect={() => row.forkSource && open(row.forkSource)}>
          Open Parent Chat
        </MenuItem>
      )}
      {row.settlement === "settled" ? (
        <MenuItem
          icon={<Undo2 size={16} />}
          onSelect={() => run(() => workspace.unsettleConversation(address))}
        >
          Unsettle
        </MenuItem>
      ) : (
        row.canSettle && (
          <MenuItem icon={<CircleCheck size={16} />} onSelect={() => settle(row)}>
            Settle
          </MenuItem>
        )
      )}
      {link ? (
        <MenuItem icon={<Link size={16} />} onSelect={() => run(() => navigator.clipboard.writeText(link))}>
          Copy link
        </MenuItem>
      ) : (
        <MenuItem
          icon={<Copy size={16} />}
          onSelect={() => run(() => navigator.clipboard.writeText(address.threadId))}
        >
          Copy thread ID
        </MenuItem>
      )}
    </>
  );
}
