import { CircleX } from "lucide-react";
import { useState } from "react";
import {
  type ChatCommand,
  chatCommands,
  commandShortcut,
  conflictingCommand,
  recordedKey,
  shortcutLabel,
  shortcutTitle,
} from "../chat/chat-commands";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

const mac = /Mac|iPhone|iPad/.test(navigator.platform);

export function KeyboardSettings() {
  const workspace = useWorkspace();
  const run = useRun();
  const { shortcutOverrides } = useSnapshot();
  const [recording, setRecording] = useState<ChatCommand>();
  const [prompt, setPrompt] = useState<string>();
  const [error, setError] = useState(workspace.shortcutRestoreError);
  return (
    <>
      <section className="settings-section">
        <h3>Keyboard Shortcuts</h3>
        <div className="model-toggles">
          {(Object.keys(chatCommands) as ChatCommand[]).map((command) => {
            const shortcut = commandShortcut(command, shortcutOverrides);
            const title = shortcutTitle(command);
            const active = recording === command;
            return (
              <div className="about-row" key={command}>
                <span>{title}</span>
                <button
                  type="button"
                  className={`shortcut-recorder ${active ? "recording" : ""}`}
                  aria-label={`${title} shortcut`}
                  aria-pressed={active}
                  onClick={(event) => {
                    event.currentTarget.focus();
                    setRecording(active ? undefined : command);
                    setPrompt(undefined);
                  }}
                  onBlur={() => active && setRecording(undefined)}
                  onKeyDown={(event) => {
                    if (!active || event.key === "Tab") return;
                    const recorded = recordedKey(event.nativeEvent);
                    if (!recorded) return;
                    event.preventDefault();
                    event.stopPropagation();
                    if ("cancel" in recorded) return setRecording(undefined);
                    if ("invalid" in recorded) return setPrompt(mac ? "Use ⌘" : "Use Ctrl");
                    if ("clear" in recorded) {
                      run(() => workspace.setShortcut(command, null));
                      return setRecording(undefined);
                    }
                    const conflict = conflictingCommand(recorded.shortcut, command, shortcutOverrides);
                    if (conflict) {
                      setError(
                        `${shortcutLabel(recorded.shortcut)} is already used for ${shortcutTitle(conflict)}.`,
                      );
                      return;
                    }
                    run(() => workspace.setShortcut(command, recorded.shortcut));
                    setError(undefined);
                    setRecording(undefined);
                  }}
                >
                  {active
                    ? (prompt ?? "Type Shortcut…")
                    : shortcut
                      ? shortcutLabel(shortcut)
                      : "Record Shortcut"}
                </button>
                <button
                  type="button"
                  className="icon-button"
                  aria-label={`Clear ${title} shortcut`}
                  disabled={!shortcut}
                  onClick={() => run(() => workspace.setShortcut(command, null))}
                >
                  <CircleX size={15} />
                </button>
              </div>
            );
          })}
        </div>
        <p className="subtle">
          Click a shortcut and press new keys. Use {mac ? "⌘" : "Ctrl"}. Press Esc to cancel.
        </p>
        {error && (
          <p className="error" role="alert">
            {error}
          </p>
        )}
      </section>
      <section className="settings-section">
        <button
          type="button"
          className="secondary"
          onClick={() => {
            run(() => workspace.resetShortcuts());
            setError(undefined);
          }}
        >
          Restore Defaults
        </button>
      </section>
    </>
  );
}
