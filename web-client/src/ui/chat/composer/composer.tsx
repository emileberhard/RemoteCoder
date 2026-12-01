import {
  AlertCircle,
  ArrowUp,
  AudioLines,
  ChevronDown,
  Clock,
  CornerDownRight,
  Ellipsis,
  File,
  ListPlus,
  Pencil,
  Plus,
  Square,
  X,
} from "lucide-react";
import { type Ref, useEffect, useImperativeHandle, useMemo, useRef, useState } from "react";
import { BrowserUploadService } from "../../../platform";
import { providerNames } from "../../../protocol/agent-provider";
import { type Provider, string } from "../../../protocol/boundary";
import { type Attachment, draftHasContent } from "../../../workspace/composer-draft-store";
import type { Conversation } from "../../../workspace/conversation-session";
import { restorableComposerText, sentPrompts } from "../../../workspace/sent-prompt-recall";
import { IconButton } from "../../design-system/icon-button";
import { Menu, MenuItem } from "../../design-system/menu";
import { effortLabel, inputText } from "../../formatting";
import { useRun, useWorkspace } from "../../workspace-context";
import { DictationControl } from "../media";
import { PendingQuestionBar } from "../questions/pending-question-bar";
import { VisualPinChips } from "../visual/visual-viewer";
import { ContextWindowGauge } from "./context-window-gauge";
import { ForkDraftLink } from "./fork-draft-link";
import { ReasoningGauge } from "./reasoning-gauge";
import { SpeedControl } from "./speed-control";

export type ComposerHandle = Readonly<{ focus(): void; attachFile(): void }>;

