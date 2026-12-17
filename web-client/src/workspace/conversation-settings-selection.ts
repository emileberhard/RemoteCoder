import { type ExecutionTarget, persistentTargetKey, sameBinding, targetKey } from "../execution-context";
import { RpcError } from "../gateway";
import { canonicalModelID, clampedEffort, reasoningEffort, reasoningLevels } from "../preferences";
import { antigravityModelPrefix } from "../protocol/agent-provider";
import { type Address, addressKey, object, type Provider } from "../protocol/boundary";
import {
  allowsSwitching,
  type SwitchHeader,
  type SwitchSelection,
  switchHeader,
} from "../protocol/conversation-switching";
import nativeModelDefaults from "../protocol/native-model-defaults.json";
import {
  blank,
  type ComposerDraftStore,
  type ConversationSpeed,
  type Draft,
  fastServiceTier,
  reportedServiceTier,
  supportedServiceTier,
} from "./composer-draft-store";
import { threadModelRoute } from "./conversation-header";
import { ConversationMetadata, rememberedSpeed } from "./conversation-metadata";
import type { Conversation } from "./conversation-session";
import type { HostServices, HostState, ModelChoice } from "./host-services";
import { failure } from "./load-state";
import {
  agentProviders,
  providerSwitchNotice,
  providerWarning,
  runsOnNotice,
  workingProviders,
} from "./provider-health";
import type { SyncedPreferenceExchange } from "./synced-preference-exchange";

type PickerSettings = Pick<Draft, "model" | "provider" | "effort" | "fast" | "serviceTier">;
type PickerUpdate = {
  requestId: string;
  choice: ModelChoice;
  requestedTier: string | null | undefined;
  settings: PickerSettings;
  serviceTier: string | null | undefined;
  resolve: () => void;
  reject: (error: unknown) => void;
};
type PickerSync = { confirmed: PickerSettings; running: boolean; pending?: PickerUpdate };
const saveAttempts = 5;
export type SettingsFeedback =
  | {
      kind: "failure";
      message: string;
      retry: { choice: ModelChoice; effort: string; serviceTier: string | null | undefined };
    }
  | { kind: "deferred"; message: string }
  | { kind: "nextTurn"; message: string; turnId: string };

