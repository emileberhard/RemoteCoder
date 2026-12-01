import { AlertTriangle, ChevronRight, CircleStop, PanelLeft, Users } from "lucide-react";
import { type RefObject, useState } from "react";
import { type Address, array, identifier, object, string } from "../../protocol/boundary";
import { type ClusterCoverage, parseCoverage } from "../../workspace/cluster-coverage";
import { ContextMenu, useContextMenu } from "../design-system/context-menu";
import { IconButton } from "../design-system/icon-button";
import { MenuItem } from "../design-system/menu";
import { age } from "../formatting";
import {
  boolean,
  type FeatureTransport,
  failure,
  MutationStatus,
  optionalNumber,
  optionalText,
  unique,
  useMutation,
} from "../remote-operations";
import { useRun, useWorkspace } from "../workspace-context";
import { AgentPlacementDialog } from "./agent-placement-dialog";
import { ClusterCoverageStrip } from "./cluster-coverage-strip";

const knownStates = new Set(["working", "waiting", "completed", "interrupted", "failed", "removed"]);
export type AgentState =
  | "working"
  | "waiting"
  | "completed"
  | "interrupted"
  | "failed"
  | "removed"
  | "unknown";

export function parseAgents(value: unknown) {
  const page = object(value);
  identifier(page.revision);
  return {
    warnings: array(page.warnings, 100).map((value) => string(value)),
    coverage: parseCoverage(page.coverage),
    agents: unique(
      array(page.agents, 512).map((value) => {
        const agent = object(value);
        const capabilities = object(agent.capabilities);
        const rawState = string(agent.state);
        return {
          id: identifier(agent.id),
          title: string(agent.title),
          provider: string(agent.provider),
          ownerThreadId: identifier(agent.ownerThreadId),
          threadId: optionalText(agent.threadId),
          parentId: optionalText(agent.parentId),
          model: optionalText(agent.model),
          executionId: optionalText(agent.executionId),
          accountId: optionalText(agent.accountId),
          state: (knownStates.has(rawState) ? rawState : "unknown") as AgentState,
          source: string(agent.source),
          lastActiveAt: optionalNumber(agent.lastActiveAt),
          capabilities: {
            inspect: boolean(capabilities.inspect),
            openConversation: boolean(capabilities.openConversation),
            message: boolean(capabilities.message),
            continueWork: boolean(capabilities.continueWork),
            stop: boolean(capabilities.stop),
            askParent: boolean(capabilities.askParent),
          },
        };
      }),
      (agent) => agent.id,
    ),
  };
}

export type Agent = ReturnType<typeof parseAgents>["agents"][number];
export type AgentRosterData = {
  active: Agent[];
  done: Agent[];
  count: number;
  activeCount: number;
  workingCount: number;
  isWorking: boolean;
};

const activeStates = new Set<AgentState>(["working", "waiting", "unknown"]);
const doneStates = new Set<AgentState>(["completed", "interrupted", "failed"]);

export function buildAgentRoster(agents: readonly Agent[]): AgentRosterData {
  const identities = new Set(agents.map((agent) => agent.id));
  const direct = agents
    .map((agent, index) => ({ agent, index }))
    .filter(({ agent }) => !agent.parentId || agent.parentId === agent.id || !identities.has(agent.parentId));
  direct.sort((left, right) => {
    const leftAt = left.agent.lastActiveAt ?? Number.NEGATIVE_INFINITY;
    const rightAt = right.agent.lastActiveAt ?? Number.NEGATIVE_INFINITY;
    return leftAt === rightAt ? left.index - right.index : rightAt - leftAt;
  });
  const ordered = direct.map((entry) => entry.agent);
  const active = ordered.filter((agent) => activeStates.has(agent.state));
  const done = ordered.filter((agent) => doneStates.has(agent.state));
  const workingCount = active.filter((agent) => agent.state === "working").length;
  return {
    active,
    done,
    count: active.length + done.length,
    activeCount: active.length,
    workingCount,
    isWorking: workingCount > 0,
  };
}

