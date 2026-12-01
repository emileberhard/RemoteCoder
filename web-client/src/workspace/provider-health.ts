import type { Provider } from "../protocol/boundary";

export type ProviderStatus =
  | { state: "ready" }
  | { state: "fallback"; route: string; reason: string }
  | { state: "unavailable"; reason: string };
export type ProviderHealth = ReadonlyMap<Provider, ProviderStatus>;

export const agentProviders: readonly Provider[] = ["codex", "claude", "antigravity"];

export function providerHealth(value: unknown): ProviderHealth | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const health = new Map<Provider, ProviderStatus>();
  for (const [key, raw] of Object.entries(value)) {
    const provider = agentProviders.find((candidate) => candidate === key);
    if (!provider || raw === null || typeof raw !== "object") continue;
    const entry = raw as Record<string, unknown>;
    const reason = typeof entry.reason === "string" ? entry.reason : undefined;
    if (entry.state === "ready") health.set(provider, { state: "ready" });
    else if (entry.state === "fallback" && reason && typeof entry.fallback === "string")
      health.set(provider, { state: "fallback", route: entry.fallback, reason });
    else if (entry.state === "unavailable" && reason) health.set(provider, { state: "unavailable", reason });
  }
  return health;
}

export const providerBroken = (status: ProviderStatus | undefined) =>
  status !== undefined && status.state !== "ready";
export const providerReason = (status: ProviderStatus | undefined) =>
  status && status.state !== "ready" ? status.reason : undefined;

export function workingProviders(health: ProviderHealth | undefined): Provider[] {
  return agentProviders.filter((provider) => health?.get(provider)?.state !== "unavailable");
}

export function modelImpaired(
  health: ProviderHealth | undefined,
  model: { provider: Provider; modelProvider?: string },
) {
  return model.modelProvider === undefined && providerBroken(health?.get(model.provider));
}

const displayName = (id: string) => id.charAt(0).toUpperCase() + id.slice(1);

export function providerWarning(
  health: ProviderHealth | undefined,
  model: { provider: Provider; modelProvider?: string },
  isNewChat: boolean,
) {
  if (!modelImpaired(health, model)) return undefined;
  const status = health?.get(model.provider);
  if (status?.state === "fallback" && isNewChat) return `New chats run on ${displayName(status.route)}`;
  return providerReason(status);
}

export function providerSwitchNotice(
  health: ProviderHealth | undefined,
  preferred: Provider,
  selected: Provider,
) {
  const status = health?.get(preferred);
  return preferred !== selected && status?.state === "unavailable" ? status.reason : undefined;
}

export const runsOnNotice = (modelProvider: string | undefined) =>
  modelProvider ? `Runs on ${displayName(modelProvider)}` : undefined;
