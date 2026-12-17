import {
  type AccountCatalog,
  accountCatalog,
  type CodexChoice,
  type ExecutionTarget,
  sameBinding,
} from "../execution-context";
import { api, BridgeHttpError } from "../gateway";
import { array, identifier, object, type Provider, string } from "../protocol/boundary";
import { type AccountResets, parseResets } from "./account-resets";
import type { HostState } from "./host-services";
import { failure, type Load } from "./load-state";
import {
  activeCodexRoute,
  type ClaudeChoice,
  type ConversationProviderChoices,
  type ConversationRouteChange,
  type CopilotAccount,
  claudeChoice,
  conversationProviderChoices,
  conversationRouteOptions,
  conversationRouteSelection,
  copilotNotice,
  editableRouteBudgets,
  formatDollars,
  preferenceBody,
  preserveConversationRouterChoices,
  type RouterRoutes,
  type RouterSelection,
  routerRoutes,
  sameChoice,
  selectableClaudeRoutes,
  selectableCodexRoutes,
} from "./router-routes";
import { type UsageWindow, usageWindows } from "./usage-window";

export type UsageRow = Readonly<{
  id: string;
  title: string;
  kind: "fiveHour" | "weekly" | "other";
  model?: string;
  remainingPercent: number;
  stale: boolean;
  resetsAt?: number;
  runOutWarning?: Readonly<{ leadSeconds: number; severity: number }>;
  valueText?: string;
}>;
export type UsageAccount = Readonly<{
  id: string;
  title: string;
  plan?: string;
  targets: readonly ExecutionTarget[];
  rows: readonly UsageRow[];
  notice?: string;
  availability?: string;
  availableAt?: number;
  shared?: boolean;
  credential?: "ready" | "rejected";
  observedAt?: number;
  cyberVerified?: boolean;
  resets?: AccountResets;
  redeemable?: boolean;
}>;
export type ProviderUsage = Readonly<{
  provider: Provider;
  accounts: readonly UsageAccount[];
  account?: UsageAccount;
  automatic?: string;
  weekly?: UsageRow;
  fiveHour?: UsageRow;
  innerRing?: UsageRow;
  loading: boolean;
  status: "unread" | "loading" | "ready" | "failed";
  error?: string;
}>;
export type AccountUsageSnapshot = Readonly<{
  codex: ProviderUsage;
  claude: ProviderUsage &
    Readonly<{
      preference?: string | null;
      models?: readonly ClaudeModelAutomaticChoice[];
      choice?: ClaudeChoice;
      claudeRoutes: readonly string[];
      codexRoutes: readonly string[];
      codexRoute?: string;
      copilot?: Readonly<{ account: CopilotAccount; rows: readonly UsageRow[]; notice?: string }>;
      selecting: boolean;
      canSelect: boolean;
    }>;
}>;
export function lastKnown(reason: string, observedAt?: number) {
  return observedAt === undefined
    ? reason
    : `${reason} · Last checked ${new Date(observedAt * 1000).toLocaleString()}`;
}
type Sample = {
  usageError?: string;
  windows: UsageWindow[];
  observedAt?: number;
  plan?: string;
  resets?: AccountResets;
};
export type CodexUsageSample = Sample & { choice: CodexChoice; stale: boolean };
export type ClaudeUsageSample = Sample & {
  id: string;
  label: string;
  shared: boolean;
  credential: "ready" | "rejected";
  availability: string;
  availableAt?: number;
  models?: string[];
  cyberVerified: boolean;
};
export type ClaudeModelAutomaticChoice = Readonly<{
  model: string;
  automatic?: string;
  availableAt?: number;
}>;
export type ClaudeUsageDirectory = {
  accounts: ClaudeUsageSample[];
  codexAccounts: ClaudeUsageSample[];
  codexInventoryError?: string;
  codexAutomatic?: string;
  automatic: string;
  preference: string | null;
  models?: ClaudeModelAutomaticChoice[];
  routes: RouterRoutes;
};
type HostRead = {
  managedCodex?: boolean;
  host: HostState;
  controller: AbortController;
  accounts: CodexUsageSample[];
  catalog?: AccountCatalog;
  loading: boolean;
  error?: string;
  task?: Promise<void>;
  foreground?: object;
};
type Request = (path: string, init?: RequestInit) => Promise<unknown>;

function optionalNumber(value: unknown): number | undefined {
  if (value == null) return undefined;
  if (typeof value !== "number" || !Number.isFinite(value)) throw new Error("Invalid account usage number");
  return value;
}
function flag(value: unknown): boolean {
  if (typeof value !== "boolean") throw new Error("Invalid account usage flag");
  return value;
}
function optionalText(value: unknown): string | undefined {
  return value == null ? undefined : string(value);
}

