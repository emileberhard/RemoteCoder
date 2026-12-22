import {
  conversationAddress,
  decodeAddress,
  requireCurrentEnrollment,
  sameBinding,
} from "../execution-context";
import { type Rpc, RpcError } from "../gateway";
import { canonicalModelID } from "../preferences";
import { providerForThread, providerNames, providerTraits } from "../protocol/agent-provider";
import {
  type Address,
  addressKey,
  array,
  type Entry,
  entry,
  identifier,
  inputParts,
  object,
  type QueuedSubmission,
  string,
} from "../protocol/boundary";
import {
  actionUnavailable,
  allowsAction,
  chosenSelection,
  type InputReceipt,
  inputReceipt,
  receiptOutcome,
  rejectsSteer,
  sameSelection,
  switchHeader,
} from "../protocol/conversation-switching";
import { supportsFeature } from "./antigravity-status";
import { appendAttachedFiles } from "./attached-files";
import {
  blank,
  type ComposerDraftStore,
  type Draft,
  fastServiceTier,
  maximumDraftDocumentLength,
  maximumDraftTextLength,
  reportedServiceTier,
  restorableClips,
  supportedServiceTier,
} from "./composer-draft-store";
import { draftPrompt, draftRuns, restorablePastes } from "./composer-pastes";
import { dispatchBlock, dispatchBlockMessage } from "./conversation-activity";
import {
  ConversationCompactions,
  compactionBlocksSending,
  parseSlashCommand,
  type SlashCommandInput,
  slashCommandError,
} from "./conversation-compaction";
import { type ConversationHeader, conversationHeader, withSwitchHeader } from "./conversation-header";
import type { Conversation, Row } from "./conversation-session";
import type { ConversationSessions } from "./conversation-sessions";
import { type HostServices, type HostState, type ModelChoice, threadProvider } from "./host-services";
import { encodeInlinePrompt } from "./inline-pasted-text";
import { failure } from "./load-state";
import { userInputText } from "./sent-prompt-recall";
import {
  appendSubmission,
  buildDictatedInput,
  type PromptPart,
  restorableSubmission,
  restoreQueuedAttachments,
  textPart,
} from "./submission-input";
import { type StopState, stopTurnNotRunning, TurnStops } from "./turn-stops";
import { pinnedVisual, type VisualPin } from "./visual-context";
export type SubmissionReceipt = {
  address: Address;
  draftKey: string;
  revision: number;
  destinationRevision: number;
  override?: true;
  queued?: true;
  input?: readonly PromptPart[];
  steer?: {
    entry: Entry;
    input: Pick<Draft, "text" | "attachments" | "pastes" | "visualPins" | "dictationClips">;
    acknowledged: boolean;
  };
};

class DraftChangedBeforeSending extends Error {
  constructor() {
    super("The draft or model changed before sending. Send the updated draft when ready.");
  }
}

class SubmissionRefused extends Error {
  readonly receipt: InputReceipt;
  constructor(message: string, receipt: InputReceipt) {
    super(message);
    this.receipt = receipt;
  }
}
function rejectedNativeSteer(error: unknown, threadId: string, turnId: string) {
  if (!(error instanceof RpcError) || !stopTurnNotRunning(error)) return false;
  const data = object(error.data);
  return data.threadId === threadId && (data.turnId == null || data.turnId === turnId);
}
const receiptReadWindowMs = 120000;

async function submitToSwitchedChat(
  rpc: Rpc,
  params: Record<string, unknown> & { threadId: string; inputId: string },
  options: { beforeSend?: () => void; signal: AbortSignal },
): Promise<{ turnId: string }> {
  let receipt: InputReceipt | undefined;
  let unresolved: unknown;
  try {
    receipt = inputReceipt(await rpc.call("conversation/input/submit", params, options));
  } catch (error) {
    if (error instanceof RpcError || error instanceof DraftChangedBeforeSending || options.signal.aborted)
      throw error;
    unresolved = error;
  }
  let delay = 500;
  const deadline = Date.now() + receiptReadWindowMs;
  while ((!receipt || receiptOutcome(receipt).kind === "pending") && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, delay));
    options.signal.throwIfAborted();
    delay = Math.min(delay * 2, 5000);
    try {
      receipt = inputReceipt(
        await rpc.call(
          "conversation/input/read",
          { threadId: params.threadId, inputId: params.inputId },
          { signal: options.signal },
        ),
      );
    } catch (error) {
      if (options.signal.aborted) throw error;
      if (error instanceof RpcError) break;
    }
  }
  if (!receipt) throw unresolved;
  if (
    receipt.threadId !== params.threadId ||
    receipt.inputId !== params.inputId ||
    (params.expectedTurnId && receipt.turnId && receipt.turnId !== params.expectedTurnId)
  )
    throw new Error("The gateway returned a receipt for another message or reply.");
  const outcome = receiptOutcome(receipt);
  switch (outcome.kind) {
    case "started":
    case "steered":
      return { turnId: outcome.turnId };
    case "notSent":
      throw new SubmissionRefused(outcome.reason, receipt);
    case "pending":
      throw new Error("The gateway hasn't confirmed this message yet.");
    case "uncertain":
      throw new Error(outcome.reason);
  }
}

function requireCurrentDraft(isCurrent?: () => boolean) {
  if (isCurrent && !isCurrent()) throw new DraftChangedBeforeSending();
}

function sameSendChoice(a: ModelChoice | undefined, b: ModelChoice | undefined) {
  return (
    a?.id === b?.id &&
    a?.provider === b?.provider &&
    a?.modelProvider === b?.modelProvider &&
    a?.dictationInput === b?.dictationInput &&
    a?.daybreakBlue === b?.daybreakBlue &&
    a?.fast === b?.fast &&
    a?.ultrafast === b?.ultrafast
  );
}

function uncertainQueueChange(error: unknown) {
  return (
    !(error instanceof RpcError) ||
    (typeof error.data === "object" &&
      error.data !== null &&
      (error.data as Record<string, unknown>).kind === "queueChangeUncertain")
  );
}

