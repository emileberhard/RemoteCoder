import {
  AlertCircle,
  AlertTriangle,
  ArrowUp,
  ChevronDown,
  CornerDownRight,
  Ellipsis,
  ListPlus,
  Minimize2,
  Pencil,
  PhoneCall,
  Plus,
  Shield,
  Square,
  UsersRound,
  X,
} from "lucide-react";
import { type Ref, useCallback, useImperativeHandle, useMemo, useRef, useState } from "react";
import { droppedFiles } from "../../../platform/dropped-files";
import { providerNames } from "../../../protocol/agent-provider";
import type { Provider } from "../../../protocol/boundary";
import { supportsFeature } from "../../../workspace/antigravity-status";
import { draftHasContent, type TextEdit } from "../../../workspace/composer-draft-store";
import {
  type DraftContent,
  draftContent,
  isChipPaste,
  nextPasteToken,
  pasteToken,
  retainedPastes,
} from "../../../workspace/composer-pastes";
import { dispatchBlockLabel } from "../../../workspace/conversation-activity";
import {
  compactionBlocksSending,
  parseSlashCommand,
  slashCommandSuggestions,
} from "../../../workspace/conversation-compaction";
import type { Conversation } from "../../../workspace/conversation-session";
import { sentPrompts, userInputText } from "../../../workspace/sent-prompt-recall";
import { restorableSubmission } from "../../../workspace/submission-input";
import { ActivityIndicator } from "../../conversations/conversation-row";
import { IconButton } from "../../design-system/icon-button";
import { Menu, MenuItem } from "../../design-system/menu";
import { effortLabel } from "../../formatting";
import { useRun, useWorkspace } from "../../workspace-context";
import { DictationControl, DictationProvider, RecordingTiles, useVoiceCall } from "../media";
import { PendingQuestionBar } from "../questions/pending-question-bar";
import { VisualPinChips } from "../visual/visual-viewer";
import { AttachmentTiles } from "./attachment-tiles";
import { ContextWindowGauge } from "./context-window-gauge";
import { ForkDraftLink } from "./fork-draft-link";
import { ObservationErrorControl } from "./observation-error";
import { ReasoningGauge } from "./reasoning-gauge";
import { SpeedControl } from "./speed-control";
import { TakeOverPanel } from "./take-over-panel";

export type ComposerHandle = Readonly<{
  focus(): void;
  attachFile(): void;
  dropTarget(active: boolean): void;
  drop(transfer: DataTransfer): void;
}>;

