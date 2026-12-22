import { File, Flag, MessageSquareText } from "lucide-react";
import {
  type Ref,
  type RefObject,
  useCallback,
  useEffect,
  useImperativeHandle,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { RpcError } from "../../../gateway";
import { addressKey, object } from "../../../protocol/boundary";
import type { ClusterCoverage } from "../../../workspace/cluster-coverage";
import {
  type ChangesPillContent,
  isChangesPillVisible,
  readChangesPillContent,
  readNewestTurnId,
  turnChangesTitle,
} from "../../../workspace/conversation-changes";
import { type ChangesView, selectedChangesView } from "../../../workspace/conversation-marks";
import type { Conversation } from "../../../workspace/conversation-session";
import {
  AgentRoster,
  type AgentRosterData,
  buildAgentRoster,
  parseAgents,
  SubagentsPill,
} from "../../agents/agent-roster";
import { useAnchoredPopover } from "../../design-system/anchored-popover";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { MenuChoice, MenuItem } from "../../design-system/menu";
import { type FeatureTransport, useRead } from "../../remote-operations";
import { useRun, useWorkspace } from "../../workspace-context";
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
  visible,
  onReviewChanges,
  onOpenVisual,
}: {
  ref?: Ref<StatusPillsHandle>;
  conversation: Conversation;
  visible: boolean;
  onReviewChanges(): void;
  onOpenVisual(title: string): void;
}) {
  const workspace = useWorkspace();
  const address = conversation.address;
  const threadId = address.threadId;
  const identity = addressKey(address);
  const cwd = conversation.header.cwd;
  const [transport] = useState(() => workspace.featureTransport(address));
  const barRef = useRef<HTMLDivElement>(null);
  const [openPanel, setOpenPanel] = useState<StatusPanel | null>(null);

  const schema = useSyncExternalStore(
    workspace.subscribe,
    () => workspace.conversationMarks(address)?.marks?.schemaVersion,
  );
  const savedView = useSyncExternalStore(workspace.subscribe, () =>
    selectedChangesView(workspace.conversationMarks(address)?.marks, threadId),
  );
  const supportsViews = (schema ?? 0) >= 4;
  const view = supportsViews ? savedView : undefined;

  const [docVisible, setDocVisible] = useState(
    () => typeof document === "undefined" || document.visibilityState === "visible",
  );
  useEffect(() => {
    const update = () => setDocVisible(document.visibilityState === "visible");
    document.addEventListener("visibilitychange", update);
    return () => document.removeEventListener("visibilitychange", update);
  }, []);
  const chatVisible = visible && docVisible;

  const turn = view?.kind === "lastTurn" ? conversation.activeTurnId : null;
  const changesKey = JSON.stringify([identity, cwd, view, turn]);
  const [loaded, setLoaded] = useState<{ key: string; content?: ChangesPillContent }>();
  const tracksChanges = workspace.supports(address, "changes");
  const changesContent = tracksChanges && loaded?.key === changesKey ? loaded.content : undefined;
  const changesState = useRef<{
    controller?: AbortController;
    dirty: boolean;
    mounted: boolean;
  }>({ dirty: true, mounted: false });

  const refreshChanges = useCallback(() => {
    const state = changesState.current;
    if (!state.mounted || !tracksChanges) return;
    state.controller?.abort();
    const controller = new AbortController();
    state.controller = controller;
    const key = changesKey;
    void readChangesPillContent(transport, threadId, cwd, view, controller.signal)
      .then((content) => {
        if (!state.mounted || state.controller !== controller || controller.signal.aborted) return;
        state.dirty = false;
        setLoaded({ key, content });
      })
      .catch((error) => {
        if (!state.mounted || state.controller !== controller || controller.signal.aborted) return;
        if (error instanceof RpcError && error.code === -32601) {
          state.dirty = false;
          setLoaded({ key });
        }
      });
  }, [changesKey, transport, threadId, cwd, view, tracksChanges]);

  useEffect(() => {
    const state = changesState.current;
    state.mounted = true;
    return () => {
      state.mounted = false;
      state.controller?.abort();
    };
  }, []);

  useEffect(() => {
    const state = changesState.current;
    if (loaded?.key !== changesKey) state.dirty = true;
    if (!chatVisible) {
      state.controller?.abort();
      return;
    }
    if (state.dirty) refreshChanges();
  }, [chatVisible, changesKey, refreshChanges, loaded?.key]);

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const unsubscribe = transport.subscribe((frame) => {
      if (!["turn/completed", "item/completed", "item/shellEdits"].includes(frame.method ?? "")) return;
      if (!frame.params || typeof frame.params !== "object" || Array.isArray(frame.params)) return;
      const params = object(frame.params);
      if (params.threadId !== threadId) return;
      if (frame.method === "item/completed") {
        const item = params.item;
        if (!item || typeof item !== "object" || Array.isArray(item)) return;
        if ((item as Record<string, unknown>).type !== "fileChange") return;
      }
      changesState.current.dirty = true;
      if (!chatVisible || timer) return;
      timer = setTimeout(() => {
        timer = undefined;
        refreshChanges();
      }, 250);
    });
    return () => {
      unsubscribe();
      clearTimeout(timer);
    };
  }, [transport, threadId, chatVisible, refreshChanges]);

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

  const showChanges = Boolean(changesContent && isChangesPillVisible(changesContent));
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
  if (!showChanges && !showAgents && !showVisuals) return null;

  return (
    <div ref={barRef} className="status-pills-bar">
      <section className="status-pills" aria-label="Conversation status">
        {showChanges && changesContent && (
          <ChangesPillControl
            content={changesContent}
            view={view}
            supportsViews={supportsViews}
            transport={transport}
            conversation={conversation}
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

function changesAccessibleLabel(content: ChangesPillContent) {
  const prefix = content.label ? `${content.label}, ` : "";
  if (content.count.kind === "startMissing") return `${prefix}Start not found`;
  if (content.count.kind === "unknown") return `${content.label ?? "Changes"}, count unavailable`;
  const { totals } = content.count;
  const filesLabel = totals.files === 1 ? "1 changed file" : `${totals.files} changed files`;
  if (totals.lines && totals.lines.additions + totals.lines.deletions > 0)
    return `${prefix}${filesLabel}, ${totals.lines.additions} added, ${totals.lines.deletions} removed`;
  return `${prefix}${filesLabel}`;
}

function ChangesPillControl({
  content,
  view,
  supportsViews,
  transport,
  conversation,
  onReviewChanges,
}: {
  content: ChangesPillContent;
  view: ChangesView | undefined;
  supportsViews: boolean;
  transport: FeatureTransport;
  conversation: Conversation;
  onReviewChanges(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const menu = useContextMenu<true>();
  const address = conversation.address;
  const selectView = (next: ChangesView) => {
    run(() => workspace.selectChangesView(address, next));
  };
  const startFromNow = () => {
    run(async () => {
      const turnId = await readNewestTurnId(transport, address.threadId);
      workspace.selectChangesView(address, { kind: "since", turnId, boundary: "end" });
    });
  };
  const turnTitle = turnChangesTitle(conversation.activeTurnId);
  const label = view?.kind === "lastTurn" ? turnTitle : content.label;
  const menuTriggers = supportsViews ? menu.triggerProps(true) : {};
  return (
    <>
      <button
        type="button"
        className="status-pill changes-pill"
        aria-label={changesAccessibleLabel({ ...content, label })}
        data-testid="review-changes"
        {...menuTriggers}
        onClick={() => {
          if (supportsViews && menu.consumeHold()) return;
          onReviewChanges();
        }}
      >
        {label && <span className="status-pill-view">{label}</span>}
        {workspace.keptReviewNotes(address).some((note) => !note.anchor.replyId && note.text.trim()) && (
          <MessageSquareText size={13} aria-label="Draft comments" />
        )}
        {content.count.kind === "known" &&
          (content.count.totals.lines &&
          content.count.totals.lines.additions + content.count.totals.lines.deletions > 0 ? (
            <span className="status-pill-diff">
              <span className="status-pill-additions">+{content.count.totals.lines.additions}</span>
              <span className="status-pill-deletions">−{content.count.totals.lines.deletions}</span>
            </span>
          ) : (
            <span className="status-pill-files">
              <File size={14} aria-hidden="true" />
              <span>{content.count.totals.files}</span>
            </span>
          ))}
        {content.count.kind === "startMissing" && (
          <span className="status-pill-missing">Start Not Found</span>
        )}
      </button>
      {supportsViews && (
        <ContextMenu surface={menu.surface}>
          {menu.subject && (
            <>
              <MenuItem icon={<Flag size={16} />} onSelect={startFromNow}>
                Start From Now
              </MenuItem>
              <hr />
              {view?.kind === "since" && (
                <MenuChoice selected onSelect={() => undefined}>
                  {content.label ?? "Since selected turn"}
                </MenuChoice>
              )}
              <MenuChoice
                selected={!view || (view.kind === "git" && view.source === "branch")}
                onSelect={() => selectView({ kind: "git", source: "branch" })}
              >
                Branch
              </MenuChoice>
              <MenuChoice
                selected={view?.kind === "git" && view.source === "uncommitted"}
                onSelect={() => selectView({ kind: "git", source: "uncommitted" })}
              >
                Uncommitted
              </MenuChoice>
              <MenuChoice
                selected={view?.kind === "git" && view.source === "staged"}
                onSelect={() => selectView({ kind: "git", source: "staged" })}
              >
                Staged
              </MenuChoice>
              <MenuChoice
                selected={view?.kind === "git" && view.source === "unstaged"}
                onSelect={() => selectView({ kind: "git", source: "unstaged" })}
              >
                Unstaged
              </MenuChoice>
              <MenuChoice
                selected={view?.kind === "lastTurn"}
                onSelect={() => selectView({ kind: "lastTurn" })}
              >
                {turnTitle}
              </MenuChoice>
            </>
          )}
        </ContextMenu>
      )}
    </>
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
