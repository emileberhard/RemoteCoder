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
import { Fragment, type Ref, useCallback, useImperativeHandle, useMemo, useRef, useState } from "react";
import { droppedFiles } from "../../../platform/dropped-files";
import { providerNames } from "../../../protocol/agent-provider";
import type { Provider } from "../../../protocol/boundary";
import {
  actionUnavailable,
  allowsAction,
  allowsSwitching,
  distinctActiveExecution,
} from "../../../protocol/conversation-switching";
import { supportsFeature } from "../../../workspace/antigravity-status";
import { draftHasContent } from "../../../workspace/composer-draft-store";
import { dispatchBlockLabel } from "../../../workspace/conversation-activity";
import {
  compactionBlocksSending,
  parseSlashCommand,
  slashCommandSuggestions,
} from "../../../workspace/conversation-compaction";
import type { Conversation } from "../../../workspace/conversation-session";
import { draftRecordingSpans } from "../../../workspace/dictation-editor";
import { userInputText } from "../../../workspace/sent-prompt-recall";
import { restorableSubmission } from "../../../workspace/submission-input";
import { ActivityIndicator } from "../../conversations/conversation-row";
import { IconButton } from "../../design-system/icon-button";
import { Menu, MenuItem } from "../../design-system/menu";
import { effortLabel } from "../../formatting";
import { useRun, useWorkspace } from "../../workspace-context";
import { DictationControl, DictationProvider, RecordingTiles, useDictation, useVoiceCall } from "../media";
import { PendingQuestionBar } from "../questions/pending-question-bar";
import { VisualPinChips } from "../visual/visual-viewer";
import { AttachmentTiles } from "./attachment-tiles";
import { ContextWindowGauge } from "./context-window-gauge";
import { ComposerRecording, ComposerTextField } from "./draft-recording";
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

type ComposerProps = { ref: Ref<ComposerHandle>; conversation?: Conversation };

export function Composer(props: ComposerProps) {
  return (
    <DictationProvider>
      <ComposerEditor {...props} />
    </DictationProvider>
  );
}