function accountUsageDirectory(
  hostId: string,
  value: unknown,
): { catalog: AccountCatalog; accounts: CodexUsageSample[]; managedCodex: boolean } {
  const catalog = accountCatalog(hostId, value);
  const records = array(object(value).accounts, 128).map(object);
  const accounts = catalog.choices.map((choice) => {
    const account = records.find((account) =>
      choice.isDefault
        ? account.id === "default-codex"
        : String(account.id).toLowerCase() === choice.target.enrollment?.accountId,
    );
    if (!account) throw new Error("Account usage has no exact enrollment");
    return {
      choice,
      windows: usageWindows(account.windows),
      observedAt: optionalNumber(account.observedAt),
      stale: flag(account.stale),
      usageError: optionalText(account.error),
      plan: optionalText(account.plan),
      resets: parseResets(account.resets),
    };
  });
  return { catalog, accounts, managedCodex: flag(object(value).managedCodex ?? false) };
}
export function parseCodexUsageDirectory(hostId: string, value: unknown): CodexUsageSample[] {
  return accountUsageDirectory(hostId, value).accounts;
}
export function parseClaudeUsageDirectory(value: unknown): ClaudeUsageDirectory {
  const directory = object(value);
  const seen = new Set<string>();
  function subscriptions(input: unknown, seen: Set<string>, provider: "codex" | "claude") {
    return array(input, 128).map((value): ClaudeUsageSample => {
      const account = object(value);
      const id = identifier(account.id);
      const credential = string(account.credential);
      const availability = string(account.availability);
      if (
        seen.has(id) ||
        !(
          provider === "codex" ? ["ready", "rejected", "invalid", "expired"] : ["ready", "rejected"]
        ).includes(credential) ||
        !["available", "cooling", "exhausted", "rejected", "unavailable"].includes(availability)
      )
        throw new Error(`Invalid ${provider} account usage`);
      seen.add(id);
      return {
        id,
        label: string(account.label),
        plan: string(account.plan),
        shared: flag(account.shared),
        usageError: optionalText(account.usageError),
        credential: credential === "ready" ? "ready" : "rejected",
        availability,
        availableAt: optionalNumber(account.availableAt),
        observedAt: optionalNumber(account.observedAt),
        windows: usageWindows(account.windows),
        models: account.models == null ? undefined : array(account.models).map((model) => string(model)),
        cyberVerified: flag(account.cyberVerified ?? false),
        resets: parseResets(account.resets),
      };
    });
  }
  const accounts = subscriptions(directory.accounts, seen, "claude");
  const codexAccounts = subscriptions(directory.codexAccounts ?? [], new Set(), "codex");
  const codexAutomatic = directory.codexAutomatic == null ? undefined : string(directory.codexAutomatic);
  if (codexAutomatic !== undefined && !codexAccounts.some((account) => account.id === codexAutomatic))
    throw new Error("Codex routing refers to an unavailable account");
  const automatic = identifier(directory.automatic);
  const preference = directory.preference == null ? null : identifier(directory.preference);
  if (!seen.has(automatic) || (preference !== null && !seen.has(preference)))
    throw new Error("Claude routing refers to an unavailable account");
  const models = directory.models == null ? undefined : modelAutomaticChoices(directory.models, seen);
  return {
    accounts,
    codexAccounts,
    codexInventoryError: optionalText(directory.codexInventoryError),
    codexAutomatic,
    automatic,
    preference,
    models,
    routes: routerRoutes(directory),
  };
}
function offers(directory: ClaudeUsageDirectory, selection: RouterSelection) {
  if (selection.provider === "codex")
    return selectableCodexRoutes(directory.routes).includes(selection.route);
  const { choice } = selection;
  if (choice.kind === "automatic") return true;
  if (choice.kind === "account") return directory.accounts.some((account) => account.id === choice.id);
  return selectableClaudeRoutes(directory.routes).includes(choice.route);
}
function confirms(directory: ClaudeUsageDirectory, selection: RouterSelection) {
  return selection.provider === "codex"
    ? activeCodexRoute(directory.routes) === selection.route
    : sameChoice(claudeChoice(directory.routes, directory.preference), selection.choice);
}
export function namedAccountUsage(
  usage: AccountUsageSnapshot,
  names: Readonly<Record<string, string>>,
): AccountUsageSnapshot {
  const named = (account: UsageAccount): UsageAccount => {
    const title = names[account.id];
    return title ? { ...account, title } : account;
  };
  if (!usage.codex.accounts.some((account) => names[account.id])) return usage;
  return {
    ...usage,
    codex: {
      ...usage.codex,
      accounts: usage.codex.accounts.map(named),
      account: usage.codex.account && named(usage.codex.account),
    },
  };
}
export function copilotUsageRows(copilot: CopilotAccount, stale: boolean): UsageRow[] {
  const budget = copilot.budget;
  if (budget?.spentUsd === undefined || budget.remainingUsd === undefined) return [];
  const used = budget.limitUsd > 0 ? Math.min(100, (budget.spentUsd / budget.limitUsd) * 100) : 100;
  return [
    {
      id: "copilot-monthly",
      title: "Monthly",
      kind: "other",
      remainingPercent: Math.round(100 - used),
      stale,
      resetsAt: budget.resetsAt,
      valueText: `${formatDollars(budget.remainingUsd)} left`,
    },
  ];
}
function modelAutomaticChoices(value: unknown, accounts: ReadonlySet<string>): ClaudeModelAutomaticChoice[] {
  const seen = new Set<string>();
  return array(value, 32).map((value) => {
    const choice = object(value);
    const model = string(choice.model);
    const automatic = choice.automatic == null ? undefined : identifier(choice.automatic);
    const availableAt = optionalNumber(choice.availableAt);
    if (
      !model ||
      seen.has(model) ||
      (automatic !== undefined && (!accounts.has(automatic) || availableAt !== undefined))
    )
      throw new Error("Invalid Claude model routing");
    seen.add(model);
    return { model, automatic, availableAt };
  });
}
export function claudeFamilyTitle(model: string): string {
  return model.charAt(0).toUpperCase() + model.slice(1);
}
export function claudeAutomaticMarks(
  usage: Pick<AccountUsageSnapshot["claude"], "automatic" | "models">,
  accountId: string,
): string[] {
  const choices = usage.models ?? [];
  if (!choices.some((choice) => choice.automatic !== usage.automatic))
    return accountId === usage.automatic ? ["Automatic"] : [];
  return [
    ...(accountId === usage.automatic ? ["Others"] : []),
    ...choices
      .filter((choice) => choice.automatic === accountId)
      .map((choice) => choice.model)
      .sort()
      .map(claudeFamilyTitle),
  ];
}
export function usageRows(
  sample: Sample,
  isStale: (window: UsageWindow) => boolean,
  now: number,
): UsageRow[] {
  return sample.windows.map((window) => {
    const kind: UsageRow["kind"] =
      window.model !== undefined
        ? "other"
        : window.durationMinutes === 300
          ? "fiveHour"
          : window.durationMinutes === 10080
            ? "weekly"
            : "other";
    let runOutWarning: UsageRow["runOutWarning"];
    if (
      kind === "fiveHour" &&
      window.durationMinutes !== undefined &&
      window.durationMinutes > 0 &&
      window.resetsAt !== undefined &&
      sample.observedAt !== undefined &&
      now < window.resetsAt
    ) {
      const remaining = 100 - window.usedPercent;
      const elapsed = sample.observedAt - (window.resetsAt - window.durationMinutes * 60);
      if (remaining < 60 && elapsed > 0) {
        const leadSeconds =
          window.resetsAt - (sample.observedAt + (remaining * elapsed) / window.usedPercent);
        if (leadSeconds > 0) runOutWarning = { leadSeconds, severity: Math.min(1, leadSeconds / 7200) };
      }
    }
    return {
      id: window.id,
      title: kind === "fiveHour" ? "5-hour" : kind === "weekly" ? "Weekly" : window.label,
      kind,
      model: window.model,
      remainingPercent: Math.round(100 - window.usedPercent),
      stale: isStale(window),
      resetsAt: window.resetsAt,
      runOutWarning,
    };
  });
}
export function presentation(
  provider: Provider,
  accounts: UsageAccount[],
  account: UsageAccount | undefined,
  status: ProviderUsage["status"],
  error?: string,
): ProviderUsage {
  const weekly = account?.rows.find((row) => row.kind === "weekly");
  const fiveHour = account?.rows.find((row) => row.kind === "fiveHour");
  return {
    provider,
    accounts,
    account,
    weekly,
    fiveHour,
    innerRing: fiveHour?.runOutWarning ? fiveHour : undefined,
    loading: status === "loading",
    status,
    error,
  };
}
const stateTitles = {
  ready: "Ready",
  authenticationRequired: "Sign-in required",
  identityMismatch: "Account identity changed",
  unavailable: "Unavailable",
  disabled: "Disabled",
  unknown: "Unknown",
};

