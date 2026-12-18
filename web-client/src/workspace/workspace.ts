import {
  conversationAddress,
  decodeTarget,
  type ExecutionTarget,
  sameBinding,
  targetKey,
} from "../execution-context";
import { api } from "../gateway";
import { HostFilePreviews } from "../platform/host-file-previews";
import {
  canonicalModelID,
  type PreferenceKey,
  type PreferenceValues,
  preferenceDocument,
} from "../preferences";
import { providerForThread, providerNames } from "../protocol/agent-provider";
import type { QueuedSubmission } from "../protocol/boundary";
import {
  type Address,
  addressKey,
  array,
  entry,
  type Frame,
  type Host,
  identifier,
  object,
  optionalString,
  type Provider,
  type QuestionRecord,
  questionEnvelope,
  string,
} from "../protocol/boundary";
import {
  actionUnavailable,
  allowsAction,
  allowsSwitching,
  type SwitchAction,
} from "../protocol/conversation-switching";
import type { MarkdownBlocks } from "../rendering";
import { type ResetOffer, type ResetRedemption, ResetRedemptions } from "./account-resets";
import {
  type AccountUsageSnapshot,
  type AccountUsageStore,
  namedAccountUsage,
  type ProviderUsage,
  type UsageAccount,
} from "./account-usage-store";
import { type AntigravityFeature, geminiUsage, supportsFeature } from "./antigravity-status";
import { AttachmentUploads, bridgeUploads, type UploadTransport } from "./attachment-uploads";
import { hostCoverage } from "./cluster-coverage";
import { type ClusterHost, ClusterModel, type ClusterSnapshot } from "./cluster-model";
import type { DraftRecording, TextEdit } from "./composer-draft-store";
import {
  blank,
  ComposerDraftStore,
  type ConversationSpeed,
  type Draft,
  maximumDraftCount,
} from "./composer-draft-store";
import { contextWindowUsage, TokenUsageRecords, threadTokenUsage } from "./context-window-usage";
import { dispatchBlock, externalActivityState } from "./conversation-activity";
import type { ReviewNote } from "./conversation-changes";
import {
  type ConversationDrawerMode,
  ConversationDrawerPreferences,
} from "./conversation-drawer-preferences";
import {
  acceptsDirectInput,
  agentParentThreadId,
  type ConversationHeader,
  conversationHeader,
  isDelegatedAgent,
} from "./conversation-header";
import { conversationLink } from "./conversation-link";
import type { ChangesView } from "./conversation-marks";
import { isPinned } from "./conversation-marks";
import {
  agentPrompt,
  ConversationSearch,
  type ConversationSearchRow,
  type ConversationSearchSnapshot,
  locateSearchItem,
  type SearchSectionKind,
} from "./conversation-search";
import type { Conversation, ConversationSession, Renderer, RequestCard } from "./conversation-session";
import { ConversationSessions } from "./conversation-sessions";
import { ConversationSettingsSelection } from "./conversation-settings-selection";
import { ConversationSidebarModel } from "./conversation-sidebar-model";
import { type ConversationSidebarSnapshot, conversationTitle } from "./conversation-sidebar-projection";
import { DirectoryPickerModel } from "./directory-picker-model";
import { drawerUndo } from "./drawer-undo";
import { type FavoriteFolder, favoriteFolders } from "./favorite-folder";
import { type ForegroundAlert, ForegroundAlerts } from "./foreground-alerts";
import { GatewayIdentities } from "./gateway-identity";
import { HostDirectories } from "./host-directories";
import {
  HostServices,
  type HostState,
  type ModelChoice,
  type RpcFactory,
  threadProvider,
} from "./host-services";
import { KeyboardShortcuts, type ShortcutOverrides, type StoredShortcut } from "./keyboard-shortcuts";
import { LinkedAutomationIndex, type LinkedAutomations, type LinkedRule } from "./linked-automations";
import { failure } from "./load-state";
import { modelImpaired } from "./provider-health";
import { editableRouteBudgets, type RouterSelection } from "./router-routes";
import { SyncedPreferenceExchange } from "./synced-preference-exchange";
import { TurnDispatcher } from "./turn-dispatcher";
import { type VisualIdentity, VisualPages } from "./visual-pages";

