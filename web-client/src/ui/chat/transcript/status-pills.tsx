import { File, MessageSquareText } from "lucide-react";
import { type Ref, type RefObject, useEffect, useImperativeHandle, useMemo, useRef, useState } from "react";
import { RpcError } from "../../../gateway";
import type { TurnEdits } from "../../../protocol/boundary";
import { changeFootprint, footprintSummary, newestTurnEdits } from "../../../workspace/change-footprint";
import type { ClusterCoverage } from "../../../workspace/cluster-coverage";
import type { Conversation } from "../../../workspace/conversation-session";
import {
  AgentRoster,
  type AgentRosterData,
  buildAgentRoster,
  parseAgents,
  SubagentsPill,
} from "../../agents/agent-roster";
import { useAnchoredPopover } from "../../design-system/anchored-popover";
import { type FeatureTransport, useRead } from "../../remote-operations";
import { useWorkspace } from "../../workspace-context";
import {
  buildVisualCatalog,
  type VisualCatalog,
  VisualList,
  VisualsPill,
  visualCatalogComplete,
} from "../visual/visual-list";

type StatusPanel = "agents" | "visuals";
export type StatusPillsHandle = Readonly<{ hasAgents(): boolean; toggleAgents(): void }>;

export function ConversationStatusPills({
  ref,
  conversation,
  onReviewChanges,
  onOpenVisual,
}: {
  ref?: Ref<StatusPillsHandle>;
  conversation: Conversation;
  onReviewChanges(): void;
  onOpenVisual(title: string): void;
}) {
  const workspace = useWorkspace();
  const address = conversation.address;
  const threadId = address.threadId;
  const [transport] = useState(() => workspace.featureTransport(address));
  const barRef = useRef<HTMLDivElement>(null);
  const [openPanel, setOpenPanel] = useState<StatusPanel | null>(null);

  const [shownEdits, setShownEdits] = useState<TurnEdits>();
  const edits = conversation.newer ? shownEdits : newestTurnEdits(conversation);
  if (edits !== shownEdits) setShownEdits(edits);

  const managesAgents = workspace.supports(address, "agents");
  const agentsRead = useRead(`${transport.hostId}:${threadId}:agents:${managesAgents}`, async (signal) => {
    if (!managesAgents) return { warnings: [], agents: [], coverage: [] };
    try {
      return parseAgents(await transport.request("conversation/agents/list", { threadId }, { signal }));
    } catch (error) {
      if (error instanceof RpcError && error.code === -32601)
        return { warnings: [], agents: [], coverage: [] };
      throw error;
    }
  });
  const childThreadsRef = useRef<Set<string>>(new Set());
  useEffect(() => {
    childThreadsRef.current = new Set(
      (agentsRead.value?.agents ?? [])
        .map((agent) => agent.threadId)
        .filter((id): id is string => Boolean(id)),
    );
  }, [agentsRead.value]);
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const unsubscribe = transport.subscribe((frame) => {
      if (
        !frame.method ||
        !["thread/status/changed", "turn/completed", "conversation/agents/changed"].includes(frame.method)
      )
        return;
      const params = frame.params;
      if (!params || typeof params !== "object" || Array.isArray(params)) return;
      const eventThreadId = (params as Record<string, unknown>).threadId;
      if (
        (eventThreadId !== threadId &&
          (typeof eventThreadId !== "string" || !childThreadsRef.current.has(eventThreadId))) ||
        timer
      )
        return;
      timer = setTimeout(() => {
        timer = undefined;
        agentsRead.refresh();
      }, 250);
    });
    return () => {
      unsubscribe();
      clearTimeout(timer);
    };
  }, [transport, threadId, agentsRead.refresh]);

  const roster = useMemo(
    () => (agentsRead.value ? buildAgentRoster(agentsRead.value.agents) : undefined),
    [agentsRead.value],
  );
  const visualsComplete = visualCatalogComplete(conversation);
  const visuals = useMemo(
    () => buildVisualCatalog(conversation.rows, visualsComplete),
    [conversation.rows, visualsComplete],
  );

  const showAgents = Boolean(roster && roster.count > 0);
  const showVisuals = visuals.visuals.length > 0;
  useImperativeHandle(
    ref,
    () => ({
      hasAgents: () => showAgents,
      toggleAgents: () => {
        if (!showAgents) return;
        setOpenPanel((current) => (current === "agents" ? null : "agents"));
        agentsRead.refresh();
      },
    }),
    [showAgents, agentsRead.refresh],
  );
  if (!edits && !showAgents && !showVisuals) return null;

  return (
    <div ref={barRef} className="status-pills-bar">
      <section className="status-pills" aria-label="Conversation status">
        {edits && (
          <ChangesPill
            edits={edits}
            hasDrafts={workspace.keptReviewNotes(address).some((note) => note.text.trim())}
            onReviewChanges={onReviewChanges}
          />
        )}
        {showAgents && roster && (
          <SubagentsPillControl
            roster={roster}
            transport={transport}
            threadId={threadId}
            warnings={agentsRead.value?.warnings ?? []}
            coverage={agentsRead.value?.coverage ?? []}
            error={agentsRead.error}
            barRef={barRef}
            expanded={openPanel === "agents"}
            onToggle={(open) => {
              setOpenPanel((current) => (open ? "agents" : current === "agents" ? null : current));
              if (open) agentsRead.refresh();
            }}
            onRefreshed={agentsRead.refresh}
          />
        )}
        {showVisuals && (
          <VisualsPillControl
            catalog={visuals}
            barRef={barRef}
            expanded={openPanel === "visuals"}
            onToggle={(open) =>
              setOpenPanel((current) => (open ? "visuals" : current === "visuals" ? null : current))
            }
            onOpenVisual={onOpenVisual}
          />
        )}
      </section>
    </div>
  );
}

