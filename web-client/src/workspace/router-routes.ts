import { providerForThread } from "../protocol/agent-provider";
import { array, identifier, object, type Provider, string } from "../protocol/boundary";

import { type UsageWindow, usageWindows } from "./usage-window";

export type ClaudeChoice =
  | Readonly<{ kind: "automatic" }>
  | Readonly<{ kind: "account"; id: string }>
  | Readonly<{ kind: "route"; route: string }>;
export type RouterSelection =
  | Readonly<{ provider: "claude"; choice: ClaudeChoice }>
  | Readonly<{ provider: "codex"; route: string }>;
export type CopilotBudget = Readonly<{
  limitUsd: number;
  spentUsd?: number;
  remainingUsd?: number;
  resetsAt?: number;
}>;
export type CopilotAccount = Readonly<{
  label: string;
  plan: string;
  availability: string;
  availableAt?: number;
  error?: string;
  budget?: CopilotBudget;
}>;
export type RouterRoutes = Readonly<{
  route?: string;
  claudeRouteId?: string;
  codexRoute?: string;
  codexRouteId?: string;
  claudeRouteOptions?: readonly string[];
  codexRouteOptions?: readonly string[];
  copilot?: CopilotAccount;
}>;
export type AntigravityCredits = Readonly<{ remainingCredits: number; observedAt: number }>;
export type RouteBudget = Readonly<{
  limitUsd: number;
  usedUsd?: number;
  resetsAt: string;
  editable: boolean;
}>;
export type RouteOption = Readonly<{
  id: string;
  name: string;
  budget?: RouteBudget;
  quota?: readonly UsageWindow[];
  credits?: AntigravityCredits;
}>;
export type ConversationProviderChoices = Readonly<{
  routes: Readonly<Record<string, string | null>>;
  routesAreComplete: boolean;
  claude: readonly RouteOption[];
  codex: readonly RouteOption[];
  antigravity: readonly RouteOption[];
  error?: string;
}>;
export type ConversationRouteChange = Readonly<{ threadId: string; route?: string | null }>;

const dollars = new Intl.NumberFormat(undefined, {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 0,
});
export const formatDollars = (value: number) => dollars.format(value);

function optionalNumber(value: unknown, name: string) {
  if (value == null) return undefined;
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) throw new Error(`Invalid ${name}`);
  return value;
}
const optionalRoute = (value: unknown) => (value == null ? undefined : identifier(value));
function routeList(value: unknown) {
  if (value == null) return undefined;
  const routes = array(value, 32).map(identifier);
  if (new Set(routes).size !== routes.length) throw new Error("Duplicate router routes");
  return routes;
}

function copilotAccount(value: unknown): CopilotAccount | undefined {
  if (value == null) return undefined;
  const account = object(value);
  const budget = account.budget == null ? undefined : object(account.budget);
  const limitUsd = budget && optionalNumber(budget.limitUsd, "Copilot budget");
  if (budget && limitUsd === undefined) throw new Error("Invalid Copilot budget");
  return {
    label: string(account.label),
    plan: string(account.plan),
    availability: string(account.availability),
    availableAt: optionalNumber(account.availableAt, "Copilot availability"),
    error: account.error == null ? undefined : string(account.error),
    budget:
      budget && limitUsd !== undefined
        ? {
            limitUsd,
            spentUsd: optionalNumber(budget.spentUsd, "Copilot budget"),
            remainingUsd: optionalNumber(budget.remainingUsd, "Copilot budget"),
            resetsAt: optionalNumber(budget.resetsAt, "Copilot budget"),
          }
        : undefined,
  };
}

export function routerRoutes(directory: Record<string, unknown>): RouterRoutes {
  return {
    route: optionalRoute(directory.route),
    claudeRouteId: optionalRoute(directory.claudeRouteId),
    codexRoute: optionalRoute(directory.codexRoute),
    codexRouteId: optionalRoute(directory.codexRouteId),
    claudeRouteOptions: routeList(directory.claudeRouteOptions),
    codexRouteOptions: routeList(directory.codexRouteOptions),
    copilot: copilotAccount(directory.copilot),
  };
}

export function claudeChoice(routes: RouterRoutes, preference: string | null): ClaudeChoice {
  const route = routes.claudeRouteId ?? routes.route;
  if (route && route !== "subscription") return { kind: "route", route };
  return preference === null ? { kind: "automatic" } : { kind: "account", id: preference };
}
export const activeCodexRoute = (routes: RouterRoutes) => routes.codexRouteId ?? routes.codexRoute;
export const selectableClaudeRoutes = (routes: RouterRoutes) =>
  (routes.claudeRouteOptions ?? (routes.copilot && routes.route ? ["copilot"] : [])).filter(
    (route) => route !== "subscription",
  );
export const selectableCodexRoutes = (routes: RouterRoutes) =>
  routes.codexRouteOptions ?? (routes.copilot && routes.codexRoute ? ["subscription", "copilot"] : []);

export const sameChoice = (left: ClaudeChoice, right: ClaudeChoice) =>
  left.kind === right.kind &&
  (left.kind !== "account" || left.id === (right as { id: string }).id) &&
  (left.kind !== "route" || left.route === (right as { route: string }).route);

export function preferenceBody(choice: ClaudeChoice) {
  switch (choice.kind) {
    case "automatic":
      return { account: null };
    case "account":
      return { account: choice.id };
    case "route":
      return choice.route === "copilot" ? { account: "copilot" } : { route: choice.route };
  }
}