export class AccountUsageStore {
  private readonly hosts = new Map<HostState, HostRead>();
  private claude?: ClaudeUsageDirectory;
  private claudeHost?: HostState;
  private claudeError?: string;
  private claudeOperation?: {
    controller: AbortController;
    task: Promise<void>;
    selecting: boolean;
    foreground?: object;
  };
  private disposed = false;
  private readonly providers = new Map<HostState, ConversationProviderChoices>();
  private readonly providerReads = new Map<HostState, object>();
  private readonly providerWrites = new Set<HostState>();
  private foreground?: { timer?: ReturnType<typeof setTimeout> };
  private presentationCache?: { now: number; target: string; value: AccountUsageSnapshot };
  constructor(
    private readonly getHosts: () => readonly HostState[],
    private readonly published: () => void,
    private readonly request: Request = api,
  ) {}

  private publish() {
    this.presentationCache = undefined;
    this.published();
  }
  reconcile() {
    if (this.disposed) return;
    this.presentationCache = undefined;
    const active = this.getHosts().filter(
      (host) => !host.target.enrollment && !host.controller.signal.aborted,
    );
    const changed = active.length !== this.hosts.size || active.some((host) => !this.hosts.has(host));
    if (changed) {
      this.claudeOperation?.controller.abort();
      this.claudeOperation = undefined;
    }
    for (const host of this.hosts.keys())
      if (!active.includes(host)) {
        this.hosts.get(host)?.controller.abort();
        this.hosts.delete(host);
        this.providers.delete(host);
        this.providerReads.delete(host);
      }
    for (const host of active)
      if (!this.hosts.has(host))
        this.hosts.set(host, { host, controller: new AbortController(), accounts: [], loading: false });
    if (this.claudeHost && !this.hosts.has(this.claudeHost)) {
      this.claudeHost = undefined;
      this.claude = undefined;
      this.claudeError = undefined;
      this.claudeOperation?.controller.abort();
      this.claudeOperation = undefined;
    }
    if (!active.length) {
      this.claude = undefined;
      this.claudeError = undefined;
    }
  }
  private present(host: HostState) {
    return (
      !this.disposed &&
      !host.controller.signal.aborted &&
      this.getHosts().includes(host) &&
      this.hosts.has(host)
    );
  }
  private http(host: HostState, path: string, controller?: AbortController, init?: RequestInit) {
    return this.request(`/api/hosts/${encodeURIComponent(host.host.id)}/${path}`, {
      ...init,
      signal: controller
        ? AbortSignal.any([controller.signal, host.controller.signal])
        : host.controller.signal,
    });
  }
  selectedClaudeFamilies(): readonly string[] | undefined {
    const preference = this.claude?.preference;
    return preference
      ? this.claude?.accounts.find((account) => account.id === preference)?.models
      : undefined;
  }

