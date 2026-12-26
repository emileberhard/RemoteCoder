import { useEffect, useEffectEvent } from "react";
import { targetKey } from "../../execution-context";
import { RpcError } from "../../gateway";
import type { Address } from "../../protocol/boundary";
import type { ClusterCoverage } from "../../workspace/cluster-coverage";
import type { Workspace } from "../../workspace/workspace";
import { failure, useRead } from "../remote-operations";
import { useWorkspace } from "../workspace-context";
import { type Agent, buildAgentRoster, mergeAgentRows, parseAgents } from "./agent-roster";

export type AgentRead = ReturnType<typeof useAgentRoster>;

function sources(workspace: Workspace, address: Address) {
  const hosts = workspace.agentRosterHosts;
  const parentHost = hosts.find((host) => host.hostId === address.hostId)?.gatewayId;
  return hosts.map((host) => {
    const local = host.hostId === address.hostId;
    const transport = local
      ? workspace.featureTransport(address)
      : parentHost && host.gatewayId && !address.enrollment
        ? workspace.featureTransport({ hostId: host.hostId })
        : undefined;
    return { host, transport, parentHost, local };
  });
}

export async function readAgentRoster(workspace: Workspace, address: Address, signal: AbortSignal) {
  const { threadId } = address;
  const transport = workspace.featureTransport(address);
  const pages = await Promise.all(
    sources(workspace, address).map(
      async ({ host, transport, parentHost, local }): Promise<ReturnType<typeof parseAgents>> => {
        if (!transport)
          return {
            agents: [],
            warnings: [],
            coverage: [{ ...host, state: host.state === "ok" ? "unknown" : host.state }],
          };
        const params = local ? { threadId } : { protocol: 1, parent: { hostId: parentHost, threadId } };
        try {
          const page = parseAgents(
            await transport.request("conversation/agents/list", params, { signal, timeout: 10000 }),
          );
          if (
            page.agents.some(
              (agent) =>
                agent.ownerThreadId !== threadId ||
                (!local &&
                  (agent.ownerHostId !== host.gatewayId ||
                    agent.parent?.hostId !== parentHost ||
                    agent.parent?.threadId !== threadId)),
            )
          )
            throw new Error("Unverified agent relationship");
          return page;
        } catch (error) {
          if (signal.aborted) throw error;
          const unsupported = error instanceof RpcError && error.code === -32601;
          if (local && !unsupported) throw error;
          const coverage: ClusterCoverage[] = [
            { ...host, state: unsupported ? "unsupported" : "unavailable" },
          ];
          return { agents: [], coverage, warnings: unsupported ? [] : [failure(error)] };
        }
      },
    ),
  );
  const rows: Agent[] = [];
  const warnings = new Set<string>();
  const coverage = new Map<string, ClusterCoverage>();
  for (const page of pages) {
    rows.push(...page.agents);
    for (const warning of page.warnings) warnings.add(warning);
    for (const member of page.coverage) coverage.set(member.hostId, member);
  }
  return {
    roster: buildAgentRoster(mergeAgentRows(rows)),
    coverage: [...coverage.values()],
    warnings: [...warnings],
    transport,
    threadId,
  };
}

export function useAgentRoster(address?: Address) {
  const workspace = useWorkspace();
  const supported = address && workspace.supports(address, "agents");
  const identity = JSON.stringify([
    address && targetKey(address),
    address?.threadId,
    supported,
    supported &&
      workspace.agentRosterHosts.map((host) => [
        host.hostId,
        host.gatewayId,
        host.gatewayId ? undefined : host.state,
      ]),
  ]);
  const read = useRead(identity, async (signal) => {
    if (address && supported) return readAgentRoster(workspace, address, signal);
  });
  const includesChild = useEffectEvent((id: string) => {
    const roster = read.value?.roster;
    return (
      roster?.active.some((agent) => agent.threadId === id) ||
      roster?.done.some((agent) => agent.threadId === id)
    );
  });
  const { refresh } = read;
  const { hostId, enrollment, threadId } = address ?? {};
  useEffect(() => {
    if (!hostId || !threadId || !supported) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const subscriptions = sources(workspace, { hostId, enrollment, threadId }).map(({ transport }) =>
      transport?.subscribe(({ method, params }) => {
        if (
          timer ||
          !method ||
          !["thread/status/changed", "turn/completed", "conversation/agents/changed"].includes(method)
        )
          return;
        if (!params || typeof params !== "object" || !("threadId" in params)) return;
        const id = params.threadId;
        if (id !== threadId && (typeof id !== "string" || !includesChild(id))) return;
        timer = setTimeout(() => {
          timer = undefined;
          refresh();
        }, 250);
      }),
    );
    return () => {
      for (const unsubscribe of subscriptions) unsubscribe?.();
      clearTimeout(timer);
    };
  }, [workspace, hostId, enrollment, threadId, supported, refresh]);
  return read;
}
