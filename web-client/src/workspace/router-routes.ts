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
  claude: readonly RouteOption[];
  codex: readonly RouteOption[];
  antigravity: readonly RouteOption[];
  error?: string;
}>;
export type ConversationRouteChange = Readonly<{ threadId: string; route?: string | null }>;

const legacyTitles: Record<string, string> = {
  subscription: "Automatic",
  chatgpt: "ChatGPT",
  copilot: "Copilot",
  openrouter: "OpenRouter",
  anthropic: "Anthropic",
};
export const legacyRouteName = (route: string) =>
  legacyTitles[route] ??
  route
    .replaceAll("-", " ")
    .split(" ")
    .map((word) => word.charAt(0).toUpperCase() + word.slice(1).toLowerCase())
    .join(" ");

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

export function selectionUnavailable(selection: RouterSelection) {
  if (selection.provider === "codex") return `${legacyRouteName(selection.route)} unavailable.`;
  return selection.choice.kind === "route"
    ? `${legacyRouteName(selection.choice.route)} unavailable.`
    : "Claude account unavailable.";
}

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

function routeOptions(value: unknown, legacy: unknown) {
  if (value == null) return (routeList(legacy) ?? []).map((id) => ({ id, name: legacyRouteName(id) }));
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
  const dynamic = choices.route_options == null ? {} : object(choices.route_options);
  return {
    routes: Object.fromEntries(
      Object.entries(routes).map(([threadId, route]) => [
        threadId,
        route === null ? null : identifier(route),
      ]),
    ),
    claude: routeOptions(dynamic.claude, choices.claude),
    codex: routeOptions(dynamic.codex, choices.codex),
    antigravity: routeOptions(dynamic.gemini, undefined),
    error:
      typeof choices.error === "string"
        ? choices.error
        : choices.error == null
          ? undefined
          : typeof object(choices.error).message === "string"
            ? String(object(choices.error).message)
            : "Some inference routes are unavailable.",
  };
}
export function conversationRouteOptions(choices: ConversationProviderChoices, threadId: string) {
  return choices[providerForThread(threadId)];
}
export function conversationRouteName(choices: ConversationProviderChoices, threadId: string) {
  const route = choices.routes[threadId];
  return route
    ? (conversationRouteOptions(choices, threadId).find((option) => option.id === route)?.name ?? route)
    : undefined;
}
export function offersConversationRoute(
  choices: ConversationProviderChoices,
  threadId: string,
  modelProvider: string | undefined,
) {
  if (choices.routes[threadId] != null) return true;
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
export function decodeBudgetLimit(value: unknown) {
  return optionalNumber(object(object(value).budget).limit_usd, "route budget");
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