const identityTones = ["blue", "green", "purple", "pink", "teal", "indigo"] as const;
export type AgentIdentityTone = (typeof identityTones)[number];

export function agentIdentityTone(key: string): AgentIdentityTone {
  const bytes = new TextEncoder().encode(key);
  let hash = 0xcbf29ce484222325n;
  for (const byte of bytes) hash = ((hash ^ BigInt(byte)) * 0x100000001b3n) & 0xffffffffffffffffn;
  return identityTones[Number(hash % BigInt(identityTones.length))] ?? "blue";
}

export function agentStateLabel(state: AgentState): string {
  switch (state) {
    case "working":
      return "Working";
    case "waiting":
      return "Waiting";
    case "completed":
      return "Completed";
    case "interrupted":
      return "Stopped";
    case "failed":
      return "Failed";
    case "removed":
      return "Removed";
    case "unknown":
      return "Unknown";
  }
}

export function SubagentsPill({
  roster,
  popoverId,
  triggerRef,
  expanded,
}: {
  roster: AgentRosterData;
  popoverId: string;
  triggerRef: RefObject<HTMLButtonElement | null>;
  expanded: boolean;
}) {
  const baseLabel = roster.count === 1 ? "1 subagent" : `${roster.count} subagents`;
  const label = roster.isWorking ? `${baseLabel}, ${roster.activeCount} active` : baseLabel;
  return (
    <button
      ref={triggerRef}
      type="button"
      className={`status-pill ${expanded ? "expanded" : ""} ${roster.isWorking ? "working" : ""}`}
      popoverTarget={popoverId}
      aria-label={label}
      aria-expanded={expanded}
      aria-haspopup="dialog"
      data-testid="open-agents"
    >
      <Users size={14} aria-hidden="true" />
      <span className="status-pill-count">
        {roster.isWorking ? (
          <>
            <span className="status-pill-active">{roster.activeCount}</span>
            {roster.activeCount < roster.count && <span className="status-pill-total">/{roster.count}</span>}
          </>
        ) : (
          roster.count
        )}
      </span>
      {roster.isWorking && (
        <span className="thinking-dots status-pill-working" aria-hidden="true">
          <i />
          <i />
          <i />
        </span>
      )}
    </button>
  );
}

