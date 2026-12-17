import { conversationAddress } from "../../execution-context";
import { identifier, object, string } from "../../protocol/boundary";
import type { AutomationExecution } from "../automations/automation-editor-fields";
import { AutomationsPanel } from "../automations/automations-panel";
import { ReadStatus, useRead } from "../remote-operations";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

export function automationHostInfo(value: unknown) {
  const info = object(value);
  const homeDirectory = string(info.homeDirectory);
  if (!homeDirectory.startsWith("/") || homeDirectory.length > 4096 || /\p{Cc}/u.test(homeDirectory))
    throw new Error("The gateway reported an invalid home directory");
  return {
    hostname: identifier(info.hostname),
    authority: info.automationsAuthority == null ? undefined : identifier(info.automationsAuthority),
    homeDirectory,
  };
}
export function automationOwner<T extends { info: ReturnType<typeof automationHostInfo> }>(hosts: T[]) {
  const authorities = new Set(hosts.map(({ info }) => info.authority).filter(Boolean));
  const owners = hosts.filter(({ info }) => info.authority === info.hostname);
  if (authorities.size > 1 || owners.length > 1)
    throw new Error("The configured gateways disagree about the automations owner");
  return owners[0];
}
export async function discoverAutomationOwner<H, T extends { info: ReturnType<typeof automationHostInfo> }>(
  hosts: readonly H[],
  read: (host: H) => Promise<T>,
) {
  const results = await Promise.allSettled(hosts.map(read));
  const reports = results.flatMap((result) => (result.status === "fulfilled" ? [result.value] : []));
  const rejected = results.find((result) => result.status === "rejected");
  if (!reports.length && rejected) throw rejected.reason;
  return { owner: automationOwner(reports), reports };
}
export function automationExecutionHost<T extends { url: string; hostname: string }>(
  name: string,
  hosts: T[],
) {
  if (name === "auto") return undefined;
  const address = (url: string) => {
    try {
      return new URL(url).hostname;
    } catch {
      return undefined;
    }
  };
  const exact = hosts.filter((host) => address(host.url) === name);
  const matches = exact.length ? exact : hosts.filter((host) => host.hostname === name);
  return matches.length === 1 ? matches[0] : undefined;
}
export function AutomationsSettings({ close }: { close(): void }) {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts } = useSnapshot();
  const owner = useRead(
    `automations-owner:${hosts.map((state) => `${state.host.id}:${state.status}`).join(",")}`,
    async (signal) => {
      if (hosts.length > 32) throw new Error("Too many gateways for automations discovery");
      return discoverAutomationOwner(hosts, async (host) => {
        const transport = workspace.featureTransport(host.target);
        const info = automationHostInfo(await transport.request("host/info", {}, { signal, timeout: 15000 }));
        return { transport, info, hostId: host.host.id };
      });
    },
  );
  if (owner.loading || owner.error) return <ReadStatus {...owner} />;
  if (!owner.value?.owner)
    return (
      <p className="subtle">
        Automations are unavailable. Configure an automations owner on a connected gateway.
      </p>
    );
  const reports = owner.value.reports;
  const ownerTarget = { hostId: owner.value.owner.hostId };
  const candidates = hosts.flatMap((state) => {
    const hostname = reports.find((report) => report.hostId === state.host.id)?.info.hostname;
    return hostname ? [{ state, url: state.host.url, hostname }] : [];
  });
  const execution: AutomationExecution = {
    hostnames: candidates.map((candidate) => candidate.hostname),
    available: (name) => automationExecutionHost(name, candidates) !== undefined,
    models(name, provider) {
      const choices = automationExecutionHost(name, candidates)?.state.choices;
      return choices?.status === "ready"
        ? choices.value.filter(
            (choice) => choice.provider === provider && (provider !== "claude" || !choice.modelProvider),
          )
        : [];
    },
    async resolveChat(name, threadId) {
      const match = automationExecutionHost(name, candidates);
      const header = match && (await workspace.resolveSwitchHeader({ ...match.state.target, threadId }));
      if (!header) throw new Error(`${name} can't share this chat's model with automations`);
      return header;
    },
    cachedChat(name, threadId) {
      const match = automationExecutionHost(name, candidates);
      return match && workspace.cachedSwitchHeader({ ...match.state.target, threadId });
    },
    record(rules) {
      workspace.recordAutomations(
        ownerTarget,
        rules.flatMap(({ chat, ...rule }) => {
          const match = chat && automationExecutionHost(chat.gatewayHost, candidates);
          return chat && match
            ? [{ ...rule, chat, address: conversationAddress(match.state.target, chat.threadId) }]
            : [];
        }),
      );
    },
    followed: (ids) => workspace.automationsFollowed(ids),
    conversation(name, threadId) {
      const match = automationExecutionHost(name, candidates);
      return (
        match &&
        (() =>
          run(async () => {
            await workspace.selectConversation({ ...match.state.target, threadId });
            close();
          }))
      );
    },
  };
  return (
    <AutomationsPanel
      transport={owner.value.owner.transport}
      defaults={owner.value.owner.info}
      execution={execution}
    />
  );
}