export class ConversationSettingsSelection {
  private readonly pickerSyncs = new WeakMap<Conversation, PickerSync>();
  private readonly reasoningByModel = new Map<string, string>();
  constructor(
    private readonly hosts: HostServices,
    private readonly drafts: ComposerDraftStore,
    private readonly preferences: SyncedPreferenceExchange,
    private readonly current: () => {
      host: HostState | undefined;
      conversation: Conversation | undefined;
      draft: Draft;
      draftKey: string;
      selected: Address | undefined;
    },
    private readonly selectTarget: (target: ExecutionTarget) => Promise<void>,
    private readonly isRetired: () => boolean,
    private readonly claudeFamilies: () => readonly string[] | undefined,
    private readonly storage: Storage | undefined,
    private readonly publish: () => void,
    private readonly acceptSwitchHeader: (address: Address, header: SwitchHeader) => void,
  ) {}
  private readonly metadataOwners = new Map<string, ConversationMetadata>();
  private readonly feedback = new Map<string, SettingsFeedback>();
  settingsFeedback(conversation: Conversation | undefined) {
    if (!conversation) return undefined;
    const feedback = this.feedback.get(addressKey(conversation.address));
    if (feedback?.kind === "nextTurn" && conversation.activeTurnId !== feedback.turnId) return undefined;
    return feedback;
  }
  dismissSettingsFeedback(conversation: Conversation) {
    if (this.feedback.delete(addressKey(conversation.address))) this.publish();
  }
  async retrySettings(conversation: Conversation) {
    const feedback = this.feedback.get(addressKey(conversation.address));
    if (feedback?.kind !== "failure" || this.current().conversation !== conversation) return;
    const { choice, effort, serviceTier } = feedback.retry;
    await this.applyPickerSettings(choice, effort, serviceTier, () => undefined);
  }
  private recordFeedback(conversation: Conversation, feedback: SettingsFeedback | undefined) {
    const key = addressKey(conversation.address);
    if (feedback) {
      this.feedback.delete(key);
      this.feedback.set(key, feedback);
      for (const oldest of this.feedback.keys()) {
        if (this.feedback.size <= 64) break;
        this.feedback.delete(oldest);
      }
    } else this.feedback.delete(key);
    this.publish();
  }
  private metadataFor(target: ExecutionTarget) {
    const exact: ExecutionTarget = {
      hostId: target.hostId,
      ...(target.enrollment ? { enrollment: target.enrollment } : {}),
    };
    const key = targetKey(exact);
    let owner = this.metadataOwners.get(key);
    if (owner) {
      this.metadataOwners.delete(key);
      this.metadataOwners.set(key, owner);
      return owner;
    }
    owner = new ConversationMetadata(
      persistentTargetKey(exact),
      () => this.hosts.get(exact).rpc,
      this.storage,
      this.publish,
    );
    this.metadataOwners.set(key, owner);
    for (const oldest of this.metadataOwners.keys()) {
      if (this.metadataOwners.size <= 24) break;
      this.metadataOwners.delete(oldest);
    }
    return owner;
  }
  metadataStatus(address: Address | undefined) {
    if (!address) return undefined;
    const status = this.metadataOwners.get(targetKey(address))?.status;
    if (!status) return undefined;
    return { conflict: status.conflicts.has(address.threadId), error: status.error };
  }
  async retryMetadataSync(address: Address) {
    await this.metadataFor(address).sync(true);
  }
  async resolveMetadataConflict(address: Address, keepLocal: boolean) {
    await this.metadataFor(address).resolveConflict(address.threadId, keepLocal);
    if (!keepLocal) this.applySaved(address);
  }
  async restoreSavedSettings(address: Address) {
    const owner = this.metadataFor(address);
    await owner.sync(true);
    this.applySaved(address);
  }
  modelUnavailable(
    choice: ModelChoice | undefined,
  ): { reason: string; retry?: "catalog" | "conversation" } | undefined {
    const current = this.current();
    const host = current.host;
    if (choice || !host) return undefined;
    const draft = this.drafts.get(current.draftKey) ?? current.draft;
    if (current.selected) {
      const retired = this.missingClaudeGemini(undefined);
      if (retired) return retired;
      return draft.model
        ? { reason: `This host doesn't offer ${draft.model}. Choose another model.` }
        : { reason: "Could not load this conversation’s model settings.", retry: "conversation" };
    }
    if (host.choices.status === "loading") return { reason: "Loading Codex models…" };
    if (host.choices.status === "failed")
      return {
        reason: `Codex models couldn't load: ${host.choices.error ?? "Unknown error"}`,
        retry: "catalog",
      };
    if (host.choices.status === "unread")
      return { reason: "Codex models haven't loaded yet.", retry: "catalog" };
    if (draft.model) return { reason: `This host doesn't offer ${draft.model}. Choose another model.` };
    const preferred = this.newChatDefaults.model ? canonicalModelID(this.newChatDefaults.model) : undefined;
    const provider =
      draft.provider ??
      this.modelVisibilityChoices().find((entry) => entry.id === preferred)?.provider ??
      "codex";
    if (provider === "claude")
      return { reason: "No Claude Code models are shown. Choose models in Settings." };
    if (provider === "antigravity")
      return {
        reason: this.modelVisibilityChoices().some((choice) => choice.provider === "antigravity")
          ? "No Gemini models are shown. Choose models in Settings."
          : "This host doesn't offer a Gemini model right now.",
      };
    return { reason: "No Codex models are shown. Choose models in Settings." };
  }
  missingClaudeGemini(choice: ModelChoice | undefined): { reason: string; retry?: "catalog" } | undefined {
    const { selected, host, draft, draftKey } = this.current();
    const currentDraft = this.drafts.get(draftKey) ?? draft;
    if (choice || !host || !selected || !isClaudeGemini(currentDraft.provider, currentDraft.model))
      return undefined;
    return host.choices.status === "ready"
      ? { reason: "This host no longer offers this Gemini model in Claude Code." }
      : { reason: "Load this host’s models before sending.", retry: "catalog" };
  }
  async retryModelSettings() {
    const current = this.current();
    const host = current.host;
    if (!host) return;
    const address = current.selected;
    if (!address || isClaudeGemini(current.draft.provider, current.draft.model)) {
      await this.hosts.refreshCatalog(host);
      return;
    }
    const header = await this.hosts.readHeader(host, address.threadId, (header) =>
      this.hosts.recordThread(host, header),
    );
    if (!header.model) throw new Error("This conversation hasn't reported a model yet.");
    await this.metadataFor(address).sync(true);
    this.applySaved(address, header);
  }
  private applySaved(address: Address, read?: Conversation["header"]) {
    const current = this.current();
    const conversation = current.conversation;
    const owner = this.metadataOwners.get(targetKey(address));
    if (
      !owner?.read ||
      !conversation ||
      !current.selected ||
      addressKey(current.selected) !== addressKey(address) ||
      addressKey(conversation.address) !== addressKey(address) ||
      this.pickerSyncs.get(conversation)?.running
    )
      return;
    const header = read ?? conversation.header;
    const saved = owner.saved(address.threadId);
    const useSaved =
      !header.model ||
      (!header.switching &&
        header.provider === "claude" &&
        header.status?.type === "notLoaded" &&
        saved !== undefined &&
        saved.updatedAt > (header.updatedAt ?? 0));
    const modelID = useSaved ? saved?.modelID : header.model;
    if (!modelID) return;
    const sameModel = saved !== undefined && canonicalModelID(saved.modelID) === canonicalModelID(modelID);
    const savedEffort = saved && reasoningEffort(saved.reasoningSelectionID);
    const effort = useSaved
      ? (savedEffort ?? "")
      : sameModel && savedEffort !== undefined && (savedEffort === "" || header.reasoningEffort == null)
        ? savedEffort
        : (header.reasoningEffort ?? "");
    const speed = header.provider === "codex" ? undefined : rememberedSpeed(saved);
    const choice = this.modelVisibilityChoices().find(
      (entry) => entry.provider === header.provider && entry.id === modelID,
    );
    const tier =
      speed === undefined
        ? undefined
        : speed === "fast" && choice?.fast
          ? "fast"
          : speed === "ultrafast" && choice?.ultrafast
            ? "ultrafast"
            : null;
    const change: Partial<Draft> = {
      model: modelID,
      provider: header.provider,
      effort,
      ...(tier !== undefined ? { serviceTier: tier, fast: fastServiceTier(tier) } : {}),
    };
    const draft = this.drafts.get(addressKey(address));
    if (draft && Object.entries(change).every(([field, value]) => draft[field as keyof Draft] === value))
      return;
    this.drafts.update(change, addressKey(address));
  }
  private get newChatDefaults() {
    const model = this.preferences.get("codex.newChatModel");
    const reasoning = this.preferences.get("codex.newChatReasoning");
    return {
      model:
        model !== null && model !== "last-selected" ? model : this.preferences.get("codex.defaultModelID"),
      reasoning:
        reasoning && reasoning !== "last-selected"
          ? reasoning
          : (this.preferences.get("codex.defaultReasoningSelection") ?? "effort-high"),
      speed: this.preferredSpeed(),
    };
  }
  private preferredSpeed() {
    const choice = this.preferences.get("codex.fastModeEnabled");
    return choice === "ultrafast" ? choice : choice ? "fast" : "standard";
  }
  seedNewDraft() {
    const current = this.current();
    if (current.selected || this.drafts.get(current.draftKey)?.model || !this.canSeed(current.host)) return;
    this.applyNewChatDefault(current.draftKey);
  }
  providerHealthChanged() {
    const current = this.current();
    const draft = this.drafts.get(current.draftKey);
    if (
      current.selected ||
      !draft ||
      !this.canSeed(current.host) ||
      !this.resolvedDefaultDraft(current.draftKey)
    )
      return;
    const next = this.newChatDefault();
    if (next.provider !== draft.provider || (next.choice?.id ?? "") !== draft.model)
      this.applyNewChatDefault(current.draftKey);
  }
  providerNotice(choice: ModelChoice | undefined) {
    const current = this.current();
    const route = current.selected ? this.conversationRoute() : undefined;
    if (current.selected && route) return runsOnNotice(route);
    if (current.selected && route === undefined && choice?.modelProvider)
      return runsOnNotice(choice.modelProvider);
    const health = current.host?.providerHealth;
    if (!health || !choice) return undefined;
    if (current.selected) return providerWarning(health, choice, false);
    if (this.resolvedDefaultDraft(current.draftKey)) {
      const preferred = this.newChatDefaults.model ? canonicalModelID(this.newChatDefaults.model) : undefined;
      const preferredProvider =
        this.modelVisibilityChoices().find((entry) => entry.id === preferred)?.provider ?? "codex";
      const notice = providerSwitchNotice(health, preferredProvider, choice.provider);
      if (notice) return notice;
    }
    return providerWarning(health, choice, true);
  }
  private resolvedDefaultDraft(draftKey: string) {
    const draft = this.drafts.get(draftKey);
    return (
      draft !== undefined &&
      this.seeded?.draftKey === draftKey &&
      this.seeded.provider === draft.provider &&
      this.seeded.model === draft.model
    );
  }
  private seeded?: { draftKey: string; provider: Provider; model: string };
  private canSeed(host: HostState | undefined) {
    return (
      host?.choices.status === "ready" && !this.preferences.waitingForInitial(this.hosts.get(host.host.id))
    );
  }
  private newChatDefault() {
    const preferred = this.newChatDefaults.model ? canonicalModelID(this.newChatDefaults.model) : undefined;
    const catalog = this.modelVisibilityChoices();
    const preferredChoice = catalog.find((choice) => choice.id === preferred);
    const working = workingProviders(this.current().host?.providerHealth);
    if (!preferredChoice?.modelProvider && working.length < agentProviders.length) {
      const fallback = this.newChatDefaultAmong(catalog, preferred, preferredChoice?.provider, working);
      if (fallback.choice) return fallback;
    }
    return this.newChatDefaultAmong(catalog, preferred, preferredChoice?.provider, agentProviders);
  }
  private newChatDefaultAmong(
    catalog: ReturnType<ConversationSettingsSelection["modelVisibilityChoices"]>,
    preferred: string | undefined,
    preferredProvider: Provider | undefined,
    providers: readonly Provider[],
  ) {
    const wanted =
      preferredProvider ?? (preferred?.startsWith(antigravityModelPrefix) ? "antigravity" : "codex");
    const provider = providers.includes(wanted) ? wanted : (providers[0] ?? wanted);
    const visible = catalog.filter((choice) => choice.visible && choice.provider === provider);
    const choice =
      visible.find((choice) => choice.id === preferred) ??
      (provider === "codex"
        ? (visible.find((choice) => choice.id === nativeModelDefaults.initialCodexModelID) ??
          visible.find((choice) => choice.upstreamDefault))
        : provider === "antigravity"
          ? visible.find((choice) => choice.upstreamDefault)
          : undefined) ??
      visible[0];
    return { provider, choice };
  }
  private applyNewChatDefault(draftKey: string) {
    const defaults = this.newChatDefaults;
    const { provider, choice } = this.newChatDefault();
    const availableEfforts =
      choice?.efforts.filter((effort) => this.preferences.visibleEfforts(provider).has(effort)) ?? [];
    const speed = defaults.speed;
    const model = choice?.id ?? "";
    this.drafts.update(
      {
        provider,
        model,
        effort: clampedEffort(reasoningEffort(defaults.reasoning) ?? "high", availableEfforts),
        fast: speed === "ultrafast" ? choice?.ultrafast === true : choice?.fast === true && speed === "fast",
        serviceTier:
          speed === "ultrafast" && choice?.ultrafast
            ? "ultrafast"
            : speed === "fast" && choice?.fast
              ? "fast"
              : null,
      },
      draftKey,
    );
    this.seeded = { draftKey, provider, model };
  }
  newChatDefaultModel() {
    const preferred = this.newChatDefaults.model ? canonicalModelID(this.newChatDefaults.model) : undefined;
    const catalog = this.modelVisibilityChoices();
    const preferredProvider = catalog.find((choice) => choice.id === preferred)?.provider;
    const { provider, choice } = this.newChatDefaultAmong(
      catalog,
      preferred,
      preferredProvider,
      agentProviders,
    );
    const efforts =
      choice?.efforts.filter((effort) => this.preferences.visibleEfforts(provider).has(effort)) ?? [];
    return { provider, choice, efforts };
  }
  setReasoningVisible(provider: "codex" | "claude", effort: string, visible: boolean) {
    if (this.isRetired()) return;
    const levels = this.preferences.visibleEfforts(provider);
    if (visible) levels.add(effort);
    else levels.delete(effort);
    this.preferences.set(
      `reasoning.visibleLevels.${provider}`,
      reasoningLevels.filter((level) => levels.has(level)).join(","),
    );
    const catalog = this.modelVisibilityChoices();
    for (const [key, draft] of this.drafts.snapshot) {
      if (draft.provider !== provider || !draft.effort) continue;
      const model = provider === "claude" ? canonicalModelID(draft.model) : draft.model;
      const choice = catalog.find((entry) => entry.provider === provider && entry.id === model);
      if (!choice) continue;
      const available = choice.efforts.filter((level) => levels.has(level));
      if (!available.includes(draft.effort))
        this.drafts.update({ effort: clampedEffort(draft.effort, available) }, key);
    }
  }
  choices(): ModelChoice[] {
    const catalog = this.modelVisibilityChoices();
    const selected = this.drafts.snapshot.get(this.current().draftKey);
    const conversation = this.current().conversation;
    const provider = selected?.provider ?? conversation?.header.provider;
    const storedModel = selected?.model || conversation?.header.model;
    const model = provider === "claude" && storedModel ? canonicalModelID(storedModel) : storedModel;
    const threadRoute = conversation ? this.conversationRoute() : undefined;
    const listedRoute = conversation
      ? catalog.find((choice) => choice.provider === provider && choice.id === model)?.modelProvider
      : undefined;
    const route = threadRoute === undefined ? listedRoute : (threadRoute ?? undefined);
    const routed =
      conversation !== undefined && (threadRoute !== undefined || listedRoute !== undefined || !!model);
    const families = this.claudeFamilies();
    const result: ModelChoice[] = catalog
      .filter((choice) => choice.visible)
      .filter((choice) => !routed || choice.provider !== provider || choice.modelProvider === route)
      .filter(
        (choice) =>
          !families || choice.provider !== "claude" || choice.modelProvider || families.includes(choice.id),
      )
      .map((choice) => ({
        ...choice,
        efforts: choice.efforts.filter((effort) =>
          this.preferences.visibleEfforts(choice.provider).has(effort),
        ),
      }));
    if (model && provider && !result.some((choice) => choice.id === model && choice.provider === provider)) {
      const listed = catalog.find(
        (choice) =>
          choice.id === model && (choice.provider === provider || (route && choice.modelProvider === route)),
      );
      if (listed && (!conversation || listed.modelProvider === route))
        result.push({
          ...listed,
          id: model,
          provider,
          efforts: listed.efforts.filter((effort) => this.preferences.visibleEfforts(provider).has(effort)),
        });
      else if (conversation && !isClaudeGemini(provider, model))
        result.push({
          id: model,
          name: model,
          provider,
          ...(route ? { modelProvider: route } : {}),
          efforts: selected?.effort ? [selected.effort] : [],
          defaultEffort: selected?.effort ?? "",
          fast: selected?.fast ?? false,
          images: true,
        });
    }
    return result;
  }
  private conversationRoute(): string | null | undefined {
    const header = this.current().conversation?.header;
    const route = header && threadModelRoute(header);
    return route === undefined ? undefined : route.kind === "external" ? route.id : null;
  }
  modelVisibilityChoices() {
    const host = this.current().host;
    const catalog = host?.choices.status === "ready" ? host.choices.value : [];
    return catalog.map((choice) => ({
      ...choice,
      visible: this.preferences.modelVisible(
        choice.modelProvider ? "codex" : choice.provider,
        choice.id,
        !choice.hiddenUpstream,
      ),
    }));
  }
  setModelVisible(provider: Provider, id: string, visible: boolean) {
    if (this.isRetired()) return;
    const canonical = provider === "claude" ? canonicalModelID(id) : id;
    const entry = this.modelVisibilityChoices().find(
      (choice) => choice.provider === provider && choice.id === canonical,
    );
    if (!entry) throw new Error("The model catalog has no matching visibility setting");
    this.preferences.setModelVisible(
      entry.modelProvider ? "codex" : provider,
      canonical,
      visible,
      !entry.hiddenUpstream,
    );
  }
  async chooseModel(choice: ModelChoice | undefined) {
    if (!choice || this.isRetired()) return;
    const current = this.current().draft;
    const currentChoice = this.choices().find(
      (value) => value.id === current.model && value.provider === current.provider,
    );
    const rememberedFast = this.preferredSpeed() === "fast";
    await this.applyPickerSettings(
      choice,
      clampedEffort(
        this.reasoningByModel.get(`${choice.provider}:${choice.id}`) ?? current.effort,
        choice.efforts,
      ),
      current.serviceTier === undefined && this.current().conversation
        ? undefined
        : current.serviceTier === "ultrafast" && current.provider === "codex" && choice.provider === "codex"
          ? current.serviceTier
          : choice.fast && (currentChoice?.fast ? current.fast : rememberedFast)
            ? current.serviceTier === "priority"
              ? "priority"
              : "fast"
            : null,
      () => this.preferences.set("codex.defaultModelID", choice.id),
    );
  }
  async chooseReasoning(effort: string) {
    if (this.isRetired()) return;
    const choice = this.currentModelChoice();
    const selected = effort === "" ? "" : reasoningEffort(effort);
    if (selected === undefined || (selected !== "" && !choice.efforts.includes(selected)))
      throw new Error("Choose an available reasoning effort");
    const key = `${choice.provider}:${choice.id}`;
    this.reasoningByModel.delete(key);
    this.reasoningByModel.set(key, selected);
    if (this.reasoningByModel.size > 200) {
      const oldest = this.reasoningByModel.keys().next().value;
      if (oldest !== undefined) this.reasoningByModel.delete(oldest);
    }
    await this.applyPickerSettings(choice, selected, this.current().draft.serviceTier, () =>
      this.preferences.set("codex.defaultReasoningSelection", selected ? `effort-${selected}` : "automatic"),
    );
  }
  async chooseSpeed(speed: ConversationSpeed) {
    if (this.isRetired()) return;
    const choice = this.currentModelChoice();
    if (speed === "fast" && !choice.fast) throw new Error("The selected model does not support Fast");
    if (speed === "ultrafast" && !choice.ultrafast)
      throw new Error("The selected model does not support Ultrafast");
    await this.applyPickerSettings(
      choice,
      this.current().draft.effort,
      speed === "standard" ? null : speed,
      () => this.preferences.set("codex.fastModeEnabled", speed === "ultrafast" ? speed : speed === "fast"),
    );
  }
  observe(conversation: Conversation, settings: Record<string, unknown>, initial = false) {
    if (this.pickerSyncs.get(conversation)?.running) return;
    const key = addressKey(conversation.address);
    const draft = this.drafts.get(key);
    if (!draft) return;
    const reportsTier = Object.hasOwn(settings, "serviceTier");
    const tier = reportsTier ? reportedServiceTier(settings.serviceTier) : undefined;
    this.drafts.update(
      {
        ...(typeof settings.model === "string" ? { model: settings.model } : {}),
        ...(typeof settings.effort === "string" || settings.effort === null
          ? { effort: settings.effort ?? "" }
          : {}),
        ...(tier !== undefined
          ? { serviceTier: tier, fast: fastServiceTier(tier) }
          : initial || reportsTier
            ? { serviceTier: undefined }
            : {}),
      },
      key,
    );
    this.pickerSyncs.delete(conversation);
  }
  private currentModelChoice() {
    const draft = this.current().draft;
    const choice = this.choices().find(
      (choice) => choice.id === draft.model && choice.provider === draft.provider,
    );
    if (!choice) throw new Error("Choose an available model first");
    return choice;
  }
  private async applyPickerSettings(
    choice: ModelChoice,
    effort: string,
    serviceTier: string | null | undefined,
    record: () => void,
  ) {
    const conversation = this.current().conversation;
    const switching = conversation?.header.switching;
    if (conversation && choice.provider !== conversation.header.provider && !allowsSwitching(switching))
      throw new Error(switching?.switchDisabledReason ?? "Start a new conversation to change agent provider");
    const next = {
      model: choice.id,
      provider: choice.provider,
      effort,
      serviceTier,
      fast: fastServiceTier(supportedServiceTier(serviceTier, choice)),
    };
    const key = this.current().draftKey;
    const current = this.current().draft;
    const previous: PickerSettings = {
      model: current.model,
      provider: current.provider,
      effort: current.effort,
      fast: current.fast,
      serviceTier: current.serviceTier,
    };
    record();
    this.drafts.update(next, key);
    const host = this.current().host;
    if (!conversation && choice.provider === "claude" && host?.target.enrollment) {
      const target = { hostId: host.host.id };
      await this.selectTarget(target);
      const selected = this.current();
      if (!selected.host || !sameBinding(selected.host.target, target) || selected.conversation) return;
      const original = this.drafts.get(key);
      this.drafts.update({ ...(original ?? blank(selected.host.host)), ...next });
      return;
    }
    if (!conversation) return;
    this.feedback.delete(addressKey(conversation.address));
    let sync = this.pickerSyncs.get(conversation);
    if (!sync) {
      sync = { confirmed: previous, running: false };
      this.pickerSyncs.set(conversation, sync);
    }
    const owner = sync;
    await new Promise<void>((resolve, reject) => {
      owner.pending?.resolve();
      owner.pending = {
        requestId: crypto.randomUUID(),
        choice,
        requestedTier: serviceTier,
        settings: next,
        serviceTier: supportedServiceTier(serviceTier, choice),
        resolve,
        reject,
      };
      if (!owner.running) void this.flushPickerSettings(conversation, owner);
    });
  }
  private async flushPickerSettings(conversation: Conversation, sync: PickerSync) {
    sync.running = true;
    let switching = conversation.header.switching;
    while (sync.pending) {
      const update = sync.pending;
      sync.pending = undefined;
      try {
        if (switching) {
          switching = await this.saveSelection(conversation, switching, update);
          sync.confirmed = selectionSettings(switching.selection);
          update.resolve();
          continue;
        }
        const result = object(
          await this.hosts.get(conversation.address).rpc.call(
            "conversation/settings/update",
            {
              threadId: conversation.address.threadId,
              model: update.settings.model,
              effort: update.settings.effort || null,
              serviceTier: update.serviceTier,
              summary: "detailed",
            },
            { timeout: 90000, signal: conversation.controller.signal },
          ),
        );
        if (result.status === "targetUnavailable")
          throw new Error("Conversation settings could not be applied");
        sync.confirmed = update.settings;
        const tier = update.serviceTier;
        this.metadataFor(conversation.address).upsert(
          conversation.address.threadId,
          update.settings.model,
          update.settings.effort ? `effort-${update.settings.effort}` : "automatic",
          tier === undefined
            ? undefined
            : tier === "ultrafast"
              ? "ultrafast"
              : tier === null
                ? "standard"
                : "fast",
        );
        if (!sync.pending) {
          const turnId = conversation.activeTurnId;
          this.recordFeedback(
            conversation,
            typeof result.warning === "string"
              ? { kind: "deferred", message: result.warning }
              : result.status === "nextTurn" && typeof turnId === "string"
                ? {
                    kind: "nextTurn",
                    turnId,
                    message:
                      conversation.header.provider === "claude"
                        ? "New settings will be used after the current Claude turn finishes."
                        : "New settings will be used after the current turn finishes.",
                  }
                : undefined,
          );
        }
        update.resolve();
      } catch (error) {
        if (sync.pending) update.resolve();
        else {
          if (!this.isRetired() && !conversation.controller.signal.aborted) {
            this.drafts.update(sync.confirmed, addressKey(conversation.address));
            this.recordFeedback(conversation, {
              kind: "failure",
              message: `Could not apply ${update.settings.model} settings: ${failure(error)}`,
              retry: {
                choice: update.choice,
                effort: update.settings.effort,
                serviceTier: update.requestedTier,
              },
            });
          }
          update.resolve();
        }
      }
    }
    sync.running = false;
  }
  private async saveSelection(conversation: Conversation, switching: SwitchHeader, update: PickerUpdate) {
    const current = switching.selection;
    const params = {
      threadId: conversation.address.threadId,
      requestId: update.requestId,
      expectedRevision: switching.revision,
      selection: {
        provider: update.choice.provider,
        model: update.settings.model,
        effort: update.settings.effort || null,
        route: update.choice.modelProvider ?? null,
        serviceTier: update.serviceTier === undefined ? current.serviceTier : update.serviceTier,
        summary: update.choice.provider === current.provider ? current.summary : null,
      },
    };
    let result: Record<string, unknown>;
    for (let attempt = 1; ; attempt++) {
      try {
        result = object(
          await this.hosts.get(conversation.address).rpc.call("conversation/settings/update", params, {
            timeout: 90000,
            signal: conversation.controller.signal,
          }),
        );
        break;
      } catch (error) {
        if (
          error instanceof RpcError ||
          (error instanceof DOMException && error.name === "AbortError") ||
          attempt >= saveAttempts ||
          this.isRetired()
        )
          throw error;
        await new Promise((resolve) => setTimeout(resolve, 1000 * 2 ** (attempt - 1)));
      }
    }
    const saved = switchHeader(result.conversation);
    if (saved.threadId !== conversation.address.threadId)
      throw new Error("The gateway saved a different conversation");
    this.acceptSwitchHeader(conversation.address, saved);
    if (result.status === "conflict") {
      this.drafts.update(selectionSettings(saved.selection), addressKey(conversation.address));
      this.recordFeedback(conversation, {
        kind: "deferred",
        message: "This chat’s model was changed elsewhere first.",
      });
    } else if (result.status !== "saved") throw new Error("Conversation settings could not be saved");
    else this.recordFeedback(conversation, undefined);
    return saved;
  }
}

function selectionSettings(selection: SwitchSelection): PickerSettings {
  return {
    model: selection.model,
    provider: selection.provider,
    effort: selection.effort ?? "",
    serviceTier: selection.serviceTier,
    fast: fastServiceTier(selection.serviceTier),
  };
}
function isClaudeGemini(provider: Provider, model: string) {
  return provider === "claude" && model.split("/").at(-1)?.startsWith("gemini-") === true;
}
