import { ArrowUpLeft, Check, Circle, RotateCw, X } from "lucide-react";
import { useState } from "react";
import { type Address, addressKey } from "../../protocol/boundary";
import { isDelegatedAgent } from "../../workspace/conversation-header";
import type { Conversation } from "../../workspace/conversation-session";
import { condensedPath } from "../../workspace/working-directory-path";
import { AgentRoster } from "../agents/agent-roster";
import { type AgentRead, useAgentRoster } from "../agents/use-agent-roster";
import { IconButton } from "../design-system/icon-button";
import { effortLabel } from "../formatting";
import { useRun, useWorkspace } from "../workspace-context";
import { contextTokensText } from "./composer/context-window-gauge";

export type InspectorPanel = "details" | "agents";

export function Inspector({
  conversation,
  panel,
  select,
  agents,
  reviewChanges,
  close,
}: {
  conversation?: Conversation;
  panel: InspectorPanel;
  select?(panel: InspectorPanel): void;
  agents: AgentRead;
  reviewChanges(): void;
  close(): void;
}) {
  const workspace = useWorkspace();
  const context = panel === "agents" && conversation ? workspace.subagentContext : undefined;
  return (
    <aside className="inspector" aria-label="Conversation inspector">
      <div className="inspector-header">
        {select ? (
          <fieldset className="inspector-controls" aria-label="Inspector">
            <button type="button" aria-pressed={panel === "details"} onClick={() => select("details")}>
              Details
            </button>
            <button type="button" aria-pressed={panel === "agents"} onClick={() => select("agents")}>
              Agents
            </button>
            <button
              type="button"
              aria-haspopup="dialog"
              disabled={!conversation || !workspace.supports(conversation.address, "changes")}
              onClick={reviewChanges}
            >
              Changes
            </button>
          </fieldset>
        ) : (
          <h2>Details</h2>
        )}
        <IconButton label="Close inspector" onClick={close}>
          <X size={18} />
        </IconButton>
      </div>
      {!conversation ? (
        <p className="subtle">Start or open a conversation to see its details.</p>
      ) : panel === "details" ? (
        <ConversationDetails key={addressKey(conversation.address)} conversation={conversation} />
      ) : (
        <div className="inspector-agents">
          {!context && isDelegatedAgent(conversation.header) && <p className="subtle">Parent unavailable</p>}
          {context && (
            <ParentAgents
              key={addressKey(context.parent)}
              parent={context.parent}
              title={context.parentTitle}
            />
          )}
          {conversation.status === "ready" ? (
            <RosterSection key={agents.identity} title={context ? "Direct agents" : "Agents"} read={agents} />
          ) : (
            <p className="subtle">
              {conversation.status === "loading" ? "Loading conversation…" : "Conversation unavailable"}
            </p>
          )}
        </div>
      )}
    </aside>
  );
}

function ParentAgents({ parent, title }: { parent: Address; title?: string }) {
  const workspace = useWorkspace();
  const run = useRun();
  const read = useAgentRoster(parent);
  return (
    <>
      <button
        className="agent-parent"
        type="button"
        onClick={() => run(() => workspace.returnToAgentParent())}
      >
        <ArrowUpLeft size={16} aria-hidden="true" />
        <span>
          <span>Parent · {workspace.featureTransport(parent).hostName}</span>
          <strong className="roster-row-title" title={title}>
            {title || "Open parent"}
          </strong>
        </span>
      </button>
      <RosterSection title="Parent’s agents" read={read} />
    </>
  );
}

function RosterSection({ title, read }: { title: string; read: AgentRead }) {
  const page = read.value;
  const incomplete =
    page && (page.warnings.length > 0 || page.coverage.some((member) => member.state !== "ok"));
  return (
    <section className="inspector-roster" aria-label={title} aria-busy={read.loading}>
      <div className="roster-heading">
        <h2>{title}</h2>
        <IconButton label={`Refresh ${title.toLowerCase()}`} disabled={read.loading} onClick={read.refresh}>
          <RotateCw size={14} />
        </IconButton>
      </div>
      {page ? (
        <>
          <AgentRoster {...page} error={read.error} onRefreshed={read.refresh} />
          {!page.roster.count && !read.error && !incomplete && <p className="subtle">No agents</p>}
        </>
      ) : (
        <p className={read.error ? "panel-error" : "subtle"}>
          {read.error ?? (read.loading ? "Loading agents…" : "Agents unavailable")}
        </p>
      )}
    </section>
  );
}

function ConversationDetails({ conversation }: { conversation: Conversation }) {
  const workspace = useWorkspace();
  const { header } = conversation;
  const { threadId: _, ...target } = conversation.address;
  const [transport] = useState(() => workspace.featureTransport(target));
  const { draft } = workspace;
  const model = workspace
    .choices()
    .find((choice) => choice.id === draft.model && choice.provider === draft.provider);
  const usage = workspace.contextWindowUsage;
  const context = usage ? `${usage.usedPercent}% · ${contextTokensText(usage)}` : "Unknown";
  return (
    <>
      <section className="inspector-section">
        <h3>Conversation</h3>
        <dl className="inspector-fields">
          <dt>Host</dt>
          <dd>{transport.hostName}</dd>
          <dt>Folder</dt>
          <dd className="selectable">
            {header.cwd ? condensedPath(header.cwd, workspace.homePath(target.hostId)) : "Unknown"}
          </dd>
          <dt>Model</dt>
          <dd>{model?.name ?? (draft.model || "Unknown")}</dd>
          <dt>Reasoning</dt>
          <dd>{effortLabel(draft.effort)}</dd>
          <dt>Context</dt>
          <dd>{context}</dd>
        </dl>
      </section>
      {conversation.plan?.length ? (
        <section className="inspector-section">
          <h3>Plan</h3>
          <ol className="plan-list">
            {conversation.plan.map((step) => (
              <li key={step.step}>
                {step.status === "completed" ? <Check size={15} /> : <Circle size={15} />}
                <span>{step.step}</span>
              </li>
            ))}
          </ol>
        </section>
      ) : null}
    </>
  );
}
