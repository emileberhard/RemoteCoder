import type { Provider } from "./boundary";

export const antigravityModelPrefix = "antigravity/";

export function providerForThread(threadId: string): Provider {
  if (threadId.startsWith("claude_")) return "claude";
  if (threadId.startsWith("antigravity_")) return "antigravity";
  return "codex";
}

export const providerNames: Record<Provider, string> = {
  codex: "Codex",
  claude: "Claude",
  antigravity: "Gemini",
};

type ProviderTraits = {
  replaysFromGatewayHistory: boolean;
  forksAtTurnBoundaries: boolean;
  asksAsyncQuestions: boolean;
  speedTiers: boolean;
};

const traits: Record<Provider, ProviderTraits> = {
  codex: {
    replaysFromGatewayHistory: false,
    forksAtTurnBoundaries: true,
    asksAsyncQuestions: true,
    speedTiers: true,
  },
  claude: {
    replaysFromGatewayHistory: true,
    forksAtTurnBoundaries: true,
    asksAsyncQuestions: false,
    speedTiers: true,
  },
  antigravity: {
    replaysFromGatewayHistory: true,
    forksAtTurnBoundaries: false,
    asksAsyncQuestions: false,
    speedTiers: false,
  },
};

export function providerTraits(provider: Provider): ProviderTraits {
  return traits[provider];
}
