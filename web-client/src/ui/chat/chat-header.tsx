import { ChevronDown, ChevronLeft, Diff, PanelLeft, PanelRight, TextAlignJustifyStart } from "lucide-react";
import type { HostState } from "../../workspace/host-services";
import { NewChatButton } from "../conversations/new-chat-button";
import { IconButton } from "../design-system/icon-button";
import { directoryTitle } from "../formatting";
import { useWorkspace } from "../workspace-context";
import type { ChatWindowActions } from "./chat-commands";
import type { ChatWindow } from "./chat-window-actions";

export function ChatHeader({
  host,
  compact,
  actions,
  panels,
}: {
  host?: HostState;
  compact: boolean;
  actions: ChatWindowActions;
  panels: Pick<ChatWindow, "inspectorOpen" | "changesOpen">;
}) {
  const workspace = useWorkspace();
  const cwd = workspace.draft.cwd;
  const subagent = workspace.subagentContext;
  return (
    <header className="chat-header">
      <div className="header-leading">
        {!compact && (
          <IconButton
            label={actions.title("toggleSidebar")}
            className="glass-button"
            onClick={() => actions.run("toggleSidebar")}
          >
            <PanelLeft size={19} />
          </IconButton>
        )}
        {actions.isEnabled("returnToParent") ? (
          <IconButton
            label="Return to parent conversation"
            className="glass-button"
            onClick={() => actions.run("returnToParent")}
          >
            <ChevronLeft size={20} />
          </IconButton>
        ) : (
          compact && (
            <IconButton
              label="Conversations"
              className="glass-button"
              onClick={() => actions.run("toggleSidebar")}
            >
              <TextAlignJustifyStart size={20} />
            </IconButton>
          )
        )}
      </div>
      {subagent ? (
        <div className="directory-button subagent-header">
          <span className="directory-path">
            <span className="agent-identity-dot" aria-hidden="true" />
            <strong>{subagent.title}</strong>
          </span>
          <small>{subagent.parentTitle ? `Subagent of ${subagent.parentTitle}` : "Subagent"}</small>
        </div>
      ) : (
        <button
          type="button"
          className="directory-button"
          onClick={() => actions.run("chooseFolder")}
          disabled={!actions.isEnabled("chooseFolder")}
        >
          <span className="directory-path">
            <strong>
              {cwd ? directoryTitle(cwd, host && workspace.homePath(host.host.id)) : "Choose Folder"}
            </strong>
            <ChevronDown size={14} strokeWidth={2.4} />
          </span>
          <small>{host?.host.name ?? "No host configured"}</small>
        </button>
      )}
      <div className="header-actions">
        <IconButton
          label="Changes"
          className="changes-action"
          pressed={panels.changesOpen}
          onClick={() => actions.run("changes")}
          disabled={!actions.isEnabled("changes")}
        >
          <Diff size={19} />
          <span>Changes</span>
        </IconButton>
        <NewChatButton onStart={() => undefined} chooseFolder={() => actions.run("chooseFolder")} />
        {!compact && (
          <IconButton
            label="Inspector"
            pressed={panels.inspectorOpen}
            onClick={() => actions.run("toggleInspector")}
            disabled={!actions.isEnabled("toggleInspector")}
          >
            <PanelRight size={19} />
          </IconButton>
        )}
      </div>
    </header>
  );
}