export function Composer({ ref, conversation }: { ref: Ref<ComposerHandle>; conversation?: Conversation }) {
  const workspace = useWorkspace();
  const run = useRun();
  const voice = useVoiceCall();
  const draft = workspace.draft;
  const choices = workspace.choices();
  const provider = conversation?.header.provider;
  const available = useMemo(
    () => choices.filter((choice) => !provider || choice.provider === provider),
    [choices, provider],
  );
  const choice = available.find((choice) => choice.id === draft.model && choice.provider === draft.provider);
  const providerNotice = workspace.providerNotice(choice);
  const unavailable = workspace.modelUnavailable(choice);
  const settingsFeedback = workspace.settingsFeedback;
  const gatewayWarning = workspace.gatewayWarning;
  const draftSaveError = workspace.draftSaveError;
  const metadata = conversation ? workspace.metadataStatus : undefined;
  const contextUsage = workspace.contextWindowUsage;
  const fileInput = useRef<HTMLInputElement>(null);
  const textarea = useRef<HTMLTextAreaElement>(null);
  const [dragging, setDragging] = useState(false);
  const attach = useCallback(
    (files: FileList | File[]) => {
      try {
        workspace.attachFiles(Array.from(files));
      } finally {
        if (fileInput.current) fileInput.current.value = "";
      }
    },
    [workspace],
  );
  useImperativeHandle(
    ref,
    () => ({
      focus: () => textarea.current?.focus(),
      attachFile: () => fileInput.current?.click(),
      dropTarget: setDragging,
      drop: (transfer) => {
        setDragging(false);
        const files = droppedFiles(transfer);
        run(async () => attach(await files));
      },
    }),
    [run, attach],
  );
  const pendingUploads = workspace.pendingUploads;
  const uploading = pendingUploads.length > 0;
  const send = (mode: "send" | "queue") => run(() => workspace.send(mode));
  const block = workspace.dispatchBlock;
  const externalActivity = workspace.selectedExternalActivity;
  const takeOverFailure = workspace.takeOverState?.failure;
  const compaction = workspace.compaction;
  const compacting = compactionBlocksSending(compaction);
  const command = parseSlashCommand(draft.text);
  const commandProvider = provider ?? draft.provider;
  const suggestions = supportsFeature(workspace.selectedHost?.antigravity, commandProvider, "compaction")
    ? slashCommandSuggestions(draft.text)
    : [];
  const sendDisabledReason = uploading
    ? "Wait for files to finish uploading"
    : compacting
      ? "Wait for compaction to finish or refresh its status"
      : block
        ? dispatchBlockLabel[block]
        : workspace.isSubmitting
          ? "Waiting for the current submission"
          : !choice
            ? (unavailable?.reason ?? "Choose an available model")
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
      (conversation?.header.provider === "claude" && workspace.claudeQueue(conversation.address.hostId)) ||
      (conversation?.header.provider === "antigravity" && workspace.supports(conversation.address, "queue")));
  const beforeInput = useRef<{ key: string; text: string; edit: TextEdit; kind: string }>(undefined);
  const bindTextarea = useCallback(
    (field: HTMLTextAreaElement | null) => {
      textarea.current = field;
      if (!field) return;
      const record = (event: InputEvent) => {
        beforeInput.current = {
          key: workspace.draftKey,
          text: field.value,
          kind: event.inputType,
          edit: { start: field.selectionStart, end: field.selectionEnd },
        };
      };
      field.addEventListener("beforeinput", record);
      return () => {
        field.removeEventListener("beforeinput", record);
        textarea.current = null;
        beforeInput.current = undefined;
      };
    },
    [workspace],
  );
  const editText = (text: string) => {
    const current = workspace.draft;
    const recorded = beforeInput.current;
    beforeInput.current = undefined;
    let edit: TextEdit | undefined;
    if (recorded?.key === workspace.draftKey && recorded.text === current.text) {
      edit = recorded.edit;
      const removed = current.text.length - text.length;
      if (edit.start === edit.end && removed > 0) {
        if (recorded.kind.endsWith("Backward")) edit = { start: edit.start - removed, end: edit.end };
        if (recorded.kind.endsWith("Forward")) edit = { start: edit.start, end: edit.end + removed };
      }
    }
    if (current.text === text && (!edit || edit.start === edit.end)) return;
    const pastes = current.pastes ?? [];
    const retained = retainedPastes(text, pastes);
    workspace.updateDraft(
      retained.length === pastes.length ? { text } : { text, pastes: retained },
      workspace.draftKey,
      edit,
    );
  };
  const pasteChip = (field: HTMLTextAreaElement, pasted: string) => {
    const current = workspace.draft;
    const pastes = current.pastes ?? [];
    const paste = { id: crypto.randomUUID(), token: nextPasteToken(pastes), text: pasted };
    const token = pasteToken(paste);
    const text = current.text.slice(0, field.selectionStart) + token + current.text.slice(field.selectionEnd);
    const caret = field.selectionStart + token.length;
    workspace.updateDraft({ text, pastes: retainedPastes(text, [...pastes, paste]) }, workspace.draftKey, {
      start: field.selectionStart,
      end: field.selectionEnd,
    });
    requestAnimationFrame(() => field.setSelectionRange(caret, caret));
  };
  const recall = useRef<{ key: string; index: number; text: string }>(undefined);
  const restoreContent = (content: DraftContent) =>
    workspace.updateDraft({ text: content.text, pastes: content.pastes, dictationClips: undefined });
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
    const runs = index < 0 ? [] : prompts[index];
    if (runs === undefined) return;
    consume();
    const content = draftContent(runs);
    recall.current = index < 0 ? undefined : { key: workspace.draftKey, index, text: content.text };
    restoreContent(content);
  };
  return (
    <DictationProvider>
      <div className="composer-dock">
        <div className="composer-width">
          {conversation?.queue.status === "ready" && conversation.queue.value.entries.length > 0 && (
            <div className="queued-messages">
              {conversation.queue.value.hold && (
                <p className="queue-hold">Paused: {conversation.queue.value.hold}</p>
              )}
              {conversation.queue.value.entries.map((entry) => (
                <div key={entry.id}>
                  <ListPlus size={13} />
                  <span>{userInputText(entry.input)}</span>
                  {conversation.activeTurnId === null && (
                    <IconButton
                      label="Send Now"
                      disabled={workspace.isSubmitting}
                      onClick={() => run(() => workspace.startQueued(entry.id))}
                    >
                      <ArrowUp size={14} />
                    </IconButton>
                  )}
                  {restorableSubmission(entry.input, conversation.address.hostId) !== undefined && (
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
              <span>Delivery uncertain. Check the queue and transcript before sending again.</span>
              <button
                type="button"
                disabled={workspace.isSubmitting}
                onClick={() => conversation && run(() => workspace.loadConversation(conversation.address))}
              >
                Refresh
              </button>
              <button
                type="button"
                disabled={workspace.isSubmitting}
                onClick={() => {
                  if (
                    window.confirm("This message may still be queued or may have run. Keep the draft anyway?")
                  )
                    workspace.keepUncertainDraft();
                }}
              >
                Keep draft
              </button>
            </div>
          )}
          {compaction && compaction.phase.kind !== "completed" && (
            <div className={`composer-notice ${compacting ? "neutral" : ""}`}>
              <span>
                {compaction.phase.kind === "requesting" || compaction.phase.kind === "running"
                  ? "Compacting context…"
                  : compaction.phase.kind === "unconfirmed"
                    ? "Compaction status is unconfirmed. Refresh it before sending."
                    : compaction.phase.kind === "interrupted"
                      ? "Compaction was stopped."
                      : compaction.phase.message}
              </span>
              {compaction.phase.kind === "unconfirmed" && (
                <button type="button" onClick={() => run(() => workspace.refreshCompactionStatus())}>
                  Refresh
                </button>
              )}
              {!compacting && (
                <IconButton label="Dismiss" onClick={() => workspace.dismissCompaction()}>
                  <X size={14} />
                </IconButton>
              )}
            </div>
          )}
          {takeOverFailure && (
            <div className="composer-notice">
              <span>{takeOverFailure}</span>
              <IconButton label="Dismiss" onClick={() => workspace.dismissTakeOverFailure()}>
                <X size={14} />
              </IconButton>
            </div>
          )}
          {block === "otherClient" ? (
            <TakeOverPanel
              activity={workspace.selectedExternalActivity}
              takingOver={workspace.takeOverState?.pending === true}
              takeOver={() =>
                run(async () => {
                  await workspace.takeOver();
                  if (workspace.dispatchBlock !== "otherClient") textarea.current?.focus();
                })
              }
            />
          ) : (
            <div role="presentation" className={`composer ${dragging ? "dragging" : ""}`}>
              {suggestions.length > 0 && (
                <div className="command-suggestions" role="listbox" aria-label="Commands">
                  {suggestions.map((entry) => (
                    <button
                      type="button"
                      role="option"
                      aria-selected={draft.text.trim().toLowerCase() === entry.invocation}
                      key={entry.command}
                      onClick={() => {
                        editText(entry.invocation);
                        textarea.current?.focus();
                      }}
                    >
                      <Minimize2 size={16} />
                      <span>
                        <code>{entry.invocation}</code>
                        <small>{entry.summary}</small>
                      </span>
                    </button>
                  ))}
                  {command.kind !== "message" && workspace.compactionUnavailableReason && (
                    <p>{workspace.compactionUnavailableReason}</p>
                  )}
                </div>
              )}
              {block && (
                <div className="dispatch-block-strip">
                  {externalActivity && <ActivityIndicator state={externalActivity} labeled />}
                  <span>{dispatchBlockLabel[block]}</span>
                </div>
              )}
              <AttachmentTiles
                recordings={<RecordingTiles />}
                pastes={draft.pastes ?? []}
                attachments={draft.attachments}
                pending={pendingUploads}
                hostId={workspace.selectedHost?.host.id}
                cwd={draft.cwd}
              />
              <div className="composer-options">
                <div className="model-control">
                  <span aria-hidden="true">
                    {choice?.daybreakBlue && <Shield size={13} className="daybreak-blue" />}
                    {choice?.name ??
                      (workspace.selectedHost?.choices.status === "loading"
                        ? "Loading models…"
                        : "Choose model")}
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
                      {workspace.selectedHost?.choices.status === "loading"
                        ? "Loading models…"
                        : "Choose model"}
                    </option>
                    {(["codex", "claude", "antigravity"] as const satisfies Provider[]).map((group) => {
                      const options = available.filter((choice) => choice.provider === group);
                      return (
                        options.length > 0 && (
                          <optgroup key={group} label={providerNames[group]}>
                            {options.map((choice) => (
                              <option key={choice.id} value={`${choice.provider}:${choice.id}`}>
                                {[
                                  workspace.modelImpaired(choice) ? "⚠︎" : "",
                                  choice.name,
                                  choice.daybreakBlue ? "· Daybreak Blue" : "",
                                ]
                                  .filter(Boolean)
                                  .join(" ")}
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
                {conversation?.observationError && (
                  <ObservationErrorControl
                    message={conversation.observationError}
                    retry={() => run(() => workspace.loadConversation(conversation.address))}
                  />
                )}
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
              {settingsFeedback && (
                <div className={`composer-notice ${settingsFeedback.kind === "failure" ? "" : "neutral"}`}>
                  <span>{settingsFeedback.message}</span>
                  {settingsFeedback.kind === "failure" && (
                    <button type="button" onClick={() => run(() => workspace.retrySettings())}>
                      Retry
                    </button>
                  )}
                  <IconButton label="Dismiss" onClick={() => workspace.dismissSettingsFeedback()}>
                    <X size={14} />
                  </IconButton>
                </div>
              )}
              {gatewayWarning && (
                <div className="composer-notice neutral">
                  <span>{gatewayWarning}</span>
                  <IconButton label="Dismiss" onClick={() => workspace.dismissGatewayWarning()}>
                    <X size={14} />
                  </IconButton>
                </div>
              )}
              {draftSaveError && (
                <div className="composer-notice wraps">
                  <span>{draftSaveError}</span>
                  <button type="button" onClick={() => workspace.retryDraftSave()}>
                    Retry saving draft
                  </button>
                </div>
              )}
              {unavailable && (
                <div className="composer-notice neutral">
                  <span>{unavailable.reason}</span>
                  {unavailable.retry && (
                    <button type="button" onClick={() => run(() => workspace.retryModelSettings())}>
                      Retry
                    </button>
                  )}
                </div>
              )}
              {metadata?.conflict ? (
                <div className="composer-notice neutral wraps">
                  <span>
                    Saved preferences changed on another device. Your local choice has been preserved.
                  </span>
                  <button type="button" onClick={() => run(() => workspace.resolveMetadataConflict(true))}>
                    Keep local preference
                  </button>
                  <button type="button" onClick={() => run(() => workspace.resolveMetadataConflict(false))}>
                    Use saved preference
                  </button>
                </div>
              ) : (
                metadata?.error && (
                  <div className="composer-notice wraps">
                    <span>{metadata.error}</span>
                    <button type="button" onClick={() => run(() => workspace.retryMetadataSync())}>
                      Retry settings sync
                    </button>
                  </div>
                )
              )}
              {!!draft.dictationRestores?.length && (
                <button
                  type="button"
                  className="restore-everyone"
                  onClick={() => workspace.restoreEveryone()}
                >
                  <UsersRound size={13} aria-hidden="true" />
                  Restore Everyone
                </button>
              )}
              {providerNotice && (
                <p className="provider-notice">
                  <AlertTriangle size={13} aria-hidden="true" />
                  {providerNotice}
                </p>
              )}
              <div className="composer-input">
                <IconButton
                  label="Attach files"
                  onClick={() => fileInput.current?.click()}
                  disabled={!workspace.selectedHost}
                >
                  <Plus size={22} />
                </IconButton>
                <input
                  ref={fileInput}
                  hidden
                  type="file"
                  multiple
                  onChange={(event) =>
                    event.target.files && run(() => attach(event.target.files as FileList))
                  }
                />
                <textarea
                  ref={bindTextarea}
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
                      return;
                    }
                    const pasted = event.clipboardData.getData("text/plain");
                    if (isChipPaste(pasted)) {
                      event.preventDefault();
                      pasteChip(event.currentTarget, pasted);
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
                  onClick={() => voice.open()}
                  disabled={
                    !workspace.selectedHost ||
                    workspace.isSubmitting ||
                    (conversation !== undefined && conversation.status !== "ready")
                  }
                >
                  <PhoneCall size={20} />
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
          )}
        </div>
      </div>
    </DictationProvider>
  );
}
