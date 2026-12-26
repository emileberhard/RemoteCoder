import { File, MessageSquareText } from "lucide-react";
import { type Ref, type RefObject, useEffect, useImperativeHandle, useMemo, useRef, useState } from "react";
import type { TurnEdits } from "../../../protocol/boundary";
import { changeFootprint, footprintSummary, newestTurnEdits } from "../../../workspace/change-footprint";
import type { Conversation } from "../../../workspace/conversation-session";
import { AgentRoster, SubagentsPill } from "../../agents/agent-roster";
import type { AgentRead } from "../../agents/use-agent-roster";
import { useAnchoredPopover } from "../../design-system/anchored-popover";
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
  agents,
  inspector,
  onReviewChanges,
  onOpenVisual,
}: {
  ref?: Ref<StatusPillsHandle>;
  conversation: Conversation;
  agents: AgentRead;
  inspector?: { expanded: boolean; toggle(): void };
  onReviewChanges(): void;
  onOpenVisual(title: string): void;
}) {
  const workspace = useWorkspace();
  const address = conversation.address;
  const barRef = useRef<HTMLDivElement>(null);
  const [openPanel, setOpenPanel] = useState<StatusPanel | null>(null);

  const [shownEdits, setShownEdits] = useState<TurnEdits>();
  const edits = conversation.newer ? shownEdits : newestTurnEdits(conversation);
  if (edits !== shownEdits) setShownEdits(edits);

  const page = agents.value;
  const visualsComplete = visualCatalogComplete(conversation);
  const visuals = useMemo(
    () => buildVisualCatalog(conversation.rows, visualsComplete),
    [conversation.rows, visualsComplete],
  );

  const showAgents = Boolean(page?.roster.count);
  const showVisuals = visuals.visuals.length > 0;
  useImperativeHandle(
    ref,
    () => ({
      hasAgents: () => Boolean(inspector) || showAgents,
      toggleAgents: () => {
        if (inspector) return inspector.toggle();
        if (!showAgents) return;
        setOpenPanel((current) => (current === "agents" ? null : "agents"));
        agents.refresh();
      },
    }),
    [showAgents, agents.refresh, inspector],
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
        {showAgents &&
          page &&
          (inspector ? (
            <SubagentsPill roster={page.roster} expanded={inspector.expanded} onClick={inspector.toggle} />
          ) : (
            <SubagentsPillControl
              page={page}
              error={agents.error}
              barRef={barRef}
              expanded={openPanel === "agents"}
              onToggle={(open) => {
                setOpenPanel((current) => (open ? "agents" : current === "agents" ? null : current));
                if (open) agents.refresh();
              }}
              onRefreshed={agents.refresh}
            />
          ))}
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
  page,
  error,
  barRef,
  expanded,
  onToggle,
  onRefreshed,
}: {
  page: NonNullable<AgentRead["value"]>;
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
        roster={page.roster}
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
          {...page}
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
