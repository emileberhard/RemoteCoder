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
  forksConversations: boolean;
  compactsOnRequest: boolean;
  tracksChanges: boolean;
  regeneratesTitles: boolean;
  asksAsyncQuestions: boolean;
  managesAgents: boolean;
  speedTiers: boolean;
};

const traits: Record<Provider, ProviderTraits> = {
  codex: {
    replaysFromGatewayHistory: false,
    forksConversations: true,
    compactsOnRequest: true,
    tracksChanges: true,
    regeneratesTitles: true,
    asksAsyncQuestions: true,
    managesAgents: true,
    speedTiers: true,
  },
  claude: {
    replaysFromGatewayHistory: true,
    forksConversations: true,
    compactsOnRequest: true,
    tracksChanges: true,
    regeneratesTitles: true,
    asksAsyncQuestions: false,
    managesAgents: true,
    speedTiers: true,
  },
  antigravity: {
    replaysFromGatewayHistory: true,
    forksConversations: false,
    compactsOnRequest: false,
    tracksChanges: false,
    regeneratesTitles: false,
    asksAsyncQuestions: false,
    managesAgents: false,
    speedTiers: false,
  },
};

export function providerTraits(provider: Provider): ProviderTraits {
  return traits[provider];
}