export class TurnDispatcher {
  private readonly admissions = new Set<string>();
  private readonly preparations = new Map<string, Promise<Conversation>>();
  private readonly receipts = new Map<string, SubmissionReceipt>();
  private readonly stops = new TurnStops();
  private readonly compactions = new ConversationCompactions();
  private readonly takeOvers = new Map<string, { pending: boolean; failure?: string }>();
  private readonly stopped = new Map<
    string,
    { turnId: string; acknowledged: boolean; continuing: boolean }
  >();
  constructor(
    private readonly hosts: HostServices,
    private readonly sessions: ConversationSessions,
    private readonly drafts: ComposerDraftStore,
    private readonly storage: Storage | undefined,
    private readonly current: () => {
      host: HostState | undefined;
      conversation: Conversation | undefined;
      draft: Draft;
      draftKey: string;
      selected: Address | undefined;
      selection: number;
    },
    private readonly actions: {
      choices(): ModelChoice[];
      sendsDictationAudio(): boolean;
      selectStarted(address: Address, fence: number): void;
      isRetired(): boolean;
      claudeQueue(hostId: string): boolean;
      visualPinContexts(pins: readonly VisualPin[]): string;
      sentVisualPins(pins: readonly VisualPin[]): void;
      publish(): void;
      report(error: unknown): void;
    },
  ) {}
  get pendingReceipts(): ReadonlyMap<string, SubmissionReceipt> {
    return this.receipts;
  }
  protectedDraftKeys() {
    return new Set([
      ...this.admissions.keys(),
      ...[...this.receipts.values()]
        .filter((receipt) => !receipt.steer?.acknowledged && !receipt.override)
        .flatMap((receipt) => [receipt.draftKey, addressKey(receipt.address)]),
    ]);
  }
  isSubmitting(key: string) {
    return this.admissions.has(key) || this.current().conversation?.submitting === true;
  }
  private publish() {
    this.actions.publish();
  }
  private report(error: unknown) {
    this.actions.report(error);
  }
  restore() {
    const saved = this.storage?.getItem("remotecoder.web.submissions.v1");
    if (saved && saved.length > 1024 * 1024) throw new Error("Saved submission receipts exceed capacity");
    if (saved)
      for (const pair of array(JSON.parse(saved), 64)) {
        const [id, value] = array(pair, 2);
        const receipt = object(value);
        const address = object(receipt.address);
        const parsed: SubmissionReceipt = {
          address: decodeAddress(address),
          draftKey: identifier(receipt.draftKey),
          revision: Number(receipt.revision),
          destinationRevision: Number(receipt.destinationRevision ?? receipt.revision),
          ...(receipt.override === true ? { override: true as const } : {}),
          ...(receipt.queued === true ? { queued: true as const } : {}),
          ...(receipt.input !== undefined
            ? {
                input: inputParts(receipt.input).map((part) => {
                  if (part.type !== "text" && part.type !== "rcDictation")
                    throw new Error("Saved submission contains unsupported input");
                  return part;
                }),
              }
            : {}),
        };
        if (receipt.steer !== undefined) {
          const steer = object(receipt.steer);
          const input = object(steer.input);
          const pastes = restorablePastes(input.pastes);
          if (!pastes) throw new Error("Saved steer has invalid pasted text");
          parsed.steer = {
            entry: entry(steer.entry),
            acknowledged: steer.acknowledged === true,
            input: {
              text: string(input.text),
              pastes,
              dictationClips: restorableClips(input.dictationClips, { text: string(input.text), pastes }),
              attachments: array(input.attachments).map((value) => {
                const file = object(value);
                const attachment = {
                  id: identifier(file.id),
                  name: string(file.name),
                  path: string(file.path),
                };
                if (file.bytes === undefined && file.type === undefined && file.sha256 === undefined)
                  return attachment;
                if (!Number.isSafeInteger(file.bytes) || Number(file.bytes) < 0)
                  throw new Error("Saved steer attachment has an invalid size");
                return {
                  ...attachment,
                  type: string(file.type),
                  sha256: string(file.sha256),
                  bytes: Number(file.bytes),
                };
              }),
              ...(input.visualPins !== undefined
                ? {
                    visualPins: array(input.visualPins, 36).map((value) => {
                      const pin = object(value);
                      return {
                        title: string(pin.title),
                        version: string(pin.version),
                        label: string(pin.label),
                        selector: string(pin.selector),
                      };
                    }),
                  }
                : {}),
            },
          };
        }
        if (
          parsed.steer &&
          (parsed.steer.entry.item.type !== "userMessage" || parsed.steer.entry.item.clientId !== id)
        )
          throw new Error("Saved steer receipt has an invalid client identity");
        if (
          !Number.isSafeInteger(parsed.revision) ||
          parsed.revision < 0 ||
          !Number.isSafeInteger(parsed.destinationRevision) ||
          parsed.destinationRevision < 0
        )
          throw new Error("Saved submission receipt has an invalid revision");
        this.receipts.set(identifier(id), parsed);
        if (parsed.steer?.acknowledged || parsed.override) continue;
        const key = addressKey(parsed.address);
        this.drafts.restoreUncertain(key, parsed.draftKey, identifier(id));
      }
  }
  private plainInput(draft: Draft) {
    const files = draft.attachments;
    const body = draft.text.trim();
    const context = draft.visualPins?.length ? this.actions.visualPinContexts(draft.visualPins) : "";
    const text = appendAttachedFiles(
      context
        ? [body && encodeInlinePrompt(draftRuns(body, draft.pastes ?? [])), context]
            .filter(Boolean)
            .join("\n\n")
        : draftPrompt(body, draft.pastes ?? []),
      files.map((file) => file.path),
    );
    if (!text) throw new Error("Write a message or attach a file first");
    return textPart(text);
  }
  private async validateExecution(host: HostState) {
    if (host.target.enrollment) {
      const physical = this.hosts.get(host.host.id);
      if (physical.accounts.status !== "ready") await this.hosts.refreshAccounts(host.host.id);
      if (physical.accounts.status !== "ready")
        throw new Error("Read this host's account directory before starting enrolled work");
      requireCurrentEnrollment(host.target, physical.accounts.value);
    }
    if (!this.hosts.present(host))
      throw new Error("The captured execution context was retired before dispatch");
  }
  private async startConversation(
    host: HostState,
    draft: Draft,
    draftKey: string,
    fence: number,
    serviceName: "RemoteCoder" | "RemoteCoder Voice",
    draftIsCurrent?: () => boolean,
  ) {
    if (!draft.cwd) throw new Error("Choose a host working directory first");
    const modelID = draft.provider === "claude" ? canonicalModelID(draft.model) : draft.model;
    const choice = (host.choices.status === "ready" ? host.choices.value : []).find(
      (choice) => choice.id === modelID && choice.provider === draft.provider,
    );
    if (!choice) throw new Error("Choose a model from the host catalog first");
    const fork = draft.forkPoint;
    const source = fork && {
      provider: threadProvider(host, fork.threadId),
      switched:
        (
          this.sessions.get(conversationAddress(host.target, fork.threadId))?.snapshot.header ??
          host.threads.find((thread) => thread.id === fork.threadId)
        )?.switching?.switched === true,
    };
    if (source && !source.switched && source.provider !== draft.provider) {
      const forkProvider = source.provider;
      const name = providerNames[forkProvider];
      throw new Error(`This edit forks a ${name} conversation. Choose a ${name} model before sending.`);
    }
    await this.validateExecution(host);
    requireCurrentDraft(draftIsCurrent);
    const validateDraft = draftIsCurrent && (() => requireCurrentDraft(draftIsCurrent));
    const release = this.sessions.reserve();
    let response: Record<string, unknown>;
    try {
      response = object(
        fork
          ? await host.rpc.call(
              "thread/fork",
              { threadId: fork.threadId, lastTurnId: fork.lastTurnId },
              { timeout: 150000, signal: host.controller.signal, beforeSend: validateDraft },
            )
          : await host.rpc.call(
              "thread/start",
              {
                model: draft.model,
                cwd: draft.cwd,
                approvalPolicy: "never",
                sandbox: "danger-full-access",
                serviceName,
                ...(serviceName === "RemoteCoder" && draft.provider !== "antigravity"
                  ? { acceptProviderFallback: true }
                  : {}),
                ...(providerTraits(draft.provider).speedTiers
                  ? {
                      serviceTier: supportedServiceTier(
                        draft.serviceTier === undefined ? (draft.fast ? "fast" : null) : draft.serviceTier,
                        choice,
                      ),
                    }
                  : {}),
                provider: draft.provider,
                ...(draft.effort ? { config: { model_reasoning_effort: draft.effort } } : {}),
              },
              { timeout: 150000, signal: host.controller.signal, beforeSend: validateDraft },
            ),
      );
      await this.validateExecution(host);
    } finally {
      release();
    }
    const rawThread = object(response.thread);
    const started = conversationHeader(
      {
        ...rawThread,
        model: rawThread.model ?? response.model,
        reasoningEffort: rawThread.reasoningEffort ?? response.reasoningEffort,
      },
      providerForThread(identifier(rawThread.id)),
    );
    const requestedTier = supportedServiceTier(
      draft.serviceTier === undefined ? (draft.fast ? "fast" : null) : draft.serviceTier,
      choice,
    );
    let header = started;
    let refusedChoice: unknown;
    if (started.switching?.switched) {
      try {
        header = await this.chooseInFork(host, started, choice, draft.effort, requestedTier);
      } catch (error) {
        refusedChoice = error;
      }
    }
    const reportedRoute = started.switching?.switched
      ? (choice.modelProvider ?? "openai")
      : rawThread.modelProvider;
    const changedRoute =
      header.provider !== draft.provider ||
      (header.model != null && header.model !== modelID) ||
      (typeof reportedRoute === "string" &&
        reportedRoute !== (choice.modelProvider ?? "openai") &&
        header.provider === "codex");
    const settings = {
      provider: header.provider,
      model: header.model ?? draft.model,
      effort:
        !changedRoute && draft.effort === ""
          ? ""
          : (header.reasoningEffort ?? (changedRoute ? "" : draft.effort)),
      serviceTier:
        header.extra && Object.hasOwn(header.extra, "serviceTier")
          ? reportedServiceTier(header.extra.serviceTier)
          : changedRoute
            ? undefined
            : requestedTier,
      fast:
        header.extra && Object.hasOwn(header.extra, "serviceTier")
          ? fastServiceTier(reportedServiceTier(header.extra.serviceTier))
          : !changedRoute &&
            draft.fast &&
            (draft.serviceTier === "ultrafast" ? choice.ultrafast === true : choice.fast),
    };
    const sourceIsCurrent = draftIsCurrent?.() ?? true;
    const address = conversationAddress(host.target, header.id);
    const destinationKey = addressKey(address);
    const session = this.sessions.admitStarted(host, address, header);
    const conversation = session.snapshot;
    this.hosts.recordThread(host, header);
    void this.sessions.rereadSwitchHeader(host, header.id);
    this.actions.selectStarted(address, fence);
    const sourceDraft = this.drafts.get(draftKey);
    const latest = sourceDraft ?? draft;
    const settingsUnchanged =
      latest.provider === draft.provider &&
      latest.model === draft.model &&
      latest.effort === draft.effort &&
      latest.fast === draft.fast &&
      latest.serviceTier === draft.serviceTier;
    const latestChoice = (host.choices.status === "ready" ? host.choices.value : []).find(
      (choice) =>
        choice.provider === latest.provider &&
        choice.id === (latest.provider === "claude" ? canonicalModelID(latest.model) : latest.model),
    );
    const latestRouteCompatible =
      latest.provider === header.provider &&
      latestChoice !== undefined &&
      (header.provider !== "codex" ||
        (latestChoice.modelProvider ?? "openai") === (reportedRoute ?? "openai"));
    const destinationDraft = this.drafts.update(
      {
        ...latest,
        forkPoint: undefined,
        ...(!latestRouteCompatible || settingsUnchanged
          ? {
              ...settings,
              fast:
                latestRouteCompatible && settings.serviceTier !== "ultrafast" ? latest.fast : settings.fast,
            }
          : {}),
      },
      destinationKey,
    );
    const destinationRevision =
      latest.revision === draft.revision ? (destinationDraft?.revision ?? draft.revision) : draft.revision;
    if (draftKey.startsWith("new:")) this.drafts.remove(draftKey);
    this.drafts.persist(true);
    this.publish();
    if (header.provider === "claude") {
      try {
        await this.sessions.syncClaudeSubscriptions(host);
      } catch (error) {
        session.setError(`Live subscription unavailable: ${failure(error)}`);
        this.publish();
      }
      await this.validateExecution(host);
    }
    if (refusedChoice) throw refusedChoice;
    return { conversation, destinationRevision, settings, sourceIsCurrent, destinationDraft };
  }
  private async chooseInFork(
    host: HostState,
    header: ConversationHeader,
    choice: ModelChoice,
    effort: string,
    serviceTier: string | null | undefined,
  ): Promise<ConversationHeader> {
    const { switching } = header;
    if (!switching) return header;
    const selection = chosenSelection(switching.selection, choice, effort, serviceTier);
    if (sameSelection(selection, switching.selection)) return header;
    const result = object(
      await host.rpc.call(
        "conversation/settings/update",
        {
          threadId: switching.threadId,
          requestId: crypto.randomUUID(),
          expectedRevision: switching.revision,
          selection,
        },
        { timeout: 90000, signal: host.controller.signal },
      ),
    );
    if (result.status !== "saved") throw new Error("The fork's model could not be chosen");
    return withSwitchHeader(header, switchHeader(result.conversation));
  }
  prepareVoiceConversation(): Promise<Conversation> {
    const key = this.current().draftKey;
    const pending = this.preparations.get(key);
    if (pending) return pending;
    if (this.admissions.has(key))
      return Promise.reject(new Error("This draft already has an operation awaiting acknowledgment"));
    const host = this.current().host;
    if (!host) return Promise.reject(new Error("Choose a configured host first"));
    const selected = this.current().conversation;
    if (this.current().selected && !selected)
      return Promise.reject(new Error("Wait for the selected conversation header to load"));
    if (selected) {
      if (selected.status !== "ready" || selected.submitting)
        return Promise.reject(new Error("Wait for this conversation to finish loading or submitting"));
      return this.validateExecution(host)
        .then(() => this.verifyDispatchAllowed(host, selected.address))
        .then(() => selected);
    }
    const draft = { ...this.current().draft, attachments: [...this.current().draft.attachments] };
    const fence = this.current().selection;
    this.admissions.add(key);
    this.publish();
    const operation = this.startConversation(host, draft, key, fence, "RemoteCoder Voice")
      .then(({ conversation }) => conversation)
      .finally(() => {
        this.preparations.delete(key);
        this.admissions.delete(key);
        this.publish();
      });
    this.preparations.set(key, operation);
    return operation;
  }
  async send(mode: "send" | "queue" = "send", override?: string) {
    const key = this.current().draftKey;
    if (this.admissions.has(key)) throw new Error("This draft is already being submitted");
    const command = override ? { kind: "message" as const } : parseSlashCommand(this.current().draft.text);
    this.admissions.add(key);
    this.publish();
    try {
      if (command.kind !== "message") return await this.compact(command);
      return await this.dispatchSend(mode, override);
    } finally {
      this.admissions.delete(key);
      this.publish();
    }
  }
  private async dispatchSend(mode: "send" | "queue", override?: string | Draft) {
    const host = this.current().host;
    if (!host) throw new Error("Choose a configured host first");
    const draftKey = this.current().draftKey;
    const draft = {
      ...this.current().draft,
      ...(typeof override === "string"
        ? { text: override, attachments: [], pastes: [], visualPins: undefined, dictationClips: undefined }
        : override),
    };
    if (mode === "queue" && draft.provider === "claude" && !this.actions.claudeQueue(host.host.id))
      throw new Error("This host does not support queued Claude messages.");
    if (mode === "queue" && !supportsFeature(host.antigravity, draft.provider, "queue"))
      throw new Error("This host does not support queued Gemini messages.");
    const plain = draft.dictationClips?.length ? undefined : this.plainInput(draft);
    const fence = this.current().selection;
    if (!draft.cwd) throw new Error("Choose a host working directory before sending");
    if (draft.uncertain)
      throw new Error(
        "This draft has an uncertain delivery. Refresh the conversation and explicitly keep or discard it before resending.",
      );
    const choice = this.actions
      .choices()
      .find((candidate) => candidate.id === draft.model && candidate.provider === draft.provider);
    const hostChoice = (provider: Draft["provider"], model: string) =>
      (host.choices.status === "ready" ? host.choices.value : []).find(
        (entry) => entry.id === model && entry.provider === provider,
      );
    if (!choice) throw new Error("Choose a model from the host catalog before sending");
    const sourceDraft = this.drafts.get(draftKey);
    let expectedKey = draftKey;
    let expectedDraft = sourceDraft;
    let expectedProvider = draft.provider;
    let expectedModel = draft.model;
    let expectedChoice = hostChoice(expectedProvider, expectedModel);
    const draftIsCurrent = override
      ? undefined
      : () =>
          !this.actions.isRetired() &&
          this.hosts.present(host) &&
          this.drafts.get(expectedKey) === expectedDraft &&
          !expectedDraft?.uncertain &&
          sameSendChoice(expectedChoice, hostChoice(expectedProvider, expectedModel));
    const validateDraft = draftIsCurrent && (() => requireCurrentDraft(draftIsCurrent));
    let settings = {
      model: draft.model,
      effort: draft.effort,
      fast: draft.fast && choice.fast,
      serviceTier: supportedServiceTier(draft.serviceTier, choice),
    };
    let executingChoice: ModelChoice | undefined = choice;
    let conversation = this.current().conversation;
    if (this.current().selected && !conversation)
      throw new Error("Wait for the selected conversation header to load");
    let steerTurnId = mode === "queue" ? null : conversation?.activeTurnId;
    await this.validateExecution(host);

    if (conversation && (conversation.newer || conversation.historyReloadRequired)) {
      const session = this.sessions.get(conversation.address);
      if (!session) throw new Error("The conversation owner is unavailable");
      if (!(await session.load()))
        throw new Error("The conversation refresh was superseded. Wait for it to finish before sending.");
    }
    if (conversation && conversation.status !== "ready")
      throw new Error("Wait for the conversation to finish loading before sending.");
    const readyController = conversation?.controller;

    if (conversation && conversation.activeTurnId === undefined && mode === "send") {
      await this.readActivity(host);
      if (conversation.activeTurnId === undefined)
        throw new Error("Turn status is unavailable. Refresh its authoritative status before sending.");
    }
    if (steerTurnId === undefined && conversation) steerTurnId = conversation.activeTurnId;
    if (conversation && conversation.activeTurnId === null && mode === "send" && !steerTurnId)
      await this.verifyDispatchAllowed(host, conversation.address);
    if (conversation && (conversation.status !== "ready" || conversation.controller !== readyController))
      throw new Error("The conversation refreshed while sending. Wait for it to finish and try again.");
    if (conversation?.submitting) throw new Error("A submission is still waiting for acknowledgment");
    if (conversation && compactionBlocksSending(this.compactions.get(addressKey(conversation.address))))
      throw new Error("Wait for compaction to finish or refresh its status");
    validateDraft?.();
    const clientId = crypto.randomUUID();
    let destinationRevision = draft.revision;
    if (!conversation) {
      const started = await this.startConversation(
        host,
        draft,
        draftKey,
        fence,
        "RemoteCoder",
        draftIsCurrent,
      );
      ({ conversation, destinationRevision, settings } = started);
      if (!started.sourceIsCurrent) throw new DraftChangedBeforeSending();
      expectedKey = addressKey(conversation.address);
      expectedDraft = started.destinationDraft;
      expectedProvider = started.settings.provider;
      expectedModel = settings.model;
      expectedChoice = hostChoice(expectedProvider, expectedModel);
      validateDraft?.();
      executingChoice = expectedChoice;
      if (settings.serviceTier === "ultrafast")
        settings.serviceTier = executingChoice?.ultrafast ? "ultrafast" : undefined;
    }
    const current = conversation;
    const destinationKey = addressKey(current.address);
    const session = this.sessions.get(current.address);
    if (!session) throw new Error("The conversation owner is unavailable");
    if (
      mode === "send" &&
      current.activeTurnId &&
      current.header.provider === "antigravity" &&
      !host.antigravity?.steersRunningTurns
    )
      throw new Error("This host's Gemini cannot take a message while it works. Wait for it or stop it.");
    if (!plain && host.connection) await host.connection.connect();
    const switched = current.header.switching?.switched === true;
    if (mode !== "queue" && current.resumeRequired && !switched) {
      await host.rpc.call(
        "thread/resume",
        { threadId: current.address.threadId, excludeTurns: true },
        { timeout: 150000 },
      );
      session.markResumed();
    }
    validateDraft?.();

    const context =
      !plain && draft.visualPins?.length ? this.actions.visualPinContexts(draft.visualPins) : "";
    const dictationMode = this.actions.sendsDictationAudio() ? executingChoice?.dictationInput : "text";
    const { input, fallbacks } = plain
      ? { input: [plain], fallbacks: [] }
      : buildDictatedInput(draft, context, dictationMode, (clip) => {
          if (clip.hostId !== host.host.id) return "The recording belongs to another host.";
          if (!host.dictationAudioV1 || (dictationMode !== "direct" && dictationMode !== "file"))
            return "The selected model route does not support dictation audio.";
        });
    if (!input.length) throw new Error("Write a message or attach a file first");
    const display = userInputText(input);
    const uploaded = new Set(input.flatMap((part) => (part.type === "rcDictation" ? [part.uploadId] : [])));
    session.setSubmitting(true);
    let submitted = false;
    let accepted = false;
    const optimistic: Entry = {
      turnId: steerTurnId ?? `submission-${clientId}`,
      item: {
        type: "userMessage",
        id: clientId,
        clientId,
        content: uploaded.size ? input : [textPart(display)],
      },
      startedAtMs: Date.now(),
      completedAtMs: null,
      isComplete: true,
    };
    session.appendSubmission(optimistic, fallbacks.length ? fallbacks : undefined);
    const delivery = (value: Row["delivery"], error?: string) =>
      session.setDelivery(clientId, Boolean(steerTurnId), value, error);
    delivery("sending");
    this.publish();
    try {
      validateDraft?.();
      let result: Record<string, unknown>;
      if (this.receipts.size >= 64)
        throw new Error(
          "Too many unresolved submission receipts. Resolve unconfirmed submissions in their conversations before sending more.",
        );
      this.receipts.set(clientId, {
        address: current.address,
        draftKey,
        revision: draft.revision,
        destinationRevision,
        input,
        ...(mode === "queue" ? { queued: true as const } : {}),
        ...(override ? { override: true as const } : {}),
        ...(steerTurnId
          ? {
              steer: {
                entry: optimistic,
                input: structuredClone({
                  text: draft.text,
                  attachments: draft.attachments,
                  pastes: draft.pastes ?? [],
                  dictationClips: draft.dictationClips?.filter((clip) => uploaded.has(clip.uploadId)),
                  ...(draft.visualPins?.length ? { visualPins: draft.visualPins } : {}),
                }),
                acknowledged: false,
              },
            }
          : {}),
      });
      this.drafts.persist(true);
      this.persistReceipts();
      validateDraft?.();
      const preview = display.slice(0, 512);
      this.hosts.seedThreadPreview(host, current.address.threadId, preview);
      session.seedPreview(preview);
      this.publish();
      validateDraft?.();
      submitted = true;
      const dispatchOptions = { beforeSend: validateDraft };
      if (mode === "queue")
        result = object(
          await host.rpc.call(
            "thread/queue/add",
            {
              threadId: current.address.threadId,
              input,
              clientUserMessageId: clientId,
            },
            dispatchOptions,
          ),
        );
      else if (switched)
        result = await submitToSwitchedChat(
          host.rpc,
          {
            threadId: current.address.threadId,
            inputId: clientId,
            input,
            ...(steerTurnId
              ? { ifActive: "steer", expectedTurnId: steerTurnId }
              : {
                  ifActive: "queue",
                  expectedRevision: current.header.switching?.revision,
                  ...(executingChoice?.daybreakBlue ? { cyberAccessProgram: "daybreakBlue" } : {}),
                }),
          },
          { ...dispatchOptions, signal: host.controller.signal },
        );
      else if (steerTurnId)
        result = object(
          await host.rpc.call(
            "turn/steer",
            {
              threadId: current.address.threadId,
              input,
              expectedTurnId: steerTurnId,
              clientUserMessageId: clientId,
            },
            dispatchOptions,
          ),
        );
      else
        result = object(
          await host.rpc.call(
            "turn/start",
            {
              threadId: current.address.threadId,
              input,
              clientUserMessageId: clientId,
              model: settings.model,
              ...(executingChoice?.daybreakBlue ? { cyberAccessProgram: "daybreakBlue" } : {}),
              effort: settings.effort || null,
              cwd: current.header.cwd,
              approvalPolicy: "never",
              sandboxPolicy: { type: "dangerFullAccess" },
              ...(providerTraits(current.header.provider).speedTiers
                ? { serviceTier: settings.serviceTier }
                : {}),
            },
            dispatchOptions,
          ),
        );
      if (mode !== "queue") {
        const turnId = result.turn ? identifier(object(result.turn).id) : identifier(result.turnId);
        if (steerTurnId && turnId !== steerTurnId)
          throw new Error("The steer acknowledgement changed its owning turn");
        if (!steerTurnId) session.admitTurn(turnId);
      }
      accepted = true;
      delivery(
        steerTurnId && current.activeTurnId !== undefined && current.activeTurnId !== steerTurnId
          ? "uncertain"
          : "admitted",
      );
      const receipt = this.receipts.get(clientId);
      if (receipt?.steer) receipt.steer.acknowledged = true;
      else this.receipts.delete(clientId);
      try {
        this.persistReceipts();
      } catch {
        this.report(
          "The gateway accepted the message, but its saved receipt could not be updated. Refresh after reloading.",
        );
      }
      if (!override) {
        if (this.drafts.snapshot.get(draftKey)?.revision === draft.revision)
          this.drafts.update(
            { text: "", attachments: [], pastes: [], visualPins: undefined, uncertain: undefined },
            draftKey,
          );
        if (
          destinationKey !== draftKey &&
          this.drafts.snapshot.get(destinationKey)?.revision === destinationRevision
        )
          this.drafts.update(
            { text: "", attachments: [], pastes: [], visualPins: undefined, uncertain: undefined },
            destinationKey,
          );
        if (draft.visualPins?.length) this.actions.sentVisualPins(draft.visualPins);
      }
      if (mode === "queue") {
        session.removeSubmission(clientId);
        await session.refreshQueue();
      }
      if (draft.forkPoint) void session.load();
      this.drafts.persist();
    } catch (error) {
      if (accepted) throw error;
      if (error instanceof SubmissionRefused && error.receipt.disposition === "conflict")
        void this.hosts
          .resolveSwitchHeader(host, current.address.threadId)
          .then((header) => header && this.sessions.acceptSwitchHeader(host, header))
          .catch(() => undefined);
      if (submitted && steerTurnId && !override && this.receipts.has(clientId) && !this.actions.isRetired()) {
        const refused = switched
          ? error instanceof SubmissionRefused &&
            (rejectsSteer(error.receipt) || error.receipt.disposition === "wait")
          : rejectedNativeSteer(error, current.address.threadId, steerTurnId);
        if (refused) {
          delivery("failed", failure(error));
          this.restoreSteer(current.address, clientId);
          await this.readActivity(host);
          throw error;
        }
      }
      const canceledDraft = error instanceof DraftChangedBeforeSending;
      const uncertain =
        submitted &&
        this.receipts.has(clientId) &&
        !canceledDraft &&
        (mode === "queue"
          ? uncertainQueueChange(error)
          : !(error instanceof RpcError || error instanceof SubmissionRefused));
      if (!uncertain) {
        if (this.receipts.delete(clientId)) this.persistReceipts();
      }
      if (canceledDraft) session.removeSubmission(clientId);
      else delivery(uncertain ? "uncertain" : "failed", failure(error));
      if (uncertain && !override) this.drafts.update({ uncertain: clientId }, addressKey(current.address));
      this.drafts.persist();
      if (uncertain) {
        if (mode === "queue") await session.refreshQueue();
        else await session.load();
      }
      throw error;
    } finally {
      session.setSubmitting(false);
      this.publish();
    }
  }
  compaction(address: Address | undefined) {
    return address ? this.compactions.get(addressKey(address)) : undefined;
  }
  observe(address: Address, method: string, params: Record<string, unknown>) {
    this.compactions.observe(addressKey(address), method, params);
  }
  dismissCompaction(address: Address) {
    this.compactions.dismiss(addressKey(address));
    this.publish();
  }
  compactionUnavailableReason(): string | undefined {
    const { host, conversation, draft } = this.current();
    if (!conversation) return "Open an existing conversation to compact its context.";
    const compacts = allowsAction(conversation.header.switching, "compact");
    if (compacts === false) return actionUnavailable;
    if (
      compacts === undefined &&
      !supportsFeature(host?.antigravity, conversation.header.provider, "compaction")
    )
      return `Compaction isn't available in ${providerNames[conversation.header.provider]} chats.`;
    if (conversation.status !== "ready") return "Wait for the conversation to finish loading.";
    if (compactionBlocksSending(this.compactions.get(addressKey(conversation.address))))
      return "Wait for compaction to finish or refresh its status.";
    if (draft.attachments.length || draft.pastes?.length) return "Remove attachments before compacting.";
    if (conversation.activeTurnId !== null || conversation.submitting)
      return "Compaction is available when this conversation is confirmed idle.";
    return undefined;
  }
  private async compact(command: SlashCommandInput) {
    const error = slashCommandError(command);
    if (error) throw new Error(error);
    const reason = this.compactionUnavailableReason();
    if (reason) throw new Error(reason);
    const { host, conversation, draft, draftKey } = this.current();
    if (!host || !conversation) throw new Error("Open an existing conversation to compact its context.");
    const key = addressKey(conversation.address);
    const session = this.sessions.get(conversation.address);
    if (!session) throw new Error("The conversation owner is unavailable");
    await this.validateExecution(host);
    await this.verifyDispatchAllowed(host, conversation.address);
    if (conversation.activeTurnId !== null)
      throw new Error("Compaction is available when this conversation is confirmed idle.");
    const requestId = this.compactions.begin(key);
    if (!requestId) throw new Error("Wait for compaction to finish or refresh its status.");
    this.publish();
    let prepared = false;
    try {
      if (conversation.resumeRequired) {
        await host.rpc.call(
          "thread/resume",
          { threadId: conversation.address.threadId, excludeTurns: true },
          { timeout: 150000 },
        );
        session.markResumed();
      }
      prepared = true;
      await host.rpc.call(
        "thread/compact/start",
        { threadId: conversation.address.threadId },
        { timeout: 150000 },
      );
      if (this.drafts.snapshot.get(draftKey)?.revision === draft.revision) {
        this.drafts.update({ text: "" }, draftKey);
        this.drafts.persist();
      }
    } catch (error) {
      const kind =
        error instanceof RpcError && typeof error.data === "object" && error.data !== null
          ? (error.data as Record<string, unknown>).kind
          : undefined;
      const uncertain = prepared && (kind === "compactionDeliveryUncertain" || !(error instanceof RpcError));
      this.compactions.requestFailed(key, requestId, failure(error), uncertain);
      throw error;
    } finally {
      this.publish();
    }
  }
  async refreshCompactionStatus() {
    const { host, conversation } = this.current();
    if (!host || !conversation) return;
    const key = addressKey(conversation.address);
    const current = this.compactions.get(key);
    if (!current?.requestId || !compactionBlocksSending(current)) return;
    const session = this.sessions.get(conversation.address);
    if (!session || !(await session.load())) return;
    const activity = await this.readActivity(host);
    const latest = this.sessions.get(conversation.address)?.snapshot;
    if (
      this.compactions.get(key)?.requestId !== current.requestId ||
      latest?.activeTurnId !== null ||
      dispatchBlock(activity, conversation.address.threadId, false, conversation.header.switching)
    )
      return;
    this.compactions.idleConfirmed(key, current.requestId);
    this.publish();
  }
  private async readActivity(host: HostState) {
    const read = this.hosts.beginActivityRead(host);
    const activity = await host.rpc.call("daemon/activeTurns", {});
    if (host.activityRead === read) this.sessions.applyActivity(host, activity);
    return activity;
  }
  private async verifyDispatchAllowed(host: HostState, address: Address) {
    const activity = await this.readActivity(host);
    const snapshot = this.sessions.get(address)?.snapshot;
    const managed = typeof snapshot?.activeTurnId === "string";
    const block = dispatchBlock(activity, address.threadId, managed, snapshot?.header.switching);
    if (block) throw new Error(dispatchBlockMessage[block]);
  }
  takeOverState(address: Address | undefined) {
    return address ? this.takeOvers.get(addressKey(address)) : undefined;
  }
  dismissTakeOverFailure(address: Address) {
    const key = addressKey(address);
    if (this.takeOvers.get(key)?.failure) this.takeOvers.delete(key);
    this.publish();
  }
  async takeOver() {
    const { host, conversation } = this.current();
    if (!host || !conversation) throw new Error("Open the conversation before taking it over");
    const key = addressKey(conversation.address);
    if (this.takeOvers.get(key)?.pending) return;
    const attempt = { pending: true } as { pending: boolean; failure?: string };
    this.takeOvers.set(key, attempt);
    this.publish();
    try {
      await host.rpc.call(
        "conversation/takeOver",
        { threadId: conversation.address.threadId },
        { timeout: 150000 },
      );
      await this.readActivity(host);
      if (this.takeOvers.get(key) === attempt) this.takeOvers.delete(key);
    } catch (error) {
      if (this.takeOvers.get(key) === attempt)
        this.takeOvers.set(key, { pending: false, failure: failure(error) });
    } finally {
      this.publish();
    }
  }
  async startQueued(queuedSubmissionId: string) {
    const { host, conversation } = this.current();
    if (!host || !conversation) throw new Error("Open the conversation before starting a queued message");
    if (conversation.activeTurnId !== null)
      throw new Error(
        "Wait for the running turn to finish, or refresh its status, before starting a queued message.",
      );
    const key = addressKey(conversation.address);
    const session = this.sessions.get(conversation.address);
    if (!session) throw new Error("The conversation owner is unavailable");
    if (this.admissions.has(key) || conversation.submitting)
      throw new Error("A submission is still waiting for acknowledgment");
    this.admissions.add(key);
    session.setSubmitting(true);
    this.publish();
    try {
      await this.validateExecution(host);
      await this.verifyDispatchAllowed(host, conversation.address);
      if (conversation.resumeRequired) {
        await host.rpc.call(
          "thread/resume",
          { threadId: conversation.address.threadId, excludeTurns: true },
          { timeout: 150000 },
        );
        session.markResumed();
      }
      const result = object(
        await host.rpc.call("thread/queue/start", {
          threadId: conversation.address.threadId,
          queuedSubmissionId,
        }),
      );
      session.admitTurn(identifier(object(result.turn).id));
    } finally {
      session.setSubmitting(false);
      this.admissions.delete(key);
      this.publish();
      await session.refreshQueue();
    }
  }
  async editQueued(entry: QueuedSubmission) {
    const conversation = this.current().conversation;
    if (!conversation) throw new Error("Open the conversation before editing a queued message");
    const restored = restorableSubmission(entry.input, conversation.address.hostId);
    if (!restored) throw new Error("This queued message has attachments the composer cannot keep");
    const key = addressKey(conversation.address);
    const session = this.sessions.get(conversation.address);
    if (!session) throw new Error("The conversation owner is unavailable");
    const draft = this.drafts.snapshot.get(key) ?? blank(this.current().host?.host);
    if (draft.uncertain || this.admissions.has(key) || conversation.submitting)
      throw new Error("Resolve the current submission before editing a queued message");
    const content = appendSubmission({ ...draft, pastes: draft.pastes ?? [] }, restored.runs, restored.clips);
    if (content.text.length > maximumDraftTextLength)
      throw new Error("Editing this queued message would exceed the draft text capacity");
    const visualPins = restored.visualPins.reduce<VisualPin[]>(pinnedVisual, draft.visualPins ?? []);
    const attachments = restoreQueuedAttachments(draft.attachments, restored.paths);
    const previous = this.drafts.get(key);
    this.admissions.add(key);
    try {
      const staged = this.drafts.update(
        { ...content, visualPins, attachments, uncertain: entry.clientUserMessageId },
        key,
        { start: draft.text.length, end: draft.text.length },
      );
      const restoreUnedited = () => {
        if (this.drafts.get(key) !== staged) return false;
        this.drafts.restoreDraft(key, previous);
        return true;
      };
      try {
        this.drafts.flushRequired();
      } catch (error) {
        restoreUnedited();
        throw error;
      }
      let deleted: boolean;
      try {
        deleted = await session.deleteQueued(entry.id);
      } catch (error) {
        if (uncertainQueueChange(error)) {
          const queue = await session.refreshQueue();
          const stillQueued = queue?.entries.some(
            (candidate) =>
              candidate.id === entry.id && candidate.clientUserMessageId === entry.clientUserMessageId,
          );
          if (stillQueued && restoreUnedited()) this.drafts.flushRequired();
        } else {
          if (restoreUnedited()) this.drafts.flushRequired();
          await session.refreshQueue();
        }
        throw error;
      }
      if (!deleted) restoreUnedited();
      else if (this.drafts.get(key)?.uncertain === entry.clientUserMessageId)
        this.drafts.update({ uncertain: undefined }, key);
      this.drafts.flushRequired();
    } finally {
      this.admissions.delete(key);
      this.publish();
    }
  }
  stopState(conversation: Conversation): StopState {
    return this.stops.state(conversation.address, conversation.activeTurnId);
  }
  stopFailure(address: Address | undefined) {
    return this.stops.failureFor(address);
  }
  dismissStopFailure() {
    this.stops.dismissFailure();
    this.publish();
  }
  async interrupt() {
    const conversation = this.current().conversation;
    const turnId = conversation?.activeTurnId;
    if (!conversation || !turnId)
      throw new Error("The running turn identity is unavailable. Refresh its status before stopping.");
    const address = conversation.address;
    const host = this.hosts.get(address);
    if (!this.stops.begin(address, turnId, (key) => this.sessions.snapshot.get(key)?.activeTurnId)) return;
    const key = addressKey(address);
    if (this.stopped.get(key)?.continuing) return;
    const stopped = { turnId, acknowledged: false, continuing: false };
    this.stopped.set(key, stopped);
    this.publish();
    try {
      await host.rpc.call("turn/interrupt", { threadId: address.threadId, turnId });
      this.stops.acknowledge(address, turnId);
      stopped.acknowledged = true;
    } catch (error) {
      if (this.stopped.get(key) === stopped) this.stopped.delete(key);
      this.stops.release(address, turnId);
      if (!stopTurnNotRunning(error)) {
        this.stops.fail(address, error);
        this.publish();
        return;
      }
    }
    this.publish();
    const requestedAt = this.stops.now;
    const read = this.hosts.beginActivityRead(host);
    const activity = await host.rpc.call("daemon/activeTurns", {});
    if (host.activityRead !== read) return;
    this.sessions.applyActivity(host, activity);
    this.stops.reopen(
      address,
      turnId,
      requestedAt,
      this.sessions.get(address)?.snapshot.activeTurnId === turnId,
    );
    this.publish();
  }
  activityChanged() {
    for (const [key, stopped] of this.stopped) {
      if (!stopped.acknowledged || stopped.continuing) continue;
      const activeTurnId = this.sessions.snapshot.get(key)?.activeTurnId;
      if (activeTurnId === undefined || activeTurnId === stopped.turnId) continue;
      if (activeTurnId !== null) {
        this.stopped.delete(key);
        continue;
      }
      stopped.continuing = true;
      void this.continueAfterStop(key, stopped.turnId)
        .catch((error) => this.report(error))
        .finally(() => {
          if (this.stopped.get(key) === stopped) this.stopped.delete(key);
        });
    }
  }
  private async continueAfterStop(key: string, turnId: string) {
    const selected = this.current().conversation;
    if (!selected || addressKey(selected.address) !== key) return;
    const session = this.sessions.get(selected.address);
    if (!session) return;
    if (!(await session.load())) return;
    const conversation = this.current().conversation;
    if (!conversation || addressKey(conversation.address) !== key || conversation.activeTurnId !== null)
      return;
    const discarded = conversation.rows.flatMap((row) => {
      const id = row.entry.item.type === "userMessage" ? row.entry.item.clientId : undefined;
      const receipt = id ? this.receipts.get(id) : undefined;
      return id &&
        row.steer &&
        row.entry.turnId === turnId &&
        (row.delivery === "admitted" || row.delivery === "uncertain") &&
        receipt?.steer?.acknowledged &&
        addressKey(receipt.address) === key
        ? [{ id, row, input: receipt.steer.input }]
        : [];
    });
    if (discarded.length) {
      if (this.admissions.has(key)) return;
      const content = discarded.reduce(
        (merged, steer) =>
          appendSubmission(
            merged,
            draftRuns(steer.input.text, steer.input.pastes ?? []),
            steer.input.dictationClips ?? [],
          ),
        { text: "", pastes: [], dictationClips: [] } as ReturnType<typeof appendSubmission>,
      );
      const visualPins = discarded
        .flatMap((steer) => steer.input.visualPins ?? [])
        .reduce<VisualPin[]>(pinnedVisual, []);
      const draft = this.current().draft;
      const override = {
        ...draft,
        ...content,
        uncertain: undefined,
        attachments: discarded.flatMap((steer) => steer.input.attachments),
        visualPins,
      };
      this.admissions.add(key);
      this.publish();
      try {
        await this.dispatchSend("send", override);
      } finally {
        this.admissions.delete(key);
        this.publish();
      }
      if (visualPins.length) this.actions.sentVisualPins(visualPins);
      for (const steer of discarded) {
        this.receipts.delete(steer.id);
        session.removeSubmission(steer.row.entry.item.id);
        const draft = this.drafts.snapshot.get(key);
        if (draft?.uncertain === steer.id) this.drafts.update({ uncertain: undefined }, key);
      }
      this.persistReceipts();
      this.drafts.persist();
      this.publish();
      return;
    }
    if (!supportsFeature(this.current().host?.antigravity, conversation.header.provider, "queue")) return;
    if (conversation.header.provider === "claude" && !this.actions.claudeQueue(conversation.address.hostId))
      return;
    await session.refreshQueue();
    const latest = this.current().conversation;
    if (latest?.queue.status !== "ready" || addressKey(latest.address) !== key) return;
    const first = latest.queue.value.entries[0];
    if (first) await this.startQueued(first.id);
  }
  reconcileReceipts(conversation: Conversation) {
    const key = addressKey(conversation.address);
    const confirmed = new Set(
      conversation.rows.flatMap((row) =>
        !row.delivery && row.entry.item.type === "userMessage" && row.entry.item.clientId
          ? [row.entry.item.clientId]
          : [],
      ),
    );
    if (conversation.queue.status === "ready")
      for (const queued of conversation.queue.value.entries) {
        const receipt = this.receipts.get(queued.clientUserMessageId);
        if (receipt?.queued) confirmed.add(queued.clientUserMessageId);
      }
    let changed = false;
    for (const id of confirmed) {
      const receipt = this.receipts.get(id);
      if (!receipt || addressKey(receipt.address) !== key) continue;
      this.receipts.delete(id);
      changed = true;
      if (receipt.override) continue;
      for (const draftKey of new Set([receipt.draftKey, key])) {
        const draft = this.drafts.snapshot.get(draftKey);
        if (draft?.uncertain === id)
          this.drafts.update(
            {
              uncertain: undefined,
              ...(draft.revision ===
              (draftKey === receipt.draftKey ? receipt.revision : receipt.destinationRevision)
                ? { text: "", attachments: [], pastes: [], visualPins: undefined }
                : {}),
            },
            draftKey,
          );
      }
    }
    if (changed) {
      this.drafts.persist();
      this.persistReceipts();
    }
  }
  restoreSteer(address: Address, clientId: string): void {
    const key = addressKey(address);
    const conversation = this.sessions.get(address)?.snapshot;
    const row = conversation?.rows.find(
      (row) => row.entry.item.type === "userMessage" && row.entry.item.clientId === clientId,
    );
    const receipt = this.receipts.get(clientId);
    if (
      this.actions.isRetired() ||
      !conversation ||
      !sameBinding(conversation.address, address) ||
      !row?.steer ||
      (row.delivery !== "uncertain" && row.delivery !== "failed") ||
      !receipt?.steer ||
      addressKey(receipt.address) !== key
    )
      throw new Error("This steer is no longer available to restore.");
    const input = receipt.steer.input;
    const draft = this.drafts.snapshot.get(key) ?? blank(this.hosts.get(address).host);
    const rejected = row.delivery === "failed";
    const original = { text: input.text, pastes: input.pastes ?? [], dictationClips: input.dictationClips };
    const current = { text: draft.text, pastes: draft.pastes ?? [], dictationClips: draft.dictationClips };
    const alreadyInDraft = rejected
      ? current.text.startsWith(original.text) &&
        original.pastes.every((paste) =>
          current.pastes.some((existing) => existing.id === paste.id && existing.text === paste.text),
        )
      : draft.uncertain === clientId && draft.revision === receipt.destinationRevision;
    const attachments = new Map(
      (rejected ? input.attachments : draft.attachments).map((attachment) => [attachment.id, attachment]),
    );
    for (const attachment of rejected ? draft.attachments : input.attachments)
      if (rejected || !attachments.has(attachment.id)) attachments.set(attachment.id, attachment);
    const [first, second] = rejected ? [original, current] : [current, original];
    const { text, pastes, dictationClips } = alreadyInDraft
      ? current
      : appendSubmission(first, draftRuns(second.text, second.pastes), second.dictationClips ?? []);
    const visualPins = [...(input.visualPins ?? []), ...(draft.visualPins ?? [])].reduce<VisualPin[]>(
      pinnedVisual,
      [],
    );
    if (text.length > maximumDraftTextLength)
      throw new Error("Restoring this steer would exceed the saved draft text capacity");
    const previousDrafts = this.drafts.snapshot;
    this.drafts.update(
      {
        text,
        pastes,
        dictationClips,
        attachments: [...attachments.values()],
        ...(visualPins.length ? { visualPins } : {}),
        ...(draft.uncertain === clientId ? { uncertain: undefined } : {}),
      },
      key,
    );
    try {
      if (JSON.stringify([...this.drafts.snapshot]).length > maximumDraftDocumentLength)
        throw new Error("Restoring this steer would exceed the saved draft capacity");
      this.drafts.persist(true);
      this.receipts.delete(clientId);
      this.persistReceipts();
    } catch (error) {
      this.receipts.set(clientId, receipt);
      this.drafts.restoreSnapshot(previousDrafts);
      this.drafts.persist();
      this.publish();
      throw error;
    }
    this.sessions.get(address)?.removeSubmission(row.entry.item.id);
    this.publish();
  }
  private persistReceipts() {
    const saved = JSON.stringify([...this.receipts]);
    if (saved.length > 1024 * 1024) throw new Error("Saved submission receipts exceed capacity");
    this.storage?.setItem("remotecoder.web.submissions.v1", saved);
  }
}