export function copilotMenuTitle(copilot: CopilotAccount, name: string) {
  return copilot.budget?.remainingUsd === undefined
    ? name
    : `${name} · ${formatDollars(copilot.budget.remainingUsd)} left`;
}
export const copilotNotice = (copilot: CopilotAccount) =>
  copilot.error ?? (copilot.budget ? undefined : "Budget unavailable");

export function antigravityCredits(remaining: unknown, observedAt: unknown): AntigravityCredits {
  const count = optionalNumber(remaining, "AI credit balance");
  const observation = optionalNumber(observedAt, "AI credit observation");
  if (count === undefined || observation === undefined) throw new Error("Invalid Gemini credits");
  return { remainingCredits: count, observedAt: observation };
}

function routeOptions(value: unknown) {
  if (value == null) return [];
  return array(value, 32).map((value): RouteOption => {
    const route = object(value);
    const raw = route.budget == null ? undefined : object(route.budget);
    const limitUsd = raw && optionalNumber(raw.limit_usd, "route budget");
    if (raw && (limitUsd === undefined || typeof raw.editable !== "boolean"))
      throw new Error("Invalid route budget");
    const credits = route.credits == null ? undefined : object(route.credits);
    return {
      id: identifier(route.id),
      name: string(route.name),
      budget:
        raw && limitUsd !== undefined
          ? {
              limitUsd,
              usedUsd: optionalNumber(raw.used_usd, "route usage"),
              resetsAt: string(raw.resets_at),
              editable: raw.editable === true,
            }
          : undefined,
      quota: route.quota == null ? undefined : usageWindows(route.quota),
      credits: credits && antigravityCredits(credits.remaining_credits, credits.observed_at),
    };
  });
}
export function conversationProviderChoices(value: unknown): ConversationProviderChoices {
  const choices = object(value);
  const routes = object(choices.routes);
  const dynamic = object(choices.route_options);
  const failure = choices.error;
  const detail = failure == null || typeof failure === "string" ? undefined : object(failure);
  const error =
    typeof failure === "string"
      ? failure
      : detail
        ? String(detail.message ?? detail.code ?? "Some inference routes are unavailable.")
        : undefined;
  return {
    routes: Object.fromEntries(
      Object.entries(routes).map(([threadId, route]) => [
        threadId,
        route === null ? null : identifier(route),
      ]),
    ),
    routesAreComplete: error === undefined,
    claude: routeOptions(dynamic.claude),
    codex: routeOptions(dynamic.codex),
    antigravity: routeOptions(dynamic.gemini),
    error,
  };
}
export function preserveConversationRouterChoices(
  current: ConversationProviderChoices,
  previous: ConversationProviderChoices | undefined,
): ConversationProviderChoices {
  return current.error === undefined || !previous
    ? current
    : {
        ...current,
        routes: previous.routes,
        routesAreComplete: previous.routesAreComplete,
        claude: previous.claude,
        codex: previous.codex,
      };
}
export function conversationRouteSelection(
  choices: ConversationProviderChoices,
  threadId: string,
): string | null | undefined {
  return Object.hasOwn(choices.routes, threadId)
    ? choices.routes[threadId]
    : choices.routesAreComplete
      ? null
      : undefined;
}
export function conversationRouteOptions(choices: ConversationProviderChoices, threadId: string) {
  return choices[providerForThread(threadId)];
}
export function conversationRouteName(choices: ConversationProviderChoices, threadId: string) {
  const route = conversationRouteSelection(choices, threadId);
  return route
    ? (conversationRouteOptions(choices, threadId).find((option) => option.id === route)?.name ?? route)
    : undefined;
}
export function offersConversationRoute(
  choices: ConversationProviderChoices,
  threadId: string,
  modelProvider: string | undefined,
) {
  if (conversationRouteSelection(choices, threadId) != null) return true;
  const provider = providerForThread(threadId);
  const native: Record<Provider, readonly string[]> = {
    codex: ["openai"],
    claude: ["claude", "anthropic"],
    antigravity: ["antigravity"],
  };
  return (
    (modelProvider === undefined || native[provider].includes(modelProvider)) &&
    conversationRouteOptions(choices, threadId).length > 0
  );
}
export function editableRouteBudgets(choices: ConversationProviderChoices | undefined) {
  if (!choices) return [];
  const seen = new Set<string>();
  return [...choices.codex, ...choices.claude, ...choices.antigravity].filter((option) => {
    if (!option.budget?.editable || seen.has(option.id)) return false;
    seen.add(option.id);
    return true;
  });
}
const routeDollars = new Intl.NumberFormat(undefined, { style: "currency", currency: "USD" });
export function budgetUsage(budget: RouteBudget) {
  const used = budget.usedUsd === undefined ? "Unknown" : routeDollars.format(budget.usedUsd);
  return `${used} / ${routeDollars.format(budget.limitUsd)} used`;
}
export function budgetReset(budget: RouteBudget) {
  const reset = new Date(budget.resetsAt);
  return `Resets ${
    Number.isNaN(reset.valueOf())
      ? budget.resetsAt
      : reset.toLocaleString(undefined, {
          dateStyle: "medium",
          timeStyle: "short",
        })
  }`;
}
export const creditsLabel = (credits?: AntigravityCredits) =>
  `AI credits ${credits?.remainingCredits.toLocaleString() ?? "unknown"}`;