export function AgentRoster({
  roster,
  transport,
  threadId,
  warnings,
  coverage,
  error,
  onRefreshed,
  onClose,
}: {
  roster: AgentRosterData;
  transport: FeatureTransport;
  threadId: string;
  warnings: readonly string[];
  coverage: readonly ClusterCoverage[];
  error?: string;
  onRefreshed(): void;
  onClose(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const menu = useContextMenu<Address>();
  const [placement, setPlacement] = useState<Address>();
  const menuAgent = menu.subject;
  const [actionError, setActionError] = useState<string>();
  const choices = workspace.choices();
  const modelName = (modelId?: string) => {
    if (!modelId) return undefined;
    return choices.find((choice) => choice.id === modelId)?.name ?? modelId;
  };
  const notes = [
    ...new Set([actionError, error, ...warnings].filter((note): note is string => Boolean(note))),
  ];
  const renderSection = (title: string, agents: readonly Agent[]) => {
    if (!agents.length) return null;
    return (
      <div className="status-panel-group">
        <h3 className="status-panel-section">{title}</h3>
        {agents.map((agent) => (
          <AgentRosterRow
            key={agent.id}
            agent={agent}
            modelName={modelName(agent.model)}
            transport={transport}
            threadId={threadId}
            onError={setActionError}
            onRefreshed={onRefreshed}
            onClose={onClose}
            menuTrigger={
              agent.threadId ? menu.triggerProps({ ...transport.target, threadId: agent.threadId }) : {}
            }
          />
        ))}
      </div>
    );
  };
  return (
    <>
      <ClusterCoverageStrip coverage={coverage} />
      {renderSection("Active", roster.active)}
      {renderSection("Done", roster.done)}
      {notes.length > 0 && (
        <div className="roster-notes">
          {notes.map((note) => (
            <p key={note} className="roster-note">
              <AlertTriangle size={13} aria-hidden="true" />
              <span>{note}</span>
            </p>
          ))}
        </div>
      )}
      <ContextMenu surface={menu.surface}>
        {menuAgent && (
          <>
            <MenuItem
              icon={<PanelLeft size={16} />}
              onSelect={() =>
                run(async () => {
                  setActionError(undefined);
                  await workspace.moveAgent(menuAgent, null);
                  onRefreshed();
                })
              }
            >
              Move to Sidebar
            </MenuItem>
            <MenuItem icon={<Users size={16} />} onSelect={() => setPlacement(menuAgent)}>
              Move Under…
            </MenuItem>
          </>
        )}
      </ContextMenu>
      {placement && (
        <AgentPlacementDialog
          agent={placement}
          close={() => {
            setPlacement(undefined);
            onRefreshed();
          }}
        />
      )}
    </>
  );
}

function AgentRosterRow({
  agent,
  modelName,
  transport,
  threadId,
  onError,
  onRefreshed,
  onClose,
  menuTrigger,
}: {
  agent: Agent;
  modelName?: string;
  transport: FeatureTransport;
  threadId: string;
  onError(message?: string): void;
  onRefreshed(): void;
  onClose(): void;
  menuTrigger: object;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const mutation = useMutation(transport, `agent:${threadId}:${agent.id}`);
  const canOpen = Boolean(
    agent.capabilities.openConversation &&
      agent.threadId &&
      (!agent.accountId ||
        agent.accountId.toLowerCase() === transport.target.enrollment?.accountId.toLowerCase()),
  );
  const finishedAt = doneStates.has(agent.state) ? agent.lastActiveAt : undefined;
  const tone = agentIdentityTone(agent.threadId ?? agent.id);
  const title = agent.title || agent.id;
  const busy = Boolean(mutation.pending);
  async function stop() {
    onError(undefined);
    try {
      await mutation.run("conversation/agents/action", {
        threadId,
        agentId: agent.id,
        executionId: agent.executionId ?? null,
        action: "stop",
        mutationId: crypto.randomUUID(),
      });
      onRefreshed();
    } catch (error) {
      onError(failure(error));
      onRefreshed();
    }
  }
  async function retryStop() {
    try {
      await mutation.retry();
      onError(undefined);
      onRefreshed();
    } catch (error) {
      onError(failure(error));
    }
  }
  return (
    <div className="roster-row-wrap">
      <div className="roster-row" {...menuTrigger}>
        <button
          type="button"
          className="roster-row-open"
          disabled={!canOpen}
          onClick={() => {
            const child = agent.threadId;
            if (!child) return;
            onClose();
            run(() =>
              workspace.openAgentConversation(
                { ...transport.target, threadId: child },
                { ...transport.target, threadId },
              ),
            );
          }}
        >
          <span className={`roster-dot tone-${tone}`} aria-hidden="true" />
          <span className="roster-row-body">
            <span className="roster-row-title">{title}</span>
            <span className={`roster-row-status state-${agent.state}`}>
              {agent.state === "working" && (
                <span className="thinking-dots" aria-hidden="true">
                  <i />
                  <i />
                  <i />
                </span>
              )}
              <span>{agentStateLabel(agent.state)}</span>
              {modelName && <span className="roster-row-model">· {modelName}</span>}
            </span>
          </span>
          {finishedAt !== undefined && <span className="roster-row-age">{age(finishedAt)}</span>}
          {canOpen && <ChevronRight size={14} className="roster-row-chevron" aria-hidden="true" />}
        </button>
        {agent.capabilities.stop && (
          <IconButton
            label={`Stop ${title}`}
            className="roster-stop"
            disabled={busy}
            onClick={() => void stop()}
          >
            <CircleStop size={16} />
          </IconButton>
        )}
      </div>
      {(mutation.pending || mutation.storageError) && (
        <div className="roster-mutation">
          <MutationStatus mutation={mutation} retry={() => void retryStop()} />
        </div>
      )}
    </div>
  );
}
