import { providerForThread } from "../protocol/agent-provider";
import { array, identifier, object, string } from "../protocol/boundary";

export type RouterRoute = string;
export type ClaudeChoice =
  | Readonly<{ kind: "automatic" }>
  | Readonly<{ kind: "account"; id: string }>
  | Readonly<{ kind: "route"; route: RouterRoute }>;
export type RouterSelection =
  | Readonly<{ provider: "claude"; choice: ClaudeChoice }>
  | Readonly<{ provider: "codex"; route: RouterRoute }>;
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
  route?: RouterRoute;
  claudeRouteId?: RouterRoute;
  codexRoute?: RouterRoute;
  codexRouteId?: RouterRoute;
  claudeRouteOptions?: readonly RouterRoute[];
  codexRouteOptions?: readonly RouterRoute[];
  copilot?: CopilotAccount;
}>;
export type ConversationProviderChoices = Readonly<{
  routes: Readonly<Record<string, RouterRoute>>;
  claude: readonly RouterRoute[];
  codex: readonly RouterRoute[];
}>;

const titles: Record<string, string> = {
  subscription: "Automatic",
  chatgpt: "ChatGPT",
  copilot: "Copilot",
  openrouter: "OpenRouter",
  anthropic: "Anthropic",
};
export const routeTitle = (route: RouterRoute) =>
  titles[route] ??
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
  if (selection.provider === "codex") return `${routeTitle(selection.route)} unavailable.`;
  return selection.choice.kind === "route"
    ? `${routeTitle(selection.choice.route)} unavailable.`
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

export function copilotMenuTitle(copilot: CopilotAccount) {
  return copilot.budget?.remainingUsd === undefined
    ? "Copilot"
    : `Copilot · ${formatDollars(copilot.budget.remainingUsd)} left`;
}
export const copilotNotice = (copilot: CopilotAccount) =>
  copilot.error ?? (copilot.budget ? undefined : "Budget unavailable");

export function conversationProviderChoices(value: unknown): ConversationProviderChoices {
  const choices = object(value);
  const routes = object(choices.routes);
  return {
    routes: Object.fromEntries(
      Object.entries(routes).map(([threadId, route]) => [threadId, identifier(route)]),
    ),
    claude: routeList(choices.claude) ?? [],
    codex: routeList(choices.codex) ?? [],
  };
}
export function conversationRouteOptions(choices: ConversationProviderChoices, threadId: string) {
  const provider = providerForThread(threadId);
  return provider === "claude" ? choices.claude : provider === "codex" ? choices.codex : [];
}
export function offersConversationRoute(
  choices: ConversationProviderChoices,
  threadId: string,
  modelProvider: string | undefined,
) {
  if (choices.routes[threadId] !== undefined) return true;
  const native = providerForThread(threadId) === "claude" ? "claude" : "openai";
  return (
    (modelProvider === undefined || modelProvider === native) &&
    conversationRouteOptions(choices, threadId).length > 0
  );
}