function ComposerEditor({ ref, conversation }: ComposerProps) {
  const workspace = useWorkspace();
  const run = useRun();
  const voice = useVoiceCall();
  const draft = workspace.draft;
  const choices = workspace.choices();
  const provider = conversation?.header.provider;
  const switching = conversation?.header.switching;
  const switchable = allowsSwitching(switching);
  const available = useMemo(
    () => choices.filter((choice) => !provider || switchable || choice.provider === provider),
    [choices, provider, switchable],
  );
  const running = distinctActiveExecution(switching);
  const runningModel =
    running &&
    (choices.find((choice) => choice.provider === running.provider && choice.id === running.model)?.name ??
      running.model ??
      providerNames[running.provider]);
  const runningName =
    runningModel && (running?.effort ? `${runningModel} · ${effortLabel(running.effort)}` : runningModel);
  const savedModelProvider = workspace
    .modelVisibilityChoices()
    .find(
      (choice) =>
        choice.provider === switching?.selection.provider && choice.id === switching.selection.model,
    )?.modelProvider;
  const handsOff = (choice: { provider: Provider; modelProvider?: string }) =>
    switching !== undefined &&
    (choice.provider !== switching.selection.provider || choice.modelProvider !== savedModelProvider);
  const choice = available.find((choice) => choice.id === draft.model && choice.provider === draft.provider);
  const { state: dictation, owner, recentAudio } = useDictation();
  const supported =
    workspace.sendsDictationAudio &&
    (choice?.dictationInput === "direct" || choice?.dictationInput === "file");
  const pendingRecording = supported && owner.current.key === workspace.draftKey && dictation.recording;
  const recordingSpans = supported
    ? draftRecordingSpans({
        ...draft,
        dictationClips: draft.dictationClips?.filter(
          (clip) => choice?.dictationInput === "direct" || !clip.directOnly,
        ),
      })
    : [];
  const finalSpan = { start: recordingSpans.at(-1)?.recordingSpan.end ?? 0, end: draft.text.length };
  const providerNotice = workspace.providerNotice(choice);
  const unavailable = workspace.modelUnavailable(choice);
  const settingsFeedback = workspace.settingsFeedback;
  const linkedAutomations = workspace.linkedAutomationCount;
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
  const send = (mode: "send" | "queue") => {
    if (!pendingRecording) run(() => workspace.send(mode));
  };
  const block = workspace.dispatchBlock;
  const externalActivity = workspace.selectedExternalActivity;
  const takeOverFailure = workspace.takeOverState?.failure;
  const compaction = workspace.compaction;
  const compacting = compactionBlocksSending(compaction);
  const command = parseSlashCommand(draft.text);
  const commandProvider = provider ?? draft.provider;
  const suggestions =
    !draft.dictationClips?.length &&
    (allowsAction(switching, "compact") ??
      supportsFeature(workspace.selectedHost?.antigravity, commandProvider, "compaction"))
      ? slashCommandSuggestions(draft.text)
      : [];
  const sendDisabledReason = pendingRecording
    ? "Wait for transcription to finish"
    : uploading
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
  const voiceGated = allowsAction(switching, "voice") === false;
  const canQueue =
    working &&
    hasContent &&
    !sendDisabledReason &&
    (allowsAction(switching, "queue") ??
      (conversation?.header.provider === "codex" ||
        (conversation?.header.provider === "claude" && workspace.claudeQueue(conversation.address.hostId)) ||
        (conversation?.header.provider === "antigravity" &&
          workspace.supports(conversation.address, "queue"))));
  const fieldActions = {
    send: () => send("send"),
    stop: stopState === "ready" ? () => run(() => workspace.interrupt()) : undefined,
    attach: (files: FileList) => run(() => attach(files)),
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
                      workspace.updateDraft({ text: entry.invocation, pastes: [] });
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
                                handsOff(choice) ? "⇄" : "",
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
                  {switching?.switchDisabledReason && (
                    <option value="switch-disabled" disabled>
                      {switching.switchDisabledReason}
                    </option>
                  )}
                </select>
                <ChevronDown size={14} strokeWidth={2.4} />
              </div>
              {runningName && <span className="running-model">Running on {runningName}</span>}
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
            {switching?.inputHold && (
              <div className="composer-notice neutral wraps" role="status">
                <span>{switching.inputHold.message}</span>
              </div>
            )}
            {linkedAutomations > 0 && (
              <div className="composer-notice neutral">
                <span>
                  {linkedAutomations === 1
                    ? "1 automation follows this chat"
                    : `${linkedAutomations} automations follow this chat`}
                </span>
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
              <button type="button" className="restore-everyone" onClick={() => workspace.restoreEveryone()}>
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
            {recordingSpans.map(({ key, clip, textSpan, recordingSpan }, index) => {
              const local = recentAudio.get(`${clip.uploadId}:${clip.sha256}`);
              return (
                <Fragment key={key}>
                  {draft.text.slice(textSpan.start, textSpan.end).trim().length > 0 && (
                    <ComposerTextField
                      span={textSpan}
                      label={`Message before recording ${index + 1}`}
                      {...fieldActions}
                    />
                  )}
                  <ComposerRecording clip={clip} span={recordingSpan} local={local} />
                </Fragment>
              );
            })}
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
                onChange={(event) => event.target.files && run(() => attach(event.target.files as FileList))}
              />
              <ComposerTextField
                fieldRef={textarea}
                span={finalSpan}
                placeholder={conversation?.activeTurnId ? "Guide the next steps…" : "Message…"}
                {...fieldActions}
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
                label={voiceGated ? `Voice Mode: ${actionUnavailable}` : "Open Voice Mode"}
                onClick={() => voice.open()}
                disabled={
                  voiceGated ||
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
            {pendingRecording && <ComposerRecording local={pendingRecording} pending />}
          </div>
        )}
      </div>
    </div>
  );
}