export function Composer({
  ref,
  conversation,
  openVoice,
}: {
  ref: Ref<ComposerHandle>;
  conversation?: Conversation;
  openVoice(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const draft = workspace.draft;
  const choices = workspace.choices();
  const provider = conversation?.header.provider;
  const available = useMemo(
    () => choices.filter((choice) => !provider || choice.provider === provider),
    [choices, provider],
  );
  const choice = available.find((choice) => choice.id === draft.model && choice.provider === draft.provider);
  const contextUsage = workspace.contextWindowUsage;
  const fileInput = useRef<HTMLInputElement>(null);
  const textarea = useRef<HTMLTextAreaElement>(null);
  useImperativeHandle(
    ref,
    () => ({ focus: () => textarea.current?.focus(), attachFile: () => fileInput.current?.click() }),
    [],
  );
  const [uploading, setUploading] = useState(false);
  const uploadOwner = useRef<AbortController | undefined>(undefined);
  const [dragging, setDragging] = useState(false);
  useEffect(() => () => uploadOwner.current?.abort(), []);
  const attach = async (files: FileList | File[]) => {
    if (uploadOwner.current) throw new Error("An attachment upload is already in progress");
    const host = workspace.selectedHost;
    if (!host) throw new Error("Choose a host before attaching files");
    const key = workspace.draftKey;
    if (draft.attachments.length + files.length > 8) throw new Error("Attach up to eight files per message");
    const controller = new AbortController();
    uploadOwner.current = controller;
    const uploader = new BrowserUploadService(host.host.id);
    workspace.updateDraft({}, key);
    setUploading(true);
    try {
      const attachments: Attachment[] = [];
      for (const file of Array.from(files)) {
        if (!file.size || file.size > 50 * 1024 * 1024)
          throw new Error("Each attachment must be between 1 byte and 50 MiB");
        const result = await uploader.upload(file, { signal: controller.signal });
        attachments.push({
          id: crypto.randomUUID(),
          name: file.name,
          bytes: file.size,
          type: file.type,
          path: string(result.path),
          sha256: result.sha256,
        });
      }
      const latest = workspace.getSnapshot().drafts.get(key);
      if (!latest) throw new Error("The attachment's original draft is unavailable");
      if (latest.attachments.length + attachments.length > 8)
        throw new Error("Attach up to eight files per message");
      workspace.updateDraft({ attachments: [...latest.attachments, ...attachments] }, key);
    } finally {
      uploader.dispose();
      if (uploadOwner.current === controller) uploadOwner.current = undefined;
      setUploading(false);
      if (fileInput.current) fileInput.current.value = "";
    }
  };
  const send = (mode: "send" | "queue") => run(() => workspace.send(mode));
  const sendDisabledReason = uploading
    ? "Wait for the attachment upload"
    : workspace.isSubmitting
      ? "Waiting for the current submission"
      : !choice
        ? "Choose an available model"
        : !draftHasContent(draft)
          ? "Write a message or attach a file"
          : draft.uncertain
            ? "Resolve uncertain delivery before sending again"
            : conversation?.activeTurnId &&
                conversation.header.provider === "antigravity" &&
                !workspace.selectedHost?.antigravity?.steersRunningTurns
              ? "This host's Gemini cannot take a message while it works"
              : undefined;
  const hasContent = draftHasContent(draft);
  const working = typeof conversation?.activeTurnId === "string";
  const stopState = conversation ? workspace.stopState(conversation) : "hidden";
  const stopFailure = workspace.stopFailure;
  const sendLabel = !hasContent
    ? working
      ? "Agent is working"
      : "Send message"
    : sendDisabledReason
      ? "Sending unavailable"
      : working
        ? "Send steering message"
        : "Send message";
  const canQueue =
    working &&
    hasContent &&
    !sendDisabledReason &&
    (conversation?.header.provider === "codex" ||
      (conversation?.header.provider === "claude" && workspace.claudeQueue(conversation.address.hostId)));
  const editText = (text: string) => {
    if (workspace.draft.text !== text) workspace.updateDraft({ text });
  };
  const recall = useRef<{ key: string; index: number; text: string }>(undefined);
  const recallSentPrompt = (field: HTMLTextAreaElement, older: boolean, consume: () => void) => {
    if (!conversation || field.selectionStart !== field.selectionEnd) return;
    const value = field.value;
    const recalled =
      recall.current?.key === workspace.draftKey && recall.current.text === value
        ? recall.current
        : undefined;
    if (value && !recalled) return;
    if (!recalled && !older) return;
    if (recalled && older && value.lastIndexOf("\n", field.selectionStart - 1) >= 0) return;
    if (recalled && !older && value.indexOf("\n", field.selectionEnd) >= 0) return;
    const prompts = sentPrompts(conversation.rows);
    const index = (recalled?.index ?? -1) + (older ? 1 : -1);
    const text = index < 0 ? "" : prompts[index];
    if (text === undefined) return;
    consume();
    recall.current = index < 0 ? undefined : { key: workspace.draftKey, index, text };
    editText(text);
  };
  return (
    <div className="composer-dock">
      <div className="composer-width">
        {conversation?.queue.status === "ready" && conversation.queue.value.entries.length > 0 && (
          <div className="queued-messages">
            {conversation.queue.value.hold && (
              <p className="queue-hold">Paused: {conversation.queue.value.hold}</p>
            )}
            {conversation.queue.value.entries.map((entry) => (
              <div key={entry.id}>
                <Clock size={13} />
                <span>{inputText(entry.input as { type: string; text?: string }[])}</span>
                {conversation.activeTurnId === null && (
                  <IconButton
                    label="Send Now"
                    disabled={workspace.isSubmitting}
                    onClick={() => run(() => workspace.startQueued(entry.id))}
                  >
                    <ArrowUp size={14} />
                  </IconButton>
                )}
                {restorableComposerText(entry.input) !== undefined && (
                  <IconButton label="Edit" onClick={() => run(() => workspace.editQueued(entry))}>
                    <Pencil size={13} />
                  </IconButton>
                )}
                <IconButton
                  label="Remove from Queue"
                  onClick={() => run(() => workspace.deleteQueued(entry.id))}
                >
                  <X size={14} />
                </IconButton>
              </div>
            ))}
          </div>
        )}
        <PendingQuestionBar conversation={conversation} />
        <ForkDraftLink draft={draft} target={workspace.selectedHost?.target} />
        <VisualPinChips />
        {stopFailure && (
          <div className="composer-notice">
            <span>{stopFailure}</span>
            <IconButton label="Dismiss" onClick={() => workspace.dismissStopFailure()}>
              <X size={14} />
            </IconButton>
          </div>
        )}
        {draft.uncertain && (
          <div className="uncertain-draft">
            <AlertCircle size={16} />
            <span>Delivery uncertain. Check the transcript before sending again.</span>
            <button
              type="button"
              onClick={() => conversation && run(() => workspace.loadConversation(conversation.address))}
            >
              Refresh
            </button>
            <button
              type="button"
              onClick={() => {
                if (window.confirm("The gateway may have accepted this message. Keep it as a draft anyway?"))
                  workspace.updateDraft({ uncertain: undefined });
              }}
            >
              Keep draft
            </button>
          </div>
        )}
        <div
          role="presentation"
          className={`composer ${dragging ? "dragging" : ""}`}
          onDragOver={(event) => {
            event.preventDefault();
            setDragging(true);
          }}
          onDragLeave={() => setDragging(false)}
          onDrop={(event) => {
            event.preventDefault();
            setDragging(false);
            run(() => attach(event.dataTransfer.files));
          }}
        >
          {draft.attachments.length > 0 && (
            <div className="attachments">
              {draft.attachments.map((attachment) => (
                <div className="attachment-tile" key={attachment.id}>
                  <File size={21} />
                  <span>
                    {attachment.name}
                    <small>{(attachment.bytes / 1024).toFixed(0)} KB</small>
                  </span>
                  <IconButton
                    label={`Remove ${attachment.name}`}
                    onClick={() =>
                      workspace.updateDraft({
                        attachments: draft.attachments.filter((file) => file.id !== attachment.id),
                      })
                    }
                  >
                    <X size={13} />
                  </IconButton>
                </div>
              ))}
            </div>
          )}
          <div className="composer-options">
            <div className="model-control">
              <span aria-hidden="true">
                {choice?.name ??
                  (workspace.selectedHost?.choices.status === "loading" ? "Loading models…" : "Choose model")}
              </span>
              <select
                aria-label="Model"
                value={choice ? `${choice.provider}:${choice.id}` : ""}
                onChange={(event) => {
                  const next = available.find(
                    (choice) => `${choice.provider}:${choice.id}` === event.target.value,
                  );
                  run(() => workspace.chooseModel(next));
                }}
                disabled={!available.length}
              >
                <option value="" disabled>
                  {workspace.selectedHost?.choices.status === "loading" ? "Loading models…" : "Choose model"}
                </option>
                {(["codex", "claude", "antigravity"] as const satisfies Provider[]).map((group) => {
                  const options = available.filter((choice) => choice.provider === group);
                  return (
                    options.length > 0 && (
                      <optgroup key={group} label={providerNames[group]}>
                        {options.map((choice) => (
                          <option key={choice.id} value={`${choice.provider}:${choice.id}`}>
                            {choice.name}
                          </option>
                        ))}
                      </optgroup>
                    )
                  );
                })}
              </select>
              <ChevronDown size={14} strokeWidth={2.4} />
            </div>
            <span className="composer-spacer" />
            {contextUsage && <ContextWindowGauge usage={contextUsage} />}
            <div className="reasoning-control" title={`Reasoning: ${effortLabel(draft.effort)}`}>
              <ReasoningGauge efforts={choice?.efforts ?? []} effort={draft.effort} />
              <span className="reasoning-label">{effortLabel(draft.effort)}</span>
              <select
                aria-label="Reasoning effort"
                value={draft.effort}
                disabled={!choice}
                onChange={(event) => run(() => workspace.chooseReasoning(event.target.value))}
              >
                <option value="">Auto</option>
                {choice?.efforts.map((effort) => (
                  <option value={effort} key={effort}>
                    {effortLabel(effort)}
                  </option>
                ))}
              </select>
            </div>
            <SpeedControl choice={choice} />
          </div>
          <div className="composer-input">
            <IconButton
              label={uploading ? "Uploading attachment" : "Attach files"}
              onClick={() => fileInput.current?.click()}
              disabled={uploading || !workspace.selectedHost}
            >
              <Plus size={22} />
            </IconButton>
            <input
              ref={fileInput}
              hidden
              type="file"
              multiple
              onChange={(event) => event.target.files && run(() => attach(event.target.files as FileList))}
            />
            <textarea
              ref={textarea}
              aria-label="Message"
              placeholder={
                conversation?.activeTurnId
                  ? "Guide the next steps…"
                  : `Message ${providerNames[draft.provider]}…`
              }
              value={draft.text}
              maxLength={256000}
              onInput={(event) => editText(event.currentTarget.value)}
              onChange={(event) => editText(event.target.value)}
              onKeyDown={(event) => {
                if (event.nativeEvent.isComposing) return;
                if (event.key === "Enter" && !event.shiftKey && !event.altKey) {
                  event.preventDefault();
                  send("send");
                } else if (
                  event.key === "Escape" &&
                  stopState === "ready" &&
                  !document.querySelector("dialog[open], :popover-open")
                ) {
                  event.preventDefault();
                  event.stopPropagation();
                  run(() => workspace.interrupt());
                } else if (
                  (event.key === "ArrowUp" || event.key === "ArrowDown") &&
                  !event.shiftKey &&
                  !event.altKey &&
                  !event.metaKey &&
                  !event.ctrlKey
                )
                  recallSentPrompt(event.currentTarget, event.key === "ArrowUp", () =>
                    event.preventDefault(),
                  );
              }}
              onPaste={(event) => {
                if (event.clipboardData.files.length) {
                  event.preventDefault();
                  run(() => attach(event.clipboardData.files));
                }
              }}
              disabled={!workspace.selectedHost}
              rows={1}
            />
            {stopState !== "hidden" && (
              <button
                type="button"
                className="send-button stop-button"
                aria-label={stopState === "stopping" ? "Stopping" : "Stop"}
                title={stopState === "stopping" ? "Stopping" : "Stop"}
                disabled={stopState === "stopping"}
                onClick={() => run(() => workspace.interrupt())}
              >
                <Square size={14} fill="currentColor" />
              </button>
            )}
            <IconButton
              label="Open Voice Mode"
              onClick={openVoice}
              disabled={
                !workspace.selectedHost ||
                workspace.isSubmitting ||
                (conversation !== undefined && conversation.status !== "ready")
              }
            >
              <AudioLines size={20} />
            </IconButton>
            <DictationControl />
            {canQueue ? (
              <Menu
                label={sendLabel}
                className="send-button"
                icon={<ArrowUp size={19} />}
                primaryAction={() => send("send")}
              >
                <MenuItem icon={<CornerDownRight size={15} />} onSelect={() => send("send")}>
                  Steer
                </MenuItem>
                <MenuItem icon={<ListPlus size={15} />} onSelect={() => send("queue")}>
                  Queue
                </MenuItem>
              </Menu>
            ) : (
              <button
                type="button"
                className="send-button"
                aria-label={sendLabel}
                title={sendDisabledReason ?? sendLabel}
                disabled={Boolean(sendDisabledReason)}
                onClick={() => send("send")}
              >
                {working && !hasContent ? <Ellipsis size={19} /> : <ArrowUp size={19} />}
              </button>
            )}
          </div>
        </div>
        {uploading && (
          <div className="composer-status">
            <span>Uploading…</span>
          </div>
        )}
      </div>
    </div>
  );
}