function ChangesPill({
  edits,
  hasDrafts,
  onReviewChanges,
}: {
  edits: TurnEdits;
  hasDrafts: boolean;
  onReviewChanges(): void;
}) {
  const footprint = changeFootprint(edits);
  const lines = footprint?.lines;
  return (
    <button
      type="button"
      className="status-pill changes-pill"
      aria-label={`This Turn, ${footprint ? footprintSummary(footprint) : "changes not counted"}`}
      data-testid="review-changes"
      onClick={onReviewChanges}
    >
      <span className="status-pill-view">This Turn</span>
      {hasDrafts && <MessageSquareText size={13} aria-label="Draft comments" />}
      {lines && lines.additions + lines.deletions > 0 ? (
        <span className="status-pill-diff">
          <span className="status-pill-additions">+{lines.additions}</span>
          <span className="status-pill-deletions">−{lines.deletions}</span>
        </span>
      ) : (
        footprint && (
          <span className="status-pill-files">
            <File size={14} aria-hidden="true" />
            <span>{footprint.complete ? footprint.count : `${footprint.count}+`}</span>
          </span>
        )
      )}
    </button>
  );
}

function SubagentsPillControl({
  roster,
  transport,
  threadId,
  warnings,
  coverage,
  error,
  barRef,
  expanded,
  onToggle,
  onRefreshed,
}: {
  roster: AgentRosterData;
  transport: FeatureTransport;
  threadId: string;
  warnings: readonly string[];
  coverage: readonly ClusterCoverage[];
  error?: string;
  barRef: RefObject<HTMLDivElement | null>;
  expanded: boolean;
  onToggle(open: boolean): void;
  onRefreshed(): void;
}) {
  const popover = useAnchoredPopover("center", {
    placement: "above",
    anchor: barRef,
    onToggle,
  });
  useEffect(() => {
    const surface = popover.surface.current;
    if (!surface) return;
    const open = surface.matches(":popover-open");
    if (expanded && !open) surface.showPopover();
    else if (!expanded && open) surface.hidePopover();
  }, [expanded, popover.surface]);
  return (
    <>
      <SubagentsPill
        roster={roster}
        popoverId={popover.id}
        triggerRef={popover.trigger}
        expanded={expanded}
      />
      <div
        ref={popover.surface}
        id={popover.id}
        popover="auto"
        role="dialog"
        aria-label="Subagents"
        className="status-panel"
      >
        <AgentRoster
          roster={roster}
          transport={transport}
          threadId={threadId}
          warnings={warnings}
          coverage={coverage}
          error={error}
          onRefreshed={onRefreshed}
          onClose={() => popover.surface.current?.hidePopover()}
        />
      </div>
    </>
  );
}

function VisualsPillControl({
  catalog,
  barRef,
  expanded,
  onToggle,
  onOpenVisual,
}: {
  catalog: VisualCatalog;
  barRef: RefObject<HTMLDivElement | null>;
  expanded: boolean;
  onToggle(open: boolean): void;
  onOpenVisual(title: string): void;
}) {
  const popover = useAnchoredPopover("center", {
    placement: "above",
    anchor: barRef,
    onToggle,
  });
  return (
    <>
      <VisualsPill
        catalog={catalog}
        popoverId={popover.id}
        triggerRef={popover.trigger}
        expanded={expanded}
      />
      <div
        ref={popover.surface}
        id={popover.id}
        popover="auto"
        role="dialog"
        aria-label="Visuals"
        className="status-panel"
      >
        <VisualList
          catalog={catalog}
          onSelect={(title) => {
            popover.surface.current?.hidePopover();
            onOpenVisual(title);
          }}
        />
      </div>
    </>
  );
}