function itemForkSupported(
  forks: Readonly<{ codex: boolean; claude: boolean }> | undefined,
  provider: Provider,
) {
  return provider === "codex" || provider === "claude" ? forks?.[provider] === true : false;
}
const featureActions: Partial<Record<AntigravityFeature, SwitchAction>> = {
  fork: "fork",
  compaction: "compact",
  voice: "voice",
  changes: "changes",
  queue: "queue",
};
export type Snapshot = {
  hosts: HostState[];
  selectedHostId?: string;
  selectedTarget?: ExecutionTarget;
  contexts: ReadonlyMap<string, HostState>;
  selected?: Address;
  agentNavigation?: Readonly<{ parent: Address; child: Address }>;
  newDraftId: string;
  conversations: ReadonlyMap<string, Conversation>;
  drafts: ReadonlyMap<string, Draft>;
  error?: string;
  revision: number;
  sidebar: ConversationSidebarSnapshot;
  accountUsage: AccountUsageSnapshot;
  geminiUsage?: ProviderUsage;
  directoryPicker?: DirectoryPickerModel;
  favoriteFolders: readonly FavoriteFolder[];
  alert?: ForegroundAlert;
  search: ConversationSearchSnapshot;
  reveal?: TranscriptReveal;
  resetRedemptions: ReadonlyMap<string, ResetRedemption>;
  cluster: ClusterSnapshot;
  shortcutOverrides: ShortcutOverrides;
};
export type TranscriptReveal = Readonly<{ address: Address; rowId: string; id: number }>;
const searchRevealPageLimit = 20;
async function sendReset(hostId: string, path: string, body: unknown) {
  const response = await fetch(`/api/hosts/${encodeURIComponent(hostId)}/${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  return { status: response.status, body: await response.json().catch(() => undefined) };
}

export class Workspace {
  readonly filePreviews = new HostFilePreviews();
  private reviewNotes?: { key: string; notes: readonly ReviewNote[] };
  private state: Pick<
    Snapshot,
    | "selectedHostId"
    | "selectedTarget"
    | "selected"
    | "agentNavigation"
    | "newDraftId"
    | "error"
    | "revision"
    | "reveal"
  > = { newDraftId: crypto.randomUUID(), revision: 0 };
  private snapshot: Snapshot;
  private readonly listeners = new Set<() => void>();
  private timer?: ReturnType<typeof setTimeout>;
  private geminiResetTimer?: ReturnType<typeof setTimeout>;
  private selection = 0;
  private seenCompletion?: { key: string; completedAt: number };
  private disposed = false;
  private readonly hosts: HostServices;
  private readonly sessions: ConversationSessions;
  private readonly drafts: ComposerDraftStore;
  private readonly preferences: SyncedPreferenceExchange;
  private readonly settings: ConversationSettingsSelection;
  private readonly dispatcher: TurnDispatcher;
  private readonly sidebar: ConversationSidebarModel;
  private readonly alerts = new ForegroundAlerts(() => this.publish());
  private readonly gateways: GatewayIdentities;
  private readonly search: ConversationSearch;
  private readonly drawerPreferences: ConversationDrawerPreferences;
  private readonly accountUsageStore: AccountUsageStore;
  private namedUsage?: { usage: AccountUsageSnapshot; key: string; value: AccountUsageSnapshot };
  private readonly resets: ResetRedemptions;
  private readonly cluster: ClusterModel;
  private readonly shortcuts: KeyboardShortcuts;
  private readonly visualPages: VisualPages;
  private readonly lifecycle = new AbortController();
  private readonly directoryOwners = new Map<string, { host: HostState; directories: HostDirectories }>();
  private picker?: DirectoryPickerModel;
  private readonly storage: Storage | undefined;
  private readonly tokenUsage: TokenUsageRecords;
  private readonly gatewayWarnings = new Map<string, string>();
  private readonly automationLinks = new LinkedAutomationIndex();
  private readonly uploads: AttachmentUploads;
  constructor(
    rpcFactory?: RpcFactory,
    storage?: Storage,
    accountReader?: (hostId: string) => Promise<unknown>,
    uploadTransport: UploadTransport = bridgeUploads,
  ) {
    this.storage = storage;
    this.gateways = new GatewayIdentities(storage, () => this.search.routesChanged());
    this.search = new ConversationSearch(
      () => this.hosts.snapshot.map((state) => ({ state, marks: this.sidebar.marks(state.target).marks })),
      this.gateways,
      () => this.publish(),
    );
    this.cluster = new ClusterModel(storage, () => this.publish());
    this.shortcuts = new KeyboardShortcuts(storage, () => this.publish());
    this.tokenUsage = new TokenUsageRecords(storage);
    this.hosts = new HostServices(rpcFactory, accountReader, {
      event: (target, frame) => this.event(target, frame),
      connected: (host) => {
        if (!host.target.enrollment) this.gateways.refresh(host);
      },
      disconnected: (host) => {
        if (!host.controller.signal.aborted && host.status !== "connecting") this.gateways.disconnected(host);
        if (host.status !== "connecting") this.preferences.invalidate(host);
        this.directoryOwners.get(host.host.id)?.directories.connectionChanged();
        this.visualPages.disconnected(host.host.id);
        this.sessions.disconnected(host);
        this.sidebar.disconnected(host);
      },
      restore: (target) => {
        this.visualPages.reconnected(target);
        return this.restoreContext(target);
      },
      retiring: (host) => {
        this.sessions.retireHost(host);
        const navigation = this.state.agentNavigation;
        if (
          navigation &&
          [navigation.parent, navigation.child].some((address) => sameBinding(address, host.target))
        )
          this.state.agentNavigation = undefined;
      },
      canRetire: (target) => !this.sessions.hasContext(target),
      selectedTarget: () => this.selectedHost?.target,
      protectedAddresses: () => [
        ...(this.state.selected ? [this.state.selected] : []),
        ...[...this.sessions.snapshot.values()]
          .filter((conversation) => conversation.activeTurnId !== null || conversation.submitting)
          .map((conversation) => conversation.address),
        ...this.sidebar.liveAddresses(),
      ],
      syncPreferences: (host) => {
        void this.preferences.syncHost(host);
      },
      catalogReady: () => this.settings.seedNewDraft(),
      publish: () => this.publish(),
      report: (error) => this.report(error),
    });
    this.sidebar = new ConversationSidebarModel(
      this.hosts,
      storage,
      () => this.publish(),
      (error) => this.report(error),
      (host, threadId, records) => this.alertQuestions(host, threadId, records),
    );
    this.accountUsageStore = this.hosts.accountUsage;
    this.resets = new ResetRedemptions(
      storage,
      sendReset,
      () => this.publish(),
      (provider) => void this.accountUsageStore.refresh(provider).catch(() => undefined),
    );
    this.visualPages = new VisualPages({
      host: (address) => this.hosts.get(address),
      supportsState: (hostId) => this.hostDirectories(hostId).resolveVisualState(),
      cwd: (address) => this.sessions.get(address)?.snapshot?.header.cwd || undefined,
      acceptsSend: (address) => {
        const conversation = this.selectedConversation;
        return Boolean(
          conversation &&
            addressKey(conversation.address) === addressKey(address) &&
            acceptsDirectInput(conversation.header),
        );
      },
      send: (text) => this.send("send", text),
    });
    this.drafts = new ComposerDraftStore(
      storage,
      () => ({ key: this.draftKey, host: this.selectedHost?.host }),
      () => this.dispatcher.protectedDraftKeys(),
      () => this.publish(),
    );
    this.uploads = new AttachmentUploads(this.drafts, uploadTransport, (live) => this.publish(live));
    this.sessions = new ConversationSessions(
      this.hosts,
      () => this.state.selected,
      (live) => this.publish(live),
      () => this.dispatcher.pendingReceipts,
      (conversation) => this.dispatcher.reconcileReceipts(conversation),
      (target, notification) => this.event(target, notification),
      (conversation, settings) => this.settings.observe(conversation, settings),
      (host, value) => {
        this.sidebar.receiveActivity(host, value);
        this.dispatcher.activityChanged();
      },
      (host, threadId, inventory) => this.sidebar.receiveQuestions(host, threadId, inventory),
      (hostId) =>
        this.directoryOwners.get(hostId)?.directories.resolveClaudeQueue() ?? Promise.resolve(undefined),
    );
    this.preferences = new SyncedPreferenceExchange(
      storage,
      this.hosts,
      () => this.publish(),
      () => this.settings.seedNewDraft(),
      (error) => this.report(error),
    );
    this.drawerPreferences = new ConversationDrawerPreferences(
      storage,
      () => this.preferences.get("conversationDrawer.mode") ?? "priority",
      () => this.publish(),
    );
    this.settings = new ConversationSettingsSelection(
      this.hosts,
      this.drafts,
      this.preferences,
      () => this.current(),
      (target) => this.selectTarget(target),
      () => this.disposed,
      () => this.accountUsageStore.selectedClaudeFamilies(),
      storage,
      () => this.publish(),
      (address, header) => this.sessions.acceptSwitchHeader(this.hosts.get(address), header),
    );
    this.dispatcher = new TurnDispatcher(
      this.hosts,
      this.sessions,
      this.drafts,
      storage,
      () => this.current(),
      {
        choices: () => this.choices(),
        sendsDictationAudio: () => this.sendsDictationAudio,
        selectStarted: (address, fence) => {
          if (this.selection === fence) this.state.selected = address;
        },
        isRetired: () => this.disposed,
        claudeQueue: (hostId) => this.claudeQueue(hostId),
        visualPinContexts: (pins) => {
          const address = this.selectedConversation?.address;
          if (!address || this.hostDirectories(address.hostId).visualState !== true)
            throw new Error("This host no longer accepts visual pins. Remove them to send.");
          return this.visualPages.pinContexts(address, pins);
        },
        sentVisualPins: (pins) => {
          const address = this.selectedConversation?.address;
          if (address) this.visualPages.sentPins(address, pins);
        },
        publish: () => this.publish(),
        report: (error) => this.report(error),
      },
    );
    if (this.drawerPreferences.restoreError)
      this.state.error = `Saved drawer preferences could not be read: ${this.drawerPreferences.restoreError}`;
    if (this.preferences.restoreError)
      this.state.error = `Saved preferences could not be read: ${this.preferences.restoreError}`;
    try {
      this.drafts.restore();
      this.dispatcher.restore();
    } catch {
      this.state.error =
        "Saved drafts or submission receipts could not be read. Browser storage was left untouched.";
    }
    this.snapshot = this.project();
    if (typeof window !== "undefined" && typeof document !== "undefined") {
      document.addEventListener(
        "visibilitychange",
        () => {
          this.syncAccountUsageForeground();
          this.search.setVisible(this.sidebar.isOpen && document.visibilityState === "visible");
        },
        { signal: this.lifecycle.signal },
      );
      window.addEventListener("pageshow", () => this.syncAccountUsageForeground(), {
        signal: this.lifecycle.signal,
      });
      window.addEventListener("pagehide", () => this.accountUsageStore.stopForeground(), {
        signal: this.lifecycle.signal,
      });
    }
  }
  private current() {
    return {
      host: this.selectedHost,
      conversation: this.selectedConversation,
      draft: this.draft,
      draftKey: this.draftKey,
      selected: this.state.selected,
      selection: this.selection,
    };
  }
  private project(): Snapshot {
    return {
      ...this.state,
      hosts: this.hosts.snapshot,
      contexts: this.hosts.allContexts,
      conversations: this.sessions.snapshot,
      drafts: this.drafts.snapshot,
      sidebar: this.drawerSnapshot(),
      accountUsage: this.accountUsage,
      geminiUsage: geminiUsage(this.hosts.snapshot, Date.now() / 1000),
      directoryPicker: this.picker,
      favoriteFolders: this.favoriteFolders,
      alert: this.alerts.current,
      search: this.search.snapshot,
      resetRedemptions: this.resets.snapshot,
      cluster: this.cluster.snapshot,
      shortcutOverrides: this.shortcuts.overrides,
    };
  }
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
  getSnapshot = () => this.snapshot;
  get isRetired() {
    return this.disposed;
  }
  get isSubmitting() {
    return this.dispatcher.isSubmitting(this.draftKey);
  }
  get selectedConversation() {
    return this.state.selected ? this.sessions.get(this.state.selected)?.snapshot : undefined;
  }
  get selectedHost() {
    const target =
      this.state.selectedTarget ??
      (this.state.selectedHostId ? { hostId: this.state.selectedHostId } : undefined);
    return target ? this.hosts.allContexts.get(targetKey(target)) : undefined;
  }
  get draftKey() {
    return this.state.selected
      ? addressKey(this.state.selected)
      : `${this.newDraftPrefix}${this.state.newDraftId}`;
  }
  get newDraftPrefix() {
    return `new:${encodeURIComponent(JSON.stringify(this.selectedHost?.target ?? { hostId: this.state.selectedHostId ?? "unconfigured" }))}:`;
  }
  get draft() {
    const saved = this.drafts.snapshot.get(this.draftKey) ?? blank(this.selectedHost?.host);
    const draft = saved.provider === "claude" ? { ...saved, model: canonicalModelID(saved.model) } : saved;
    const conversation = this.selectedConversation;
    return conversation ? { ...draft, cwd: conversation.header.cwd } : draft;
  }
  private publish(live = false) {
    if (this.disposed) return;
    if (live) {
      if (!this.timer)
        this.timer = setTimeout(() => {
          this.timer = undefined;
          this.publish();
        }, 80);
      return;
    }
    clearTimeout(this.timer);
    this.timer = undefined;
    this.state = { ...this.state, revision: this.state.revision + 1 };
    this.snapshot = this.project();
    this.scheduleGeminiReset();
    for (const listener of this.listeners) listener();
  }
  private scheduleGeminiReset() {
    clearTimeout(this.geminiResetTimer);
    const now = Date.now() / 1000;
    const next = Math.min(
      ...(this.snapshot.geminiUsage?.accounts ?? []).flatMap((account) =>
        account.rows.flatMap((row) =>
          row.resetsAt !== undefined && row.resetsAt > now ? [row.resetsAt] : [],
        ),
      ),
    );
    if (!Number.isFinite(next)) return;
    this.geminiResetTimer = setTimeout(
      () => this.publish(),
      Math.min(Math.ceil((next - now) * 1000), 2_147_483_647),
    );
  }
  report(error: unknown) {
    this.state.error = failure(error);
    this.publish();
  }
  clearError() {
    this.state.error = undefined;
    this.publish();
  }

  setRenderer(renderer: Renderer) {
    this.sessions.setRenderer(renderer);
  }
  markdownReady(id: string, result: MarkdownBlocks) {
    this.sessions.markdownReady(id, result);
  }
  preference<K extends PreferenceKey>(key: K): PreferenceValues[K] | null {
    return this.preferences.get(key);
  }
  setPreference<K extends PreferenceKey>(key: K, value: PreferenceValues[K] | null) {
    this.preferences.set(key, value);
  }
  visibleReasoningLevels(provider: "codex" | "claude") {
    return this.preferences.visibleEfforts(provider);
  }
  get selectedThemeID() {
    return this.preferences.themeID;
  }
  syncPreferences() {
    return this.preferences.sync();
  }
  featureTransport(owner: string | ExecutionTarget | undefined = this.selectedHost?.target) {
    if (!owner) throw new Error("Choose a configured host first");
    const host = this.hosts.get(
      typeof owner === "string" && this.selectedHost?.target.hostId === owner
        ? this.selectedHost.target
        : owner,
    );
    return this.hosts.featureTransport(
      host,
      this.selectedHost && sameBinding(this.selectedHost.target, host.target)
        ? this.draft.cwd
        : host.host.cwd,
    );
  }
  private clusterHosts(): ClusterHost[] {
    return this.hosts.snapshot
      .filter((state) => state.status === "connected")
      .map((state) => ({
        id: state.host.id,
        name: state.host.name,
        call: (method, params) =>
          state.rpc.call(method, params, { signal: state.controller.signal, timeout: 10000 }),
      }));
  }
  get clusterAnchor() {
    const id = this.state.selectedHostId;
    return id ? this.cluster.gatewayId(id) : undefined;
  }
  clusterGatewayId(hostId: string) {
    return this.cluster.gatewayId(hostId);
  }
  isClusterMember(gatewayId: string, anchor: string) {
    return this.cluster.isMember(gatewayId, anchor);
  }
  refreshCluster() {
    return this.cluster.refresh(this.clusterHosts());
  }
  joinCluster(gatewayId: string) {
    const anchor = this.clusterAnchor;
    if (!anchor) throw new Error("Select a host with a verified gateway identity first");
    return this.cluster.join(gatewayId, anchor, this.clusterHosts());
  }
  removeFromCluster(gatewayId: string) {
    return this.cluster.remove(gatewayId, this.clusterHosts());
  }
  async retryCluster(membership: string) {
    await this.cluster.retry(membership, this.clusterHosts());
    await this.refreshCluster();
  }
  setShortcut(command: string, shortcut: StoredShortcut | null) {
    this.shortcuts.set(command, shortcut);
  }
  resetShortcuts() {
    this.shortcuts.reset();
  }
  get shortcutRestoreError() {
    return this.shortcuts.restoreError;
  }
  async deleteHost(id: string) {
    await api(`/api/hosts?id=${encodeURIComponent(id)}`, { method: "DELETE" });
    await this.refreshHosts();
  }
  async refreshHosts() {
    await this.readHosts();
    await Promise.all([
      this.refreshHistories(),
      this.refreshVersions(),
      this.refreshAccountUsage("all", false),
    ]);
  }
  async loadHosts() {
    await this.readHosts();
    void this.refreshVersions();
  }
  private async readHosts() {
    const { hosts } = await api<{ hosts: Host[] }>("/api/hosts");
    this.configureHosts(hosts);
  }

  async refreshHistories() {
    await Promise.allSettled(this.hosts.snapshot.slice(0, 3).map((host) => this.refreshHost(host.host.id)));
  }
  configureHosts(hosts: Host[]) {
    this.hosts.configure(hosts);
    this.sidebar.reconcile();
    this.gateways.configure(this.hosts.snapshot);
    this.accountUsageStore.reconcile();
    this.syncAccountUsageForeground();
    this.reconcileDirectories();
    if (!this.hosts.snapshot.some((host) => host.host.id === this.state.selectedHostId)) {
      this.supersedePendingNavigation();
      this.state.agentNavigation = undefined;
      this.state.selectedHostId = this.hosts.snapshot[0]?.host.id;
      this.state.selectedTarget = this.state.selectedHostId
        ? { hostId: this.state.selectedHostId }
        : undefined;
      this.state.selected = undefined;
    }
    this.publish();
  }
  async refreshAccounts(hostId = this.state.selectedHostId) {
    if (hostId) await this.hosts.refreshAccounts(hostId);
  }
  async refreshHost(id: string | ExecutionTarget, older = false) {
    const host = this.hosts.get(id);
    await this.hosts.refresh(id, older);
    if (!this.hosts.present(host)) return;
    const reads = [this.sidebar.refresh(host)];
    if (!host.target.enrollment) {
      const directories = this.hostDirectories(host.host.id);
      reads.push(
        directories.syncFavorites(),
        directories.resolveHomePath().then(() => {}),
      );
    }
    await Promise.allSettled(reads);
  }
  async retryHost(target: ExecutionTarget) {
    await this.hosts.connectNow(this.hosts.get(target)).catch(() => undefined);
  }
  refreshVersions() {
    return this.hosts.refreshVersions();
  }
  async restoreContext(target: ExecutionTarget) {
    const host = this.hosts.allContexts.get(targetKey(target));
    if (!host) return;
    const controller = host.controller;
    const read = this.hosts.beginRestore(host);
    try {
      await this.refreshHost(target);
      if (controller.signal.aborted || !this.hosts.present(host) || host.restoreRead !== read) return;
      const resumed = await this.sessions.resume(host).catch(() => new Set<ConversationSession>());
      if (controller.signal.aborted || !this.hosts.present(host) || host.restoreRead !== read) return;
      await Promise.allSettled(
        [...this.sessions.snapshot.values()]
          .filter((conversation) => {
            const session = this.sessions.get(conversation.address);
            return sameBinding(conversation.address, target) && !(session && resumed.has(session));
          })
          .map((conversation) => this.loadConversation(conversation.address)),
      );
    } catch (error) {
      if (!controller.signal.aborted && this.hosts.present(host) && host.restoreRead === read) {
        this.hosts.setError(host, error);
        this.publish();
      }
    }
  }
  async selectTarget(target: ExecutionTarget) {
    target = decodeTarget(target);
    const fence = this.supersedePendingNavigation();
    const context = await this.hosts.ensure(target);
    if (fence !== this.selection || !this.hosts.present(context)) return;
    this.state.selectedHostId = target.hostId;
    this.state.selectedTarget = target;
    this.newConversation();
    if (context.history === "unread") await this.refreshHost(target);
  }
  selectHost(id: string) {
    this.hosts.get(id);
    this.state.selectedHostId = id;
    this.state.selectedTarget = { hostId: id };
    this.newConversation();
    if (this.hosts.get(id).history === "unread")
      void this.refreshHost(id).catch((error) => this.report(error));
  }
  conversationAt(address: Address) {
    return this.sessions.get(address)?.snapshot;
  }
  discardProvisionalVoiceConversation(address: Address) {
    const conversation = this.sessions.get(address)?.snapshot;
    if (
      !conversation ||
      conversation.rows.length ||
      !this.state.selected ||
      addressKey(this.state.selected) !== addressKey(address)
    )
      return;
    if (this.hosts.allContexts.has(targetKey(address)))
      this.hosts.forgetThread(this.hosts.get(address), address.threadId);
    const { model, provider, effort, fast, serviceTier, cwd } = this.draft;
    this.newConversation();
    this.updateDraft({ cwd, model, provider, effort, fast, serviceTier });
  }
  newConversation() {
    this.closeDirectoryPicker();
    this.supersedePendingNavigation();
    this.state.agentNavigation = undefined;
    this.seenCompletion = undefined;
    this.state.selected = undefined;
    this.state.newDraftId = crypto.randomUUID();
    this.settings.seedNewDraft();
    this.publish();
  }
  async newConversationInHome() {
    this.newConversation();
    const { selectedHostId, newDraftId } = this.state;
    if (!selectedHostId) return;
    const home = await this.hostDirectories(selectedHostId).resolveHomePath();
    if (
      this.disposed ||
      this.state.selectedHostId !== selectedHostId ||
      this.state.newDraftId !== newDraftId ||
      this.state.selected
    )
      return;
    this.updateDraft({ cwd: home });
  }
  startsNewConversation(cwd: string) {
    const path = cwd.trim();
    return (
      Boolean(path) && path !== this.draft.cwd && Boolean(this.selectedConversation || this.isSubmitting)
    );
  }
  selectWorkingDirectory(cwd: string) {
    const path = cwd.trim();
    if (!path) throw new Error("Choose a working directory");
    if (path === this.draft.cwd) return;
    if (this.startsNewConversation(path)) {
      const { model, provider, effort, fast, serviceTier } = this.draft;
      this.newConversation();
      this.updateDraft({ cwd: path, model, provider, effort, fast, serviceTier });
      return;
    }
    this.updateDraft({ cwd: path });
  }
  async selectDraft(key: string) {
    const match = /^new:([^:]+):(.+)$/.exec(key);
    const encoded = match?.[1];
    const target = encoded ? decodeTarget(JSON.parse(decodeURIComponent(encoded))) : undefined;
    const hostId = target?.hostId;
    const draftId = match?.[2];
    if (!hostId || !draftId || !this.drafts.snapshot.has(key))
      throw new Error("The saved draft is unavailable");
    if (!target) throw new Error("The saved draft target is unavailable");
    const fence = this.supersedePendingNavigation();
    await this.hosts.ensure(target);
    if (fence !== this.selection) return;
    this.state.selectedTarget = target;
    this.supersedePendingNavigation();
    this.state.agentNavigation = undefined;
    this.state.selectedHostId = hostId;
    this.state.newDraftId = draftId;
    this.state.selected = undefined;
    this.publish();
  }
  async selectConversation(address: Address) {
    address = conversationAddress(address, address.threadId);
    const fence = this.supersedePendingNavigation();
    if (!this.hosts.allContexts.has(targetKey(address))) await this.hosts.ensure(address);
    if (fence !== this.selection) return;
    this.presentConversation(address, undefined);
    try {
      await this.loadConversation(address);
      if (fence === this.selection) this.seedConversationDraft(address);
    } catch (error) {
      if (fence === this.selection) this.report(error);
    }
  }
  private supersedePendingNavigation() {
    this.selection += 1;
    return this.selection;
  }
  private presentConversation(address: Address, navigation: Snapshot["agentNavigation"]) {
    this.state.selectedHostId = address.hostId;
    this.state.selectedTarget = {
      hostId: address.hostId,
      ...(address.enrollment ? { enrollment: address.enrollment } : {}),
    };
    if (!this.state.selected || addressKey(this.state.selected) !== addressKey(address))
      this.seenCompletion = undefined;
    this.state.selected = address;
    this.state.agentNavigation = navigation;
    this.alerts.dismissConversation(address);
    this.closeDirectoryPicker();
    this.publish();
  }
  private seedConversationDraft(address: Address) {
    const conversation = this.sessions.get(address)?.snapshot;
    if (conversation && !this.drafts.snapshot.has(addressKey(address)))
      this.updateDraft({
        model: conversation.header.model ?? "",
        effort: conversation.header.reasoningEffort ?? "",
        provider: conversation.header.provider,
      });
    if (conversation?.header.provider === "codex")
      this.settings.observe(conversation, conversation.header.extra ?? {}, true);
    if (conversation) void this.settings.restoreSavedSettings(address);
  }
  private async loadNavigationConversation(address: Address, fence: number) {
    try {
      const host = await this.hosts.ensure(address);
      if (fence !== this.selection || !this.hosts.present(host) || this.disposed) return false;
      await this.loadConversation(address);
      return (
        fence === this.selection &&
        this.hosts.present(host) &&
        !this.disposed &&
        this.sessions.get(address)?.snapshot.status === "ready"
      );
    } catch (error) {
      if (fence === this.selection && !this.disposed) throw error;
      return false;
    }
  }
  async openConversationLink(fragment: string) {
    const fence = this.supersedePendingNavigation();
    const current = () => fence === this.selection && !this.disposed;
    const link = conversationLink(fragment);
    await this.gateways.prepareLink();
    if (!current()) return;
    const host = this.gateways.linkedHost(link.gatewayId);
    if ("cwd" in link) {
      this.selectHost(host.host.id);
      this.drafts.appendLink(link.draft, this.draftKey, link.cwd);
      return this.draftKey;
    }
    const address = conversationAddress(host.target, link.threadId);
    const ready = await this.loadNavigationConversation(address, fence);
    if (!current()) return;
    const conversation = this.sessions.get(address)?.snapshot;
    if (
      !ready ||
      this.gateways.linkedHost(link.gatewayId) !== host ||
      conversation?.header.id !== address.threadId
    )
      throw new Error("The linked conversation is unavailable.");
    if (link.draft && !acceptsDirectInput(conversation.header))
      throw new Error("This conversation doesn’t accept messages.");
    this.presentConversation(address, undefined);
    const key = addressKey(address);
    if (!this.drafts.get(key)) this.seedConversationDraft(address);
    if (link.draft) this.drafts.appendLink(link.draft, key);
    if (link.itemKey)
      void this.revealItem(host, address, link.itemKey, fence).catch((error) => {
        if (current()) this.report(error);
      });
    return key;
  }
  async openAgentConversation(child: Address, parent: Address) {
    child = conversationAddress(child, child.threadId);
    parent = conversationAddress(parent, parent.threadId);
    const fence = this.supersedePendingNavigation();
    if (!(await this.loadNavigationConversation(child, fence)) || fence !== this.selection || this.disposed)
      return;
    this.presentConversation(child, { parent, child });
    this.seedConversationDraft(child);
  }
  async returnToAgentParent() {
    const recorded = this.state.agentNavigation;
    const selected = this.state.selected;
    const derived = selected && this.agentParent(selected);
    const navigation =
      recorded && selected && addressKey(selected) === addressKey(recorded.child)
        ? recorded
        : selected && derived
          ? { parent: derived, child: selected }
          : undefined;
    if (!navigation) return;
    const fence = this.supersedePendingNavigation();
    if (
      !(await this.loadNavigationConversation(navigation.parent, fence)) ||
      fence !== this.selection ||
      this.disposed
    )
      return;
    if (
      this.state.agentNavigation !== recorded ||
      !this.state.selected ||
      addressKey(this.state.selected) !== addressKey(navigation.child)
    )
      return;
    this.presentConversation(navigation.parent, undefined);
    this.seedConversationDraft(navigation.parent);
  }
  agentSender(sender: Address) {
    const host = this.gateways.resolve(sender.hostId);
    if (!host) return;
    const address = conversationAddress(host.target, sender.threadId);
    const header = this.knownHeader(address);
    return { address, title: header && this.headerTitle(address, header) };
  }
  agentParent(address: Address): Address | undefined {
    const header = this.knownHeader(address);
    const parent = header && agentParentThreadId(header);
    return parent ? conversationAddress(address, parent) : undefined;
  }
  get subagentContext() {
    const child = this.state.selected;
    const header = child && this.knownHeader(child);
    const parent = child && this.agentParent(child);
    if (!child || !header || !parent) return undefined;
    const parentHeader = this.knownHeader(parent);
    return {
      threadId: child.threadId,
      title: this.headerTitle(child, header),
      parent,
      parentTitle: parentHeader && this.headerTitle(parent, parentHeader),
      askTarget: this.agentRequestTarget(parent),
    };
  }
  async askAgentParent() {
    const context = this.subagentContext;
    if (!context?.askTarget) throw new Error("The parent conversation is unavailable.");
    const target = context.askTarget;
    await this.selectConversation(target);
    if (!this.state.selected || addressKey(this.state.selected) !== addressKey(target)) return;
    const header = this.knownHeader(target);
    if (!header || !acceptsDirectInput(header)) return;
    const key = addressKey(target);
    const draft = this.drafts.get(key);
    const request = `Regarding your agent "${context.title}" (conversation ${context.threadId}): `;
    this.drafts.update({ text: `${draft?.text ? `${draft.text}\n\n` : ""}${request}` }, key);
  }
  private agentRequestTarget(parent: Address) {
    const visited = new Set<string>();
    for (let next: Address | undefined = parent; next && !visited.has(addressKey(next)); ) {
      visited.add(addressKey(next));
      const header = this.knownHeader(next);
      if (!header) return undefined;
      if (acceptsDirectInput(header)) return next;
      next = this.agentParent(next);
    }
    return undefined;
  }
  private knownHeader(address: Address): ConversationHeader | undefined {
    return (
      this.sessions.get(address)?.snapshot.header ??
      this.hosts.get(address).threads.find((header) => header.id === address.threadId)
    );
  }
  private headerTitle(address: Address, header: ConversationHeader) {
    return conversationTitle(
      header,
      this.conversationMarks(address)?.marks?.threads[address.threadId]?.pinName,
    );
  }

  loadConversation(address: Address) {
    return this.sessions.load(address);
  }
  async older() {
    await (this.state.selected ? this.sessions.get(this.state.selected)?.older() : undefined);
  }
  async newer() {
    await (this.state.selected ? this.sessions.get(this.state.selected)?.newer() : undefined);
  }
  updateDraft(change: Partial<Draft>, key = this.draftKey, edit?: TextEdit) {
    this.drafts.update(
      change.fast !== undefined && !("serviceTier" in change)
        ? { ...change, serviceTier: change.fast ? "fast" : null }
        : change,
      key,
      edit,
    );
  }
  get sendsDictationAudio() {
    return this.preference("transcription.sendAudio") === true;
  }
  supportsDictationAudio(target: ExecutionTarget | undefined) {
    const host = target ? this.hosts.allContexts.get(targetKey(target)) : undefined;
    return this.sendsDictationAudio && host?.dictationAudioV1 === true;
  }
  applyDictation(key: string, text: string, everyone?: string, audio?: DraftRecording) {
    if (this.disposed) throw new Error("The workspace closed; the recording was retained for recovery.");
    this.drafts.applyDictation(key, text, everyone, audio);
  }
  keepUncertainDraft() {
    if (this.isSubmitting || !this.draft.uncertain) return;
    this.drafts.update({ uncertain: undefined });
    this.drafts.flush();
  }
  restoreEveryone() {
    this.drafts.restoreEveryone();
  }
  flushDrafts() {
    this.drafts.flush();
    this.tokenUsage.flush();
  }
  prepareForReload() {
    this.drafts.flushRequired();
  }
  choices() {
    return this.settings.choices();
  }
  modelVisibilityChoices() {
    return this.settings.modelVisibilityChoices();
  }
  refreshModelCatalog() {
    const host = this.selectedHost;
    if (!host) throw new Error("Choose a configured host first");
    return this.hosts.refreshCatalog(host);
  }
  newChatDefaultModel() {
    return this.settings.newChatDefaultModel();
  }
  setReasoningVisible(provider: "codex" | "claude", effort: string, visible: boolean) {
    this.settings.setReasoningVisible(provider, effort, visible);
  }
  setModelVisible(provider: Provider, id: string, visible: boolean) {
    this.settings.setModelVisible(provider, id, visible);
  }
  chooseModel(choice: ModelChoice | undefined) {
    return this.settings.chooseModel(choice);
  }
  chooseReasoning(effort: string) {
    return this.settings.chooseReasoning(effort);
  }
  chooseSpeed(speed: ConversationSpeed) {
    return this.settings.chooseSpeed(speed);
  }
  prepareVoiceConversation(): Promise<Conversation> {
    const draft = this.draft;
    const choice = this.choices().find(
      (model) => model.id === draft.model && model.provider === draft.provider,
    );
    const unavailable = this.settings.missingClaudeGemini(choice);
    if (unavailable) return Promise.reject(new Error(unavailable.reason));
    const selected = this.selectedConversation;
    if (selected && allowsAction(selected.header.switching, "voice") === false)
      return Promise.reject(new Error(actionUnavailable));
    return this.dispatcher.prepareVoiceConversation();
  }
  voiceChoices(address: Address) {
    const conversation = this.sessions.get(address)?.snapshot;
    if (!conversation) return [];
    const host = this.hosts.get(address);
    const switches = allowsSwitching(conversation.header.switching);
    return this.choices().filter((choice) =>
      switches
        ? supportsFeature(host.antigravity, choice.provider, "voice")
        : choice.provider === conversation.header.provider,
    );
  }
  async send(mode: "send" | "queue" = "send", override?: string) {
    if (!override && this.pendingUploads.length) throw new Error("Wait for files to finish uploading");
    const address = this.selectedConversation?.address;
    const draftKey = this.draftKey;
    if (!override && address && this.draft.visualPins?.length) {
      const draft = this.drafts.get(draftKey);
      const selection = this.selection;
      await this.hostDirectories(address.hostId).resolveVisualState();
      const selected = this.selectedConversation?.address;
      if (
        this.selection !== selection ||
        this.draftKey !== draftKey ||
        !selected ||
        addressKey(selected) !== addressKey(address)
      )
        throw new Error("The conversation changed before sending");
      if (this.drafts.get(draftKey) !== draft)
        throw new Error("The draft changed before sending. Send the updated draft when ready.");
      if (this.pendingUploads.length) throw new Error("Wait for files to finish uploading");
    }
    return this.dispatcher.send(mode, override);
  }
  openVisualPage(visual: VisualIdentity, deliver: (json: string | null) => void) {
    return this.visualPages.open(visual, deliver);
  }

  watchVisualErrors(address: Address, title: string, listener: (errors: readonly string[]) => void) {
    return this.visualPages.watchErrors(address, title, listener);
  }

  storesVisualState(hostId: string) {
    return this.hostDirectories(hostId).resolveVisualState();
  }
  get gatewayWarning() {
    const hostId = this.selectedHost?.host.id;
    return hostId ? this.gatewayWarnings.get(hostId) : undefined;
  }
  dismissGatewayWarning() {
    const hostId = this.selectedHost?.host.id;
    if (hostId && this.gatewayWarnings.delete(hostId)) this.publish();
  }
  get settingsFeedback() {
    return this.settings.settingsFeedback(this.selectedConversation);
  }
  dismissSettingsFeedback() {
    const conversation = this.selectedConversation;
    if (conversation) this.settings.dismissSettingsFeedback(conversation);
  }
  async retrySettings() {
    const conversation = this.selectedConversation;
    if (conversation) await this.settings.retrySettings(conversation);
  }
  get draftSaveError() {
    return this.drafts.saveError;
  }
  retryDraftSave() {
    this.drafts.flush();
  }
  modelUnavailable(choice: ModelChoice | undefined) {
    return this.settings.modelUnavailable(choice);
  }
  async retryModelSettings() {
    await this.settings.retryModelSettings();
  }
  get metadataStatus() {
    return this.settings.metadataStatus(this.state.selected);
  }
  async retryMetadataSync() {
    if (this.state.selected) await this.settings.retryMetadataSync(this.state.selected);
  }
  async resolveMetadataConflict(keepLocal: boolean) {
    if (this.state.selected) await this.settings.resolveMetadataConflict(this.state.selected, keepLocal);
  }
  providerNotice(choice: ModelChoice | undefined) {
    return this.settings.providerNotice(choice);
  }
  modelImpaired(choice: ModelChoice) {
    return modelImpaired(this.selectedHost?.providerHealth, choice);
  }
  get pendingUploads() {
    return this.uploads.pending(this.draftKey);
  }
  attachFiles(files: readonly File[]) {
    const host = this.selectedHost;
    if (!host) throw new Error("Choose a host before attaching files");
    const key = this.draftKey;
    if (!this.drafts.snapshot.has(key)) this.updateDraft({}, key);
    this.uploads.add(key, host.host.id, files);
  }
  retryUpload(id: string) {
    this.uploads.retry(id);
  }
  removeUpload(id: string) {
    this.uploads.remove(id);
  }
  interrupt() {
    return this.dispatcher.interrupt();
  }
  get dispatchBlock() {
    const conversation = this.selectedConversation;
    const host = this.selectedHost;
    if (!conversation || !host) return undefined;
    return dispatchBlock(
      this.sidebar.activityValue(host),
      conversation.address.threadId,
      typeof conversation.activeTurnId === "string",
      conversation.header.switching,
    );
  }
  get selectedExternalActivity() {
    const conversation = this.selectedConversation;
    const host = this.selectedHost;
    return conversation && host
      ? externalActivityState(this.sidebar.activityValue(host), conversation.address.threadId)
      : undefined;
  }
  get compaction() {
    return this.dispatcher.compaction(this.state.selected);
  }
  get compactionUnavailableReason() {
    return this.dispatcher.compactionUnavailableReason();
  }
  refreshCompactionStatus() {
    return this.dispatcher.refreshCompactionStatus();
  }
  dismissCompaction() {
    if (this.state.selected) this.dispatcher.dismissCompaction(this.state.selected);
  }
  get takeOverState() {
    return this.dispatcher.takeOverState(this.state.selected);
  }
  takeOver() {
    return this.dispatcher.takeOver();
  }
  dismissTakeOverFailure() {
    if (this.state.selected) this.dispatcher.dismissTakeOverFailure(this.state.selected);
  }
  stopState(conversation: Conversation) {
    return this.dispatcher.stopState(conversation);
  }
  get stopFailure() {
    return this.dispatcher.stopFailure(this.state.selected);
  }
  dismissStopFailure() {
    this.dispatcher.dismissStopFailure();
  }
  async deleteQueued(id: string) {
    if (this.state.selected) await this.sessions.get(this.state.selected)?.deleteQueued(id);
  }
  startQueued(id: string) {
    return this.dispatcher.startQueued(id);
  }
  editQueued(entry: QueuedSubmission) {
    return this.dispatcher.editQueued(entry);
  }
  async refreshQuestions(conversation = this.selectedConversation) {
    if (conversation) await this.sessions.get(conversation.address)?.refreshQuestions();
  }
  async answerQuestion(record: QuestionRecord, answers: Record<number, string>) {
    const conversation = this.selectedConversation;
    const current = conversation?.questions;
    if (!conversation || current?.status !== "ready" || current.value.coverage !== "ready")
      throw new Error("Refresh the question's status before answering");
    const latest = current.value.records.find((value) => value.itemId === record.itemId);
    if (!latest || latest.revision !== record.revision)
      throw new Error("The question changed; refresh it before answering");
    const slots = latest.questions.filter((slot) => answers[slot.index]?.trim());
    if (slots.some((slot) => slot.resolution === "answered"))
      throw new Error("This question was already answered");
    if (
      slots.some((slot) => slot.resolution === "pending") &&
      !current.value.pendingItemIds?.includes(record.itemId)
    )
      throw new Error("Refresh the question's status before answering");
    await this.send("send", questionEnvelope(record, answers));
    await this.refreshQuestions(conversation);
  }

  async dismissQuestion(record: QuestionRecord) {
    if (this.state.selected) await this.sessions.get(this.state.selected)?.dismissQuestion(record);
  }
  answerRequest(request: RequestCard, result: unknown) {
    if (this.state.selected) this.sessions.get(this.state.selected)?.answerRequest(request, result);
  }
  async fork(address = this.state.selected) {
    if (!address) return;
    return this.forkThrough(address, null);
  }
  forkFrom(address: Address, turnId: string, itemId?: string) {
    return this.forkThrough(address, turnId, itemId);
  }
  editAsFork(address: Address, text: string, lastTurnId: string | null) {
    const conversation = this.selectedConversation;
    if (!conversation || addressKey(conversation.address) !== addressKey(address))
      throw new Error("Open the conversation before editing its message");
    const { model, provider, effort, fast, serviceTier } = this.draft;
    this.newConversation();
    this.updateDraft({
      text,
      attachments: [],
      cwd: conversation.header.cwd,
      model,
      provider,
      effort,
      fast,
      serviceTier,
      ...(lastTurnId ? { forkPoint: { threadId: address.threadId, lastTurnId } } : {}),
    });
  }
  private async forkThrough(address: Address, lastTurnId: string | null, lastItemId?: string) {
    if (!this.supports(address, "fork")) throw new Error(actionUnavailable);
    if (
      lastItemId &&
      !itemForkSupported(
        await this.hostDirectories(address.hostId).resolveItemForks(),
        this.forkProvider(address),
      )
    )
      throw new Error("This host can't fork from a message inside a turn. Update its runtime to fork here.");
    const host = this.hosts.get(address);
    const selection = this.selection;
    if (lastTurnId && !lastItemId) {
      let cursor: string | null = null;
      let completed = false;
      for (let page = 0; page < 3; page++) {
        const response = object(
          await host.rpc.call(
            "thread/turns/list",
            {
              threadId: address.threadId,
              sortDirection: "desc",
              itemsView: "notLoaded",
              limit: 100,
              ...(cursor ? { cursor } : {}),
            },
            { signal: host.controller.signal },
          ),
        );
        if (!this.hosts.present(host)) return;
        const turn = array(response.data, 100)
          .map(object)
          .find((turn) => turn.id === lastTurnId);
        if (turn) {
          completed = turn.status === "completed";
          break;
        }
        cursor = optionalString(response.nextCursor);
        if (!cursor) break;
      }
      if (!completed)
        throw new Error(
          "Only a completed turn can be forked from this reply. Refresh its history and try again.",
        );
    }
    const result = object(
      await host.rpc.call(
        "thread/fork",
        {
          threadId: address.threadId,
          ...(lastTurnId ? { lastTurnId } : {}),
          ...(lastItemId ? { lastItemId } : {}),
        },
        { timeout: 150000, signal: host.controller.signal },
      ),
    );
    if (!this.hosts.present(host)) return;
    const thread = object(result.thread);
    const header = conversationHeader(thread, providerForThread(identifier(thread.id)));
    this.hosts.recordThread(host, header);
    if (selection === this.selection) await this.selectConversation({ ...host.target, threadId: header.id });
    else this.publish();
  }
  private switchHeaderAt(address: Address) {
    return (
      this.sessions.get(address)?.snapshot.header ??
      this.hosts.get(address).threads.find((thread) => thread.id === address.threadId)
    )?.switching;
  }
  private forkProvider(address: Address) {
    const switching = this.switchHeaderAt(address);
    return switching?.switched
      ? switching.selection.provider
      : threadProvider(this.hosts.get(address), address.threadId);
  }
  readonly supports = (address: Address, feature: AntigravityFeature) => {
    const action = featureActions[feature];
    return (
      (action && allowsAction(this.switchHeaderAt(address), action)) ??
      supportsFeature(
        this.hosts.get(address).antigravity,
        threadProvider(this.hosts.get(address), address.threadId),
        feature,
      )
    );
  };
  readonly resolveSwitchHeader = (address: Address) =>
    this.hosts.resolveSwitchHeader(this.hosts.get(address), address.threadId);
  readonly cachedSwitchHeader = (address: Address) => this.switchHeaderAt(address);
  recordAutomations(owner: ExecutionTarget, rules: readonly LinkedRule[]) {
    this.automationLinks.record(owner, rules);
    this.publish();
  }
  automationsFollowed(ids: readonly string[]) {
    this.automationLinks.followed(ids);
    this.publish();
  }
  get linkedAutomations(): LinkedAutomations | undefined {
    const conversation = this.selectedConversation;
    return conversation?.header.switching ? this.automationLinks.linked(conversation.address) : undefined;
  }
  readonly claudeQueue = (hostId: string) =>
    this.directoryOwners.get(hostId)?.directories.claudeQueue === true;
  readonly supportsItemForks = (address: Address) =>
    allowsAction(this.switchHeaderAt(address), "fork") !== false &&
    itemForkSupported(
      this.directoryOwners.get(address.hostId)?.directories.itemForks,
      this.forkProvider(address),
    );
  readonly homePath = (hostId: string) => {
    const state = this.directoryOwners.get(hostId)?.directories.home;
    return state?.status === "ready" ? state.value : undefined;
  };
  private drawerSnapshot() {
    return this.sidebar.snapshot(
      this.state.selected,
      this.drafts.snapshot,
      this.sessions.snapshot,
      this.drawerPreferences.snapshot,
      this.homePath,
      Math.floor(Date.now() / 1000),
    );
  }
  unfoldedConversationRows() {
    return this.sidebar.unfoldedRows(
      this.state.selected,
      this.drafts.snapshot,
      this.sessions.snapshot,
      this.drawerPreferences.snapshot,
      this.homePath,
      Math.floor(Date.now() / 1000),
    );
  }
  get favoriteFolders() {
    return favoriteFolders(
      this.hosts.snapshot.map((host) => ({
        id: host.host.id,
        name: host.host.name,
        paths: this.directoryOwners.get(host.host.id)?.directories.favorites ?? [],
        homePath: this.homePath(host.host.id),
      })),
    );
  }
  async selectFavoriteFolder(folder: FavoriteFolder) {
    if (this.state.selectedHostId !== folder.hostId) this.selectHost(folder.hostId);
    this.selectWorkingDirectory(folder.path);
  }
  get conversationDrawer() {
    return this.snapshot.sidebar;
  }
  get drawerArrangement() {
    return this.drawerPreferences.snapshot;
  }
  openDrawer() {
    if (!this.sidebar.isOpen) this.drawerPreferences.resetReveals();
    this.sidebar.open(this.sessions.snapshot, this.homePath, Math.floor(Date.now() / 1000));
    this.search.setVisible(typeof document === "undefined" || document.visibilityState === "visible");
  }
  closeDrawer() {
    this.sidebar.close();
    this.search.setVisible(false);
  }
  setDrawerMode(mode: ConversationDrawerMode) {
    this.setPreference("conversationDrawer.mode", mode);
  }
  setDrawerUnreadOnly(value: boolean) {
    this.drawerPreferences.setUnreadOnly(value);
  }
  setDrawerQuery(query: string) {
    this.drawerPreferences.setQuery(query);
    this.search.setQuery(query);
  }
  revealSearchSection(kind: SearchSectionKind) {
    this.search.reveal(kind);
  }
  async openSearchResult(row: ConversationSearchRow) {
    const host = this.hosts.allContexts.get(targetKey(row.openingAddress));
    if (!host || (row.gatewayId && this.gateways.resolve(row.gatewayId) !== host))
      throw new Error("The origin of this search result is no longer available");
    if (row.gatewayId && this.gateways.isOffline(host))
      throw new Error(`Reconnect ${host.host.name} to open this result`);
    const opening = this.selectConversation(row.openingAddress);
    const fence = this.selection;
    const current = () => fence === this.selection && this.hosts.present(host);
    await opening;
    if (!current()) return false;
    const address = this.state.selected;
    if (!address || addressKey(address) !== addressKey(row.openingAddress)) return false;
    if (!row.itemKey) return true;
    return this.revealItem(host, address, row.itemKey, fence);
  }
  private async revealItem(host: HostState, address: Address, itemKey: string, fence: number) {
    const current = () => fence === this.selection && this.hosts.present(host);
    let location: Awaited<ReturnType<typeof locateSearchItem>>;
    try {
      location = await locateSearchItem(host, itemKey);
    } catch {
      return current();
    }
    if (!current()) return false;
    const { itemId, turnId } = location;
    if (location.threadId !== address.threadId || (!itemId && !turnId)) return true;
    const rows = () => this.sessions.get(address)?.snapshot.rows ?? [];
    const matchingTurn = () => (turnId ? rows().find((entry) => entry.entry.turnId === turnId) : undefined);
    const target = () => (itemId ? rows().find((entry) => entry.entry.item.id === itemId) : matchingTurn());
    for (let page = 0; !target() && page < searchRevealPageLimit; page++) {
      const conversation = this.sessions.get(address)?.snapshot;
      if (!current() || !conversation?.older) break;
      try {
        await this.sessions.get(address)?.older();
      } catch {
        break;
      }
    }
    if (!current()) return false;
    const found = target() ?? matchingTurn();
    if (!found) return true;
    this.state.reveal = {
      address,
      rowId: found.entry.item.id,
      id: (this.state.reveal?.id ?? 0) + 1,
    };
    this.publish();
    return true;
  }
  clearReveal(id: number) {
    if (this.state.reveal?.id !== id) return;
    this.state.reveal = undefined;
    this.publish();
  }
  private resetGateways(provider: Provider, accountId: string) {
    if (provider === "claude") return this.hosts.snapshot.map((host) => host.host.id);
    const account = this.accountUsageStore
      .snapshot(Math.floor(Date.now() / 1000), this.state.selectedTarget)
      .codex.accounts.find((entry) => entry.id === accountId);
    return (account?.targets ?? []).filter((target) => !target.enrollment).map((target) => target.hostId);
  }
  redeemReset(provider: Provider, account: UsageAccount, offer: ResetOffer) {
    const gateways = this.resetGateways(provider, account.id);
    const selected = this.state.selectedHostId;
    const hostId = selected && gateways.includes(selected) ? selected : gateways[0];
    if (!hostId) throw new Error("No gateway is available. Try again shortly.");
    return this.resets.use(provider, account.id, account.title, offer, hostId);
  }
  retryReset(provider: Provider, accountId: string) {
    return this.resets.retry(provider, accountId);
  }
  forgetReset(provider: Provider, accountId: string) {
    this.resets.forget(provider, accountId);
  }
  get agentCoverage() {
    return hostCoverage(this.hosts.snapshot);
  }
  agentParentCandidates(excluding: Address, query: string) {
    const needle = query.trim().toLowerCase();
    return this.hosts.snapshot.flatMap((state) =>
      state.threads.flatMap((header) => {
        const address = conversationAddress(state.target, header.id);
        if (addressKey(address) === addressKey(excluding)) return [];
        const title = conversationTitle(
          header,
          this.sidebar.marks(state.target).marks?.threads[header.id]?.pinName,
        );
        if (
          needle &&
          !title.toLowerCase().includes(needle) &&
          !state.host.name.toLowerCase().includes(needle)
        )
          return [];
        return [{ address, title, hostName: state.host.name }];
      }),
    );
  }
  async moveAgent(agent: Address, parent: Address | null) {
    const owner = this.hosts.allContexts.get(targetKey(agent));
    if (!owner || !this.hosts.present(owner)) throw new Error("That host isn't available");
    const parentOwner = parent ? this.hosts.allContexts.get(targetKey(parent)) : undefined;
    if (parent && !parentOwner) throw new Error("The new parent's host isn't available");
    const [agentGateway, parentGateway] = await Promise.all([
      this.gateways.gatewayId(owner),
      parentOwner ? this.gateways.gatewayId(parentOwner) : undefined,
    ]);
    await owner.rpc.call(
      "agent/parent/set",
      {
        protocol: 1,
        agent: { hostId: agentGateway, threadId: agent.threadId },
        parent: parent && parentGateway ? { hostId: parentGateway, threadId: parent.threadId } : null,
      },
      { signal: owner.controller.signal, timeout: 10000 },
    );
    await Promise.allSettled(
      [owner, ...(parentOwner && parentOwner !== owner ? [parentOwner] : [])].map((state) =>
        this.refreshHost(state.target),
      ),
    );
  }
  async askAgentToSearch(query: string) {
    this.newConversation();
    await this.send("send", agentPrompt(query.trim()));
  }
  setPinnedFolded(folded: boolean) {
    this.drawerPreferences.setPinnedFolded(folded);
  }
  setAutomationsFolded(folded: boolean) {
    this.drawerPreferences.setAutomationsFolded(folded);
  }
  setSettledFolded(folded: boolean) {
    this.drawerPreferences.setSettledFolded(folded);
  }
  setProjectFolded(key: string, folded: boolean) {
    this.drawerPreferences.setProjectFolded(
      key,
      folded,
      new Set(
        this.snapshot.sidebar.sections
          .filter((section) => section.kind === "project")
          .map((section) => section.id),
      ),
    );
  }
  setAllSectionsFolded(folded: boolean) {
    this.drawerPreferences.setAllSectionsFolded(
      folded,
      new Set(
        this.snapshot.sidebar.sections
          .filter((section) => section.kind === "project")
          .map((section) => section.id),
      ),
    );
  }
  revealProject(key: string) {
    this.drawerPreferences.revealProject(key);
  }
  revealAllAutomations() {
    this.drawerPreferences.revealAllAutomations();
  }
  revealMoreSettled() {
    this.drawerPreferences.revealMoreSettled();
  }
  conversationMarks(target = this.selectedHost?.target) {
    if (!target) return undefined;
    const store = this.sidebar.marks(target);
    return {
      marks: store.marks,
      status: store.status,
      error: store.error,
      pendingCount: store.pendingCount,
    } as const;
  }
  selectChangesView(address: Address, view: ChangesView) {
    const store = this.sidebar.marks(address);
    const followsTurn = store.marks?.defaultChangesView?.kind === "lastTurn";
    const reset = followsTurn ? view.kind === "lastTurn" : view.kind === "git" && view.source === "branch";
    store.recordChanges([{ op: "setChangesView", threadId: address.threadId, view: reset ? null : view }]);
  }
  keptReviewNotes(address: Address): readonly ReviewNote[] {
    return this.reviewNotes?.key === addressKey(address) ? this.reviewNotes.notes : [];
  }
  keepReviewNotes(address: Address, notes: readonly ReviewNote[]) {
    const key = addressKey(address);
    if (notes.some((note) => note.text.trim())) this.reviewNotes = { key, notes };
    else if (this.reviewNotes?.key === key) this.reviewNotes = notes.length ? { key, notes } : undefined;
  }
  appendReviewComment(address: Address, comment: string) {
    if (!this.state.selected || addressKey(this.state.selected) !== addressKey(address))
      throw new Error("Open the reviewed conversation before adding its comments.");
    const key = addressKey(address);
    const draft = this.drafts.get(key);
    this.drafts.update({ text: `${draft?.text ? `${draft.text}\n\n` : ""}${comment}` }, key);
  }
  pinConversation(address: Address, name: string) {
    this.sidebar.pin(address, name);
    if (this.drawerPreferences.snapshot.isPinnedFolded) this.drawerPreferences.setPinnedFolded(false);
  }
  get selectedConversationRowState() {
    return this.state.selected
      ? this.sidebar.rowState(this.state.selected, this.selectedConversation, Math.floor(Date.now() / 1000))
      : undefined;
  }
  unpinConversation(address: Address) {
    this.sidebar.record(address, [{ op: "unpin", threadId: address.threadId }]);
  }
  muteConversation(address: Address) {
    this.sidebar.record(address, [{ op: "mute", threadId: address.threadId }]);
  }
  unmuteConversation(address: Address) {
    this.sidebar.record(address, [{ op: "unmute", threadId: address.threadId }]);
  }
  markConversationRead(address: Address) {
    this.sidebar.record(address, [
      {
        op: "markRead",
        threadId: address.threadId,
        through:
          this.hosts.get(address).threads.find((header) => header.id === address.threadId)
            ?.lastTurnCompletedAt ?? 0,
      },
    ]);
  }
  publishSeenCompletion() {
    const conversation = this.selectedConversation;
    if (conversation?.status !== "ready") return;
    const completedAt = conversation.header.lastTurnCompletedAt;
    if (completedAt === null) return;
    const key = addressKey(conversation.address);
    if (this.seenCompletion?.key === key && this.seenCompletion.completedAt >= completedAt) return;
    const previous = this.seenCompletion;
    this.seenCompletion = { key, completedAt };
    try {
      this.sidebar.record(conversation.address, [
        { op: "markRead", threadId: conversation.address.threadId, through: completedAt },
      ]);
    } catch (error) {
      this.seenCompletion = previous;
      throw error;
    }
  }
  markConversationUnread(address: Address) {
    this.sidebar.record(address, [{ op: "markUnread", threadId: address.threadId }]);
  }
  settleConversation(address: Address) {
    if (this.sessions.get(address)?.snapshot.activeTurnId)
      throw new Error("A running conversation cannot be settled");
    return this.settleConversations([address]);
  }
  settleConversations(addresses: readonly Address[]) {
    if (addresses.some((address) => this.sessions.get(address)?.snapshot.activeTurnId))
      throw new Error("A running conversation cannot be settled");
    return this.sidebar.settleConversations(addresses);
  }
  unsettleConversation(address: Address) {
    this.sidebar.settle(address, false);
  }
  markAllRead() {
    const through = Math.floor(Date.now() / 1000);
    const failures: string[] = [];
    for (const host of this.hosts.allContexts.values()) {
      try {
        this.sidebar.record(host.target, [{ op: "markAllRead", through }]);
      } catch (error) {
        failures.push(`${host.host.name}: ${failure(error)}`);
      }
    }
    if (failures.length) this.report(new Error(failures.join("\n")));
  }
  discardDraft(key: string) {
    const draft = this.drafts.get(key);
    if (!key.startsWith("new:") || !draft) return drawerUndo(0, () => {});
    if (this.dispatcher.protectedDraftKeys().has(key))
      throw new Error("This draft has a pending submission and cannot be discarded");
    const previous = this.drafts.snapshot;
    this.drafts.remove(key);
    try {
      this.drafts.persist(true);
    } catch (error) {
      this.drafts.restoreSnapshot(previous);
      throw error;
    }
    this.uploads.removeDraft(key);
    const wasShown = this.draftKey === key;
    if (wasShown) this.newConversation();
    else this.publish();
    return drawerUndo(1, () => {
      if (this.drafts.get(key)) throw new Error("A draft already occupies this saved location");
      if (this.drafts.snapshot.size >= maximumDraftCount)
        throw new Error("Discard another draft before restoring this one");
      const previous = this.drafts.snapshot;
      this.drafts.restoreSnapshot(new Map([...previous, [key, draft]]));
      try {
        this.drafts.persist(true);
      } catch (error) {
        this.drafts.restoreSnapshot(previous);
        throw error;
      }
      this.publish();
      if (wasShown) void this.selectDraft(key).catch((error) => this.report(error));
    });
  }
  async renameConversation(address: Address, name: string) {
    const marks = this.sidebar.marks(address).marks;
    if (!marks) throw new Error("Refresh conversation marks before renaming");
    if (marks.schemaVersion < 5) {
      if (!isPinned(marks, address.threadId)) throw new Error("Renaming requires a pinned conversation");
      this.sidebar.pin(address, name);
      return;
    }
    const trimmed = name.trim();
    if (!trimmed) throw new Error("Enter a conversation name");
    const host = this.hosts.get(address);
    await host.rpc.call(
      "thread/name/set",
      { threadId: address.threadId, name: trimmed },
      { signal: host.controller.signal },
    );
  }
  async regenerateTitle(address = this.state.selected) {
    if (!address) return;
    const host = this.hosts.get(address);
    const priorName = host.threads.find((thread) => thread.id === address.threadId)?.name;
    const result = object(
      await host.rpc.call(
        "conversation/title/regenerate",
        { threadId: address.threadId },
        { timeout: 150000, signal: host.controller.signal },
      ),
    );
    if (!this.hosts.present(host)) return;
    if (
      typeof result.name === "string" &&
      host.threads.find((thread) => thread.id === address.threadId)?.name === priorName
    )
      this.event(host.target, {
        method: "thread/name/updated",
        params: { threadId: address.threadId, threadName: result.name },
      });
  }
  get contextWindowUsage() {
    const conversation = this.selectedConversation;
    if (!conversation || conversation.usage) return contextWindowUsage(conversation?.usage);
    if (conversation.status !== "ready" || conversation.newer !== null || conversation.activeTurnId !== null)
      return undefined;
    const newest = conversation.rows.findLast((row) => row.entry.turnId !== undefined && !row.delivery)?.entry
      .turnId;
    return contextWindowUsage(this.tokenUsage.restored(addressKey(conversation.address), newest));
  }
  get accountUsage() {
    const usage = this.accountUsageStore.snapshot(Math.floor(Date.now() / 1000), this.state.selectedTarget);
    const names = this.preferences.get("accounts.names-by-group.v1") ?? {};
    const key = JSON.stringify(names);
    if (this.namedUsage?.usage !== usage || this.namedUsage.key !== key)
      this.namedUsage = { usage, key, value: namedAccountUsage(usage, names) };
    return this.namedUsage.value;
  }
  renameCodexAccount(groupId: string, name: string) {
    const names = { ...(this.preferences.get("accounts.names-by-group.v1") ?? {}) };
    const trimmed = name.trim();
    if (trimmed) names[groupId] = trimmed;
    else delete names[groupId];
    this.preferences.set("accounts.names-by-group.v1", names);
  }
  codexAccountDefaultName(groupId: string) {
    const account = this.accountUsageStore
      .snapshot(Math.floor(Date.now() / 1000), this.state.selectedTarget)
      .codex.accounts.find((entry) => entry.id === groupId);
    return account?.title;
  }
  codexAccountNickname(groupId: string) {
    return this.preferences.get("accounts.names-by-group.v1")?.[groupId];
  }
  private syncAccountUsageForeground() {
    if (typeof document === "undefined" || this.disposed) return;
    if (document.visibilityState === "visible" && this.hosts.snapshot.length)
      this.accountUsageStore.startForeground();
    else this.accountUsageStore.stopForeground();
  }
  refreshAccountUsage(provider: Provider | "all", interactive = true) {
    return this.accountUsageStore.refresh(provider, interactive);
  }
  selectAccountRoute(selection: RouterSelection) {
    return this.accountUsageStore.select(selection);
  }
  conversationProviders(address: Address) {
    if (address.enrollment) return undefined;
    const host = this.hosts.snapshot.find(
      (host) => host.host.id === address.hostId && !host.target.enrollment,
    );
    return host && this.accountUsageStore.conversationProviders(host);
  }
  refreshConversationProviders() {
    return this.accountUsageStore.refreshConversationProviders();
  }
  accountRouteName(route: string, provider: "claude" | "codex") {
    return this.accountUsageStore.accountRouteName(route, provider);
  }
  hostProviderChoices(hostId: string) {
    const host = this.hosts.snapshot.find((host) => host.host.id === hostId && !host.target.enrollment);
    return host && this.accountUsageStore.conversationProviders(host);
  }
  routeBudgets(hostId: string) {
    return editableRouteBudgets(this.hostProviderChoices(hostId));
  }
  setGeminiRoute(hostId: string, route: string) {
    return this.accountUsageStore.setGeminiRoute(hostId, route);
  }
  setMonthlyBudget(hostId: string, route: string, limit: number) {
    return this.accountUsageStore.setMonthlyBudget(hostId, route, limit);
  }
  setConversationProvider(address: Address, route: string | null) {
    if (address.enrollment) throw new Error("This provider is unavailable for the conversation.");
    return this.accountUsageStore.setConversationProvider(address.hostId, address.threadId, route);
  }
  async refreshGeminiQuota(hostId?: string) {
    const hosts = this.hosts.snapshot.filter(
      (host) => host.antigravity?.enabled && (hostId === undefined || host.host.id === hostId),
    );
    const results = await Promise.allSettled(hosts.map((host) => this.hosts.refreshAntigravityQuota(host)));
    this.publish();
    const failed = results.find((result) => result.status === "rejected");
    if (failed) throw failed.reason;
  }
  private reconcileDirectories() {
    for (const [id, entry] of this.directoryOwners)
      if (!this.hosts.present(entry.host)) {
        entry.directories.dispose();
        this.directoryOwners.delete(id);
        if (this.picker?.hostId === id) this.closeDirectoryPicker();
      }
  }
  hostDirectories(hostId = this.state.selectedHostId) {
    if (!hostId) throw new Error("Choose a host first");
    this.reconcileDirectories();
    let entry = this.directoryOwners.get(hostId);
    if (!entry) {
      const host = this.hosts.get(hostId);
      entry = {
        host,
        directories: new HostDirectories(hostId, host.rpc, this.storage, () => this.publish()),
      };
      this.directoryOwners.set(hostId, entry);
    }
    return entry.directories;
  }
  openDirectoryPicker(hostId = this.state.selectedHostId) {
    this.closeDirectoryPicker();
    const directories = this.hostDirectories(hostId);
    this.picker = new DirectoryPickerModel(
      directories,
      hostId === this.state.selectedHostId ? this.draft.cwd : undefined,
      () => this.publish(),
    );
    void directories.syncFavorites();
    void this.picker.loadInitialChildren();
    this.publish();
    return this.picker;
  }
  closeDirectoryPicker() {
    if (!this.picker) return;
    this.picker.dispose();
    this.picker = undefined;
    this.publish();
  }
  async chooseDirectory(path: string) {
    const picker = this.picker;
    if (!picker) throw new Error("Open the directory picker first");
    let selected: string;
    try {
      selected = await picker.selectDirectory(path);
    } catch (error) {
      if (this.picker !== picker || this.disposed) return;
      throw error;
    }
    if (this.picker !== picker || this.disposed) return;
    if (this.state.selectedHostId !== picker.hostId) this.selectHost(picker.hostId);
    this.selectWorkingDirectory(selected);
    this.closeDirectoryPicker();
    this.publish();
  }
  removeNotSent(address: Address, itemId: string) {
    const session = this.sessions.get(address);
    const row = session?.snapshot.rows.find((row) => row.entry.item.id === itemId);
    if (!session || row?.delivery !== "failed")
      throw new Error("Only a message that was not sent can be removed");
    session.removeSubmission(itemId);
    this.publish();
  }
  canRestoreSteer(address: Address, clientId: string) {
    const receipt = this.dispatcher.pendingReceipts.get(clientId);
    return receipt?.steer && sameBinding(receipt.address, address);
  }
  restoreSteer(address: Address, clientId: string) {
    this.dispatcher.restoreSteer(address, clientId);
  }
  dismissAlert(id: string) {
    this.alerts.dismiss(id);
  }
  async openAlert(id: string) {
    const alert = this.alerts.current;
    if (alert?.id !== id) return;
    this.alerts.dismiss(id);
    await this.selectConversation(alert.address);
  }
  private isOpenConversation(address: Address) {
    return this.state.selected !== undefined && addressKey(this.state.selected) === addressKey(address);
  }
  private silencesAlert(host: HostState, address: Address) {
    if (this.isOpenConversation(address)) return true;
    const header = host.threads.find((thread) => thread.id === address.threadId);
    return (
      (header !== undefined && isDelegatedAgent(header)) ||
      this.sidebar.isMuted(host.target, address.threadId)
    );
  }
  private alertQuestions(host: HostState, threadId: string, records: readonly QuestionRecord[]) {
    const address = conversationAddress(host.target, threadId);
    if (this.silencesAlert(host, address)) return;
    for (const record of records)
      this.alerts.present(`question:${record.itemId}`, {
        address,
        outcome: "question",
        title: `${providerNames[threadProvider(host, threadId)]} has a question`,
        body: record.questions[0]?.title ?? "",
      });
  }
  private async lastReplyPreview(host: HostState, threadId: string) {
    const page = object(
      await host.rpc.call(
        "thread/items/list",
        { threadId, sortDirection: "desc", limit: 10 },
        { signal: AbortSignal.any([host.controller.signal, AbortSignal.timeout(3000)]) },
      ),
    );
    const reply = array(page.data, 100)
      .map((value) => entry(value).item)
      .find((item) => item.type === "agentMessage");
    const text = reply?.type === "agentMessage" ? reply.text.replace(/\s+/g, " ").trim() : "";
    return text.length > 240 ? `${text.slice(0, 239)}…` : text;
  }
  private async alertCompletion(host: HostState, params: Record<string, unknown>) {
    const threadId = identifier(params.threadId);
    const turn = object(params.turn);
    const status = string(turn.status);
    if (status !== "completed" && status !== "failed" && status !== "interrupted") return;
    const event = `turn:${identifier(turn.id)}`;
    const address = conversationAddress(host.target, threadId);
    if (!this.alerts.admits(event, address) || this.silencesAlert(host, address)) return;
    const label = providerNames[threadProvider(host, threadId)];
    const preview = await this.lastReplyPreview(host, threadId).catch(() => undefined);
    const body = preview || (status === "completed" ? "Task finished." : `Turn ended: ${status}`);
    if (this.disposed || !this.hosts.present(host) || this.silencesAlert(host, address)) return;
    this.alerts.present(event, {
      address,
      outcome: status === "completed" ? "success" : "failure",
      title: `${label} ${status === "completed" ? "finished" : "ended"}`,
      body,
    });
  }
  event(target: ExecutionTarget, notification: Frame) {
    this.hosts.notifyFeatures(target, notification);
    try {
      if (!notification.method) return;
      const params = object(notification.params ?? {});
      const host = this.hosts.get(target);
      if (notification.method === "turn/completed")
        void this.alertCompletion(host, params).catch((error) => this.report(error));
      if (notification.method === "conversation/marks/changed") {
        this.sidebar.marks(target).receive(params);
        return;
      }
      if (notification.method === "visual/state/changed") {
        this.visualPages.changed(target, params);
        return;
      }
      if (notification.method === "directory/favorites/changed") {
        this.hostDirectories(target.hostId).receiveFavorites(params);
        return;
      }
      if (notification.method === "conversation/questions/changed")
        this.sidebar.changedQuestions(host, params);
      if (notification.method === "daemon/ready") {
        this.hosts.applyReady(host, params);
        this.settings.providerHealthChanged();
        this.uploads.wake(target.hostId);
        this.publish();
        return;
      }
      if (notification.method === "gateway/warning") {
        if (typeof params.message === "string" && params.message.trim()) {
          this.gatewayWarnings.delete(target.hostId);
          this.gatewayWarnings.set(target.hostId, params.message);
          for (const oldest of this.gatewayWarnings.keys()) {
            if (this.gatewayWarnings.size <= 24) break;
            this.gatewayWarnings.delete(oldest);
          }
          this.publish();
        }
        return;
      }
      if (notification.method === "gateway/providerHealth") {
        this.hosts.applyProviderHealth(host, params);
        this.settings.providerHealthChanged();
        this.publish();
        return;
      }
      if (notification.method === "antigravity/status/changed") {
        this.hosts.applyAntigravityStatus(host, params);
        this.publish();
        return;
      }
      if (notification.method === "preferences/changed") {
        this.preferences.receive(preferenceDocument(params));
        return;
      }
      if (typeof params.threadId === "string") {
        const address = conversationAddress(target, params.threadId);
        this.dispatcher.observe(address, notification.method, params);
        if (notification.method === "thread/tokenUsage/updated" && typeof params.turnId === "string")
          this.tokenUsage.record(addressKey(address), params.turnId, threadTokenUsage(params.tokenUsage));
      }
      this.sessions.ingest(target, notification);
    } catch (error) {
      this.report(error);
    }
  }
  dispose() {
    this.filePreviews.dispose();
    this.uploads.dispose();
    this.disposed = true;
    this.lifecycle.abort();
    this.preferences.dispose();
    this.sidebar.dispose();
    this.search.dispose();
    this.closeDirectoryPicker();
    for (const entry of this.directoryOwners.values()) entry.directories.dispose();
    this.directoryOwners.clear();
    clearTimeout(this.timer);
    clearTimeout(this.geminiResetTimer);
    this.drafts.flush();
    this.tokenUsage.flush();
    this.hosts.dispose();
    this.sessions.dispose();
    this.listeners.clear();
  }
}