  snapshot(now: number, selectedTarget: ExecutionTarget | undefined): AccountUsageSnapshot {
    const target = JSON.stringify(selectedTarget);
    if (this.presentationCache?.now === now && this.presentationCache.target === target)
      return this.presentationCache.value;
    const managed = new Set<string>();
    const groups = new Map<string, { sample: CodexUsageSample; members: CodexUsageSample[] }>();
    for (const state of this.hosts.values())
      for (const sample of state.accounts) {
        const id = sample.choice.groupId ?? `codex:${JSON.stringify(sample.choice.target)}`;
        if (state.managedCodex && sample.choice.isDefault && sample.choice.identity?.workspace)
          managed.add(id);
        const group = groups.get(id);
        const effective: CodexUsageSample = state.error
          ? {
              ...sample,
              usageError: state.error,
              stale: true,
              choice: {
                ...sample.choice,
                usable: false,
                state: sample.choice.state === "ready" ? "unavailable" : sample.choice.state,
              },
            }
          : sample;
        if (!group) groups.set(id, { sample: effective, members: [sample] });
        else {
          group.members.push(sample);
          const rank = (value: CodexUsageSample) => Number(value.choice.usable) * 2 + Number(!value.stale);
          if (
            rank(effective) > rank(group.sample) ||
            (rank(effective) === rank(group.sample) &&
              (effective.observedAt ?? -Infinity) > (group.sample.observedAt ?? -Infinity))
          )
            group.sample = effective;
        }
      }
    const routerAccount = (sample: ClaudeUsageSample): UsageAccount => {
      const isStale = (observedAt: number | undefined) =>
        Boolean(this.claudeError || sample.usageError) ||
        sample.credential !== "ready" ||
        observedAt === undefined ||
        now - observedAt > 900;
      const stale = isStale(sample.observedAt);
      return {
        id: sample.id,
        title: sample.label,
        plan: sample.plan,
        shared: sample.shared,
        credential: sample.credential,
        observedAt: sample.observedAt,
        targets: [],
        rows: usageRows(sample, (window) => isStale(window.observedAt ?? sample.observedAt), now),
        availability: sample.availability,
        availableAt: sample.availableAt,
        cyberVerified: sample.cyberVerified,
        resets: sample.resets,
        redeemable: true,
        notice:
          this.claudeError || sample.usageError
            ? lastKnown(this.claudeError || sample.usageError || "Usage refresh failed", sample.observedAt)
            : sample.credential === "rejected"
              ? "Credential rejected"
              : !sample.windows.length
                ? "Usage unavailable"
                : stale
                  ? lastKnown("Last known usage", sample.observedAt)
                  : undefined,
      };
    };
    const codexAutomatic = this.claude?.codexAutomatic;
    let codexAccount: UsageAccount | undefined;
    let automaticCodexAccount: UsageAccount | undefined;
    const codexAccounts = [...groups].map(([id, group]): UsageAccount => {
      const sample = group.sample;
      const routed = managed.has(id);
      const subscription = routed
        ? this.claude?.codexAccounts.find((a) => a.id === sample.choice.identity?.workspace)
        : undefined;
      const stale = sample.stale || sample.choice.state !== "ready" || routed;
      const reason = routed
        ? (this.claudeError ?? this.claude?.codexInventoryError ?? (this.claude && "Usage unavailable"))
        : sample.usageError;
      const account = {
        ...(subscription
          ? routerAccount(subscription)
          : {
              plan: sample.plan,
              rows: usageRows(sample, () => stale, now),
              resets: sample.resets,
              notice: stale
                ? lastKnown(
                    reason ??
                      (sample.choice.state !== "ready"
                        ? stateTitles[sample.choice.state]
                        : "Last known usage"),
                    sample.observedAt,
                  )
                : undefined,
            }),
        id,
        title: sample.choice.identity?.email ?? sample.choice.label,
        targets: group.members.map((member) => member.choice.target),
        redeemable:
          sample.choice.isDefault &&
          sample.choice.usable &&
          (!routed ||
            (subscription?.credential === "ready" && !subscription.usageError && !this.claudeError)),
      };
      if (selectedTarget && account.targets.some((target) => sameBinding(target, selectedTarget)))
        codexAccount = account;
      if (codexAutomatic !== undefined && sample.choice.identity?.workspace === codexAutomatic)
        automaticCodexAccount = account;
      return account;
    });
    const codexHosts = [...this.hosts.values()];
    const codexErrors = codexHosts
      .filter(
        (state) =>
          state.error &&
          !state.accounts.some(
            ({ choice }) =>
              choice.isDefault && choice.groupId && groups.get(choice.groupId)?.sample.stale === false,
          ),
      )
      .map((state) => `${state.host.host.name}: ${state.error}`);
    if (this.claude?.codexInventoryError) codexErrors.push(this.claude.codexInventoryError);
    const codexStatus =
      codexHosts.some((state) => state.loading) ||
      (this.claudeOperation &&
        !this.claudeOperation.selecting &&
        (managed.size || this.claude?.codexAccounts.length))
        ? "loading"
        : codexErrors.length
          ? "failed"
          : !codexHosts.length || codexHosts.some((state) => state.catalog === undefined)
            ? "unread"
            : "ready";
    const claudeAccounts = (this.claude?.accounts ?? []).map(routerAccount);
    const hosted = new Set([...groups.values()].map(({ sample }) => sample.choice.identity?.workspace));
    for (const sample of this.claude?.codexAccounts ?? []) {
      if (hosted.has(sample.id)) continue;
      const account = { ...routerAccount(sample), redeemable: false };
      if (sample.id === codexAutomatic) automaticCodexAccount = account;
      codexAccounts.push(account);
    }
    const value: AccountUsageSnapshot = {
      codex: {
        ...presentation(
          "codex",
          codexAccounts,
          automaticCodexAccount ?? codexAccount,
          codexStatus,
          codexErrors.length ? codexErrors.join("\n") : undefined,
        ),
        automatic: automaticCodexAccount?.id,
      },
      claude: {
        ...presentation(
          "claude",
          claudeAccounts,
          claudeAccounts.find(
            (account) => account.id === (this.claude?.preference ?? this.claude?.automatic),
          ),
          this.claudeOperation && !this.claudeOperation.selecting
            ? "loading"
            : this.claudeError
              ? "failed"
              : this.claude
                ? "ready"
                : "unread",
          this.claudeError,
        ),
        automatic: this.claude?.automatic,
        preference: this.claude?.preference,
        models: this.claude?.models,
        choice: this.claude && claudeChoice(this.claude.routes, this.claude.preference),
        claudeRoutes: this.claude ? selectableClaudeRoutes(this.claude.routes) : [],
        codexRoutes: this.claude ? selectableCodexRoutes(this.claude.routes) : [],
        codexRoute: this.claude && activeCodexRoute(this.claude.routes),
        copilot: this.claude?.routes.copilot && {
          account: this.claude.routes.copilot,
          rows: copilotUsageRows(
            this.claude.routes.copilot,
            Boolean(this.claudeError || this.claude.routes.copilot.error),
          ),
          notice: this.claudeError ?? copilotNotice(this.claude.routes.copilot),
        },
        selecting: Boolean(this.claudeOperation?.selecting),
        canSelect: Boolean(this.claudeHost && !this.claudeOperation?.selecting),
      },
    };
    this.presentationCache = { now, target, value };
    return value;
  }
  readCatalog(hostId: string): Load<AccountCatalog> {
    const state = [...this.hosts.values()].find((state) => state.host.host.id === hostId);
    if (!state) return { status: "unread" };
    if (state.loading) return { status: "loading" };
    if (state.error) return { status: "failed", error: state.error };
    return state.catalog ? { status: "ready", value: state.catalog } : { status: "unread" };
  }
  async refreshHost(hostId: string): Promise<void> {
    if (this.disposed) return;
    this.reconcile();
    const state = [...this.hosts.values()].find((state) => state.host.host.id === hostId);
    if (state) await this.refreshCodex(state);
  }
  refresh(provider: Provider | "all", interactive = true): Promise<void> {
    return this.refreshProvider(provider, interactive);
  }
  private async refreshProvider(
    provider: Provider | "all",
    interactive: boolean,
    foreground?: object,
  ): Promise<void> {
    if (this.disposed || (foreground && this.foreground !== foreground)) return;
    this.reconcile();
    if (provider === "claude") return this.refreshRouter("claude", interactive, foreground);
    const hosts = this.refreshHosts(interactive, foreground);
    if (provider === "all") {
      const scope =
        this.hasManagedCodex() || [...this.hosts.values()].some((state) => !state.catalog) ? "all" : "claude";
      await Promise.all([hosts, this.refreshRouter(scope, interactive, foreground)]);
      return;
    }
    if (!interactive || !this.hasManagedCodex()) await hosts;
    if (interactive && this.hasManagedCodex() && !this.disposed)
      await this.refreshRouter("codex", true, foreground);
    await hosts;
  }
  private hasManagedCodex() {
    return (
      Boolean(this.claude?.codexAccounts.length) ||
      [...this.hosts.values()].some((state) => state.managedCodex)
    );
  }
  private acceptRouter(value: ClaudeUsageDirectory) {
    const usageError = value.codexInventoryError;
    if (usageError && this.claude) {
      value.codexAccounts = this.claude.codexAccounts.map((row) => ({
        ...row,
        usageError,
        resets: undefined,
      }));
      value.codexAutomatic = this.claude.codexAutomatic;
    }
    this.claude = value;
  }
  private async refreshRouter(
    scope: "all" | "codex" | "claude",
    interactive: boolean,
    foreground?: object,
  ): Promise<void> {
    while (this.claudeOperation) {
      const previous = this.claudeOperation;
      await previous.task;
      if (this.disposed || (foreground && this.foreground !== foreground)) return;
      if (!interactive && !previous.controller.signal.aborted) return;
    }
    return this.runClaude(
      false,
      async (controller) => {
        const failures: string[] = [];
        let succeeded = false;
        const rank = (host: HostState) =>
          Number(host.status === "connected") * 2 + Number(host === this.claudeHost);
        const hosts = [...this.hosts.keys()].sort((a, b) => rank(b) - rank(a));
        for (const host of hosts) {
          if (controller.signal.aborted) return;
          try {
            const value = parseClaudeUsageDirectory(
              await this.http(
                host,
                interactive ? "claude/accounts/refresh" : "claude/accounts",
                controller,
                interactive
                  ? { method: "POST", body: scope === "claude" ? "{}" : JSON.stringify({ scope }) }
                  : undefined,
              ),
            );
            if (controller.signal.aborted || !this.present(host)) return;
            this.acceptRouter(value);
            this.claudeHost = host;
            succeeded = true;
            break;
          } catch (error) {
            if (controller.signal.aborted) return;
            if (this.present(host)) failures.push(`${host.host.name}: ${failure(error)}`);
          }
        }
        this.claudeError = succeeded
          ? undefined
          : failures.join("\n") || "No gateway is available for Claude accounts.";
        if (!succeeded) this.claudeHost = undefined;
      },
      foreground,
    );
  }
  private async refreshHosts(interactive: boolean, foreground?: object) {
    const groups = new Map<string, HostRead[]>();
    for (const state of this.hosts.values()) {
      if (interactive && state.managedCodex) continue;
      const id =
        (interactive && state.accounts.find((a) => a.choice.isDefault)?.choice.groupId) || state.host.host.id;
      const group = groups.get(id) ?? [];
      if (state.host.status === "connected") group.unshift(state);
      else group.push(state);
      groups.set(id, group);
    }
    const candidates = [...groups.values()];
    for (let offset = 0; offset < candidates.length; offset += 3) {
      await Promise.all(
        candidates.slice(offset, offset + 3).map(async (group) => {
          for (const state of group) {
            if (foreground && this.foreground !== foreground) return;
            await this.refreshCodex(state, foreground, interactive);
            if (!state.error && state.accounts.some((a) => !a.stale)) break;
          }
        }),
      );
    }
  }
  private async refreshCodex(state: HostRead, foreground?: object, interactive = false): Promise<void> {
    if (!this.present(state.host)) return;
    if (state.task) {
      const controller = state.controller;
      await state.task;
      if (!this.present(state.host) || (foreground && this.foreground !== foreground)) return;
      if (state.task) return state.task;
      if (!interactive && !controller.signal.aborted) return;
    }
    const controller = state.controller;
    const current = () =>
      this.present(state.host) && !controller.signal.aborted && state.controller === controller;
    state.loading = true;
    state.foreground = foreground;
    const task = (async () => {
      try {
        const directory = accountUsageDirectory(
          state.host.host.id,
          await this.http(
            state.host,
            interactive ? "accounts?fresh=true" : "accounts?refresh=true&wait=refresh",
            controller,
          ),
        );
        if (!current()) return;
        state.managedCodex = directory.managedCodex;
        state.accounts = directory.accounts;
        state.catalog = directory.catalog;
        state.error = undefined;
      } catch (error) {
        if (current()) state.error = failure(error);
      } finally {
        if (current()) {
          state.loading = false;
          state.task = undefined;
          state.foreground = undefined;
          this.publish();
        }
      }
    })();
    state.task = task;
    this.publish();
    return task;
  }
  private runClaude(
    selecting: boolean,
    action: (controller: AbortController) => Promise<void>,
    foreground?: object,
  ) {
    const controller = new AbortController();
    const operation = { controller, task: Promise.resolve(), selecting, foreground };
    this.claudeOperation = operation;
    operation.task = action(controller).finally(() => {
      if (this.claudeOperation !== operation) return;
      this.claudeOperation = undefined;
      if (!this.disposed) this.publish();
    });
    this.publish();
    return operation.task;
  }
  async select(selection: RouterSelection): Promise<void> {
    if (this.disposed) return;
    this.reconcile();
    if (this.claudeOperation?.selecting) throw new Error("An account selection is already in progress.");
    const automatic = selection.provider === "claude" && selection.choice.kind === "automatic";
    if (this.claude ? !offers(this.claude, selection) : !automatic)
      throw new Error(this.selectionUnavailable(selection));
    this.claudeOperation?.controller.abort();
    return this.runClaude(true, async (controller) => {
      const hosts = [...this.hosts.keys()].sort(
        (a, b) => Number(b === this.claudeHost) - Number(a === this.claudeHost),
      );
      const failures: string[] = [];
      for (const host of hosts) {
        try {
          const available = parseClaudeUsageDirectory(await this.http(host, "claude/accounts", controller));
          if (controller.signal.aborted || !this.present(host)) return;
          this.acceptRouter(available);
          this.claudeHost = host;
          if (!offers(available, selection)) {
            failures.push(`${host.host.name}: ${this.selectionUnavailable(selection)}`);
            continue;
          }
        } catch (error) {
          if (controller.signal.aborted) return;
          failures.push(`${host.host.name}: ${failure(error)}`);
          continue;
        }
        try {
          const response = parseClaudeUsageDirectory(
            await this.http(
              host,
              selection.provider === "codex" ? "codex/route" : "claude/accounts/preference",
              controller,
              {
                method: "PUT",
                body: JSON.stringify(
                  selection.provider === "codex"
                    ? { route: selection.route }
                    : preferenceBody(selection.choice),
                ),
              },
            ),
          );
          if (controller.signal.aborted || !this.present(host)) return;
          if (!confirms(response, selection))
            throw new Error("The gateway did not confirm the account selection.");
          this.acceptRouter(response);
          this.claudeError = undefined;
        } catch (error) {
          if (controller.signal.aborted) return;
          const selectionError = failure(error);
          for (const candidate of [host, ...hosts.filter((candidate) => candidate !== host)]) {
            try {
              const confirmed = parseClaudeUsageDirectory(
                await this.http(candidate, "claude/accounts", controller),
              );
              if (controller.signal.aborted || !this.present(candidate)) return;
              this.acceptRouter(confirmed);
              this.claudeHost = candidate;
              this.claudeError = confirms(confirmed, selection) ? undefined : selectionError;
              return;
            } catch (readError) {
              if (controller.signal.aborted) return;
              failures.push(`${candidate.host.name}: ${failure(readError)}`);
            }
          }
          this.claudeHost = undefined;
          this.claudeError = [selectionError, ...failures].join("\n");
        }
        return;
      }
      this.claudeHost = undefined;
      this.claudeError = failures.join("\n") || "No gateway is available for account selection.";
    });
  }
  conversationProviders(host: HostState): ConversationProviderChoices | undefined {
    return this.providers.get(host);
  }
  async refreshConversationProviders(): Promise<void> {
    if (this.disposed) return;
    this.reconcile();
    let changed = false;
    await Promise.all(
      [...this.hosts.keys()]
        .filter((host) => !this.providerWrites.has(host))
        .map(async (host) => {
          const read = {};
          this.providerReads.set(host, read);
          try {
            const wire = await this.http(host, "conversation/provider").catch((error: unknown) => {
              if (error instanceof BridgeHttpError) return error.body;
              throw error;
            });
            const choices = conversationProviderChoices(wire);
            if (
              choices.error !== undefined &&
              !choices.antigravity.some((route) => route.id === "subscription")
            )
              return;
            if (this.providerReads.get(host) !== read || !this.present(host)) return;
            const previous = this.providers.get(host);
            const snapshot = preserveConversationRouterChoices(choices, previous);
            if (JSON.stringify(previous) === JSON.stringify(snapshot)) return;
            this.providers.set(host, snapshot);
            changed = true;
          } catch {}
        }),
    );
    if (changed) this.publish();
  }
  async setConversationProvider(hostId: string, threadId: string, route: string | null): Promise<void> {
    const host = [...this.hosts.keys()].find((host) => host.host.id === hostId);
    const current = host && this.providers.get(host);
    if (
      !host ||
      !current ||
      (route !== null && !conversationRouteOptions(current, threadId).some((option) => option.id === route))
    )
      throw new Error("This provider is unavailable for the conversation.");
    if (this.providerWrites.has(host))
      throw new Error("A provider selection is already in progress on this gateway.");
    this.providerWrites.add(host);
    this.providerReads.delete(host);
    try {
      const change: ConversationRouteChange = { threadId, route };
      if (!this.present(host)) return;
      if (host.conversationRoutes) {
        const response = object(
          await host.rpc.call("conversation/settings/update", change, {
            timeout: 90000,
            signal: host.controller.signal,
          }),
        );
        if (!this.present(host)) return;
        if (response.route !== route) throw new Error("The gateway did not confirm the inference provider.");
        const routes = { ...current.routes, [threadId]: route };
        this.providers.set(host, { ...current, routes });
        this.publish();
      } else {
        const confirmed = conversationProviderChoices(
          await this.http(host, "conversation/provider", undefined, {
            method: "PUT",
            body: JSON.stringify(change),
          }),
        );
        if (!this.present(host)) return;
        this.providers.set(host, confirmed);
        this.publish();
        if (conversationRouteSelection(confirmed, threadId) !== route)
          throw new Error("The gateway did not confirm the inference provider.");
      }
    } finally {
      this.providerWrites.delete(host);
    }
  }
  async setGeminiRoute(hostId: string, route: string): Promise<void> {
    const host = [...this.hosts.keys()].find((host) => host.host.id === hostId);
    const current = host && this.providers.get(host);
    if (!host || !current?.antigravity.some((option) => option.id === route))
      throw new Error("This provider is unavailable on this gateway.");
    if (this.providerWrites.has(host))
      throw new Error("A provider selection is already in progress on this gateway.");
    this.providerWrites.add(host);
    this.providerReads.delete(host);
    try {
      await this.http(host, "antigravity/route", undefined, {
        method: "PUT",
        body: JSON.stringify({ route }),
      });
      if (!this.present(host)) return;
      this.providers.set(host, { ...current, geminiRoute: route });
      this.publish();
    } finally {
      this.providerWrites.delete(host);
    }
  }
  async setMonthlyBudget(hostId: string, route: string, limit: number) {
    const host = [...this.hosts.keys()].find((host) => host.host.id === hostId);
    if (
      !host ||
      !Number.isFinite(limit) ||
      limit <= 0 ||
      !editableRouteBudgets(this.providers.get(host)).some((option) => option.id === route)
    )
      throw new Error("This budget is unavailable.");
    await this.http(host, `accounts/budgets/${encodeURIComponent(route)}`, undefined, {
      method: "PUT",
      body: JSON.stringify({ limit_usd: limit }),
    });
    if (!this.present(host)) throw new DOMException("Host changed", "AbortError");
    await this.refreshConversationProviders();
    if (!this.present(host)) throw new DOMException("Host changed", "AbortError");
    const updated = editableRouteBudgets(this.providers.get(host)).find((option) => option.id === route);
    if (updated?.budget?.limitUsd !== limit)
      throw new Error("Saved the limit, but couldn't refresh the budget.");
  }
  accountRouteName(route: string, provider: "claude" | "codex"): string {
    const host = this.claudeHost;
    const directory = host && this.providers.get(host);
    return directory?.[provider].find((option) => option.id === route)?.name ?? route;
  }
  private selectionUnavailable(selection: RouterSelection): string {
    if (selection.provider === "codex")
      return `${this.accountRouteName(selection.route, "codex")} unavailable.`;
    return selection.choice.kind === "route"
      ? `${this.accountRouteName(selection.choice.route, "claude")} unavailable.`
      : "Claude account unavailable.";
  }
  startForeground() {
    if (this.disposed || this.foreground) return;
    const foreground: { timer?: ReturnType<typeof setTimeout> } = {};
    this.foreground = foreground;
    const refresh = async () => {
      await this.refreshProvider("all", false, foreground);
      if (this.foreground === foreground)
        foreground.timer = setTimeout(() => {
          void refresh();
        }, 120_000);
    };
    void refresh();
  }
  stopForeground() {
    const foreground = this.foreground;
    if (!foreground) return;
    this.foreground = undefined;
    clearTimeout(foreground.timer);
    for (const state of this.hosts.values()) {
      if (state.foreground !== foreground) continue;
      state.controller.abort();
      state.controller = new AbortController();
      state.task = undefined;
      state.foreground = undefined;
      state.loading = false;
    }
    if (this.claudeOperation?.foreground === foreground && !this.claudeOperation.selecting) {
      this.claudeOperation.controller.abort();
      this.claudeOperation = undefined;
    }
    this.publish();
  }
  dispose() {
    this.stopForeground();
    this.disposed = true;
    this.claudeOperation?.controller.abort();
    this.claudeOperation = undefined;
    for (const state of this.hosts.values()) state.controller.abort();
    this.hosts.clear();
  }
}
