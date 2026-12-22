import { AlertCircle, ArrowDown, MessageSquareDashed, TriangleAlert } from "lucide-react";
import {
  type Ref,
  useCallback,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { addressKey } from "../../../protocol/boundary";
import { forksAtTurnBoundaries } from "../../../workspace/conversation-header";
import type { Conversation, Row } from "../../../workspace/conversation-session";
import {
  createReplyProjection,
  type ReplyReview,
  reviewReply as reviewSelection,
} from "../../../workspace/reply-edits";
import { FilePreview } from "../../files/preview";
import { useRun, useWorkspace } from "../../workspace-context";
import { MessageRow } from "../bubbles/message-row";
import { ApprovalCard } from "../questions/approval-card";
import { questionDeliveries } from "../questions/question-flow";
import { buildVisualCatalog, visualCatalogComplete } from "../visual/visual-list";
import {
  type OpenVisual,
  type VisualSelection,
  VisualViewer,
  VisualViewerContext,
} from "../visual/visual-viewer";
import { compactionPhase } from "./compaction";
import { FindBar } from "./find-bar";
import { editBases } from "./fork-points";
import { HarnessSwitchDivider } from "./harness-switch-divider";
import { codeBlockAction, hostLink } from "./markdown-block";
import { PhotoGallery } from "./photo-gallery";
import { type GalleryStart, PhotoStrip } from "./photo-group";
import { decodedAspect, PhotoImages } from "./photo-images";
import { ReplyEditsRow } from "./reply-edits";
import { Timeline, unresolvedEdits } from "./timeline";
import {
  type PhotoGroup,
  type PlacedVisual,
  photoGroupAnchor,
  type Segment,
  segmentAnchor,
  timelineSegments,
} from "./timeline-segments";
import { transcriptMatches } from "./transcript-find";
import { type TurnOutcome, turnOutcomes } from "./turn-outcomes";
import { ViewedFile } from "./viewed-media";

export type TranscriptHandle = {
  openVisual(title: string): void;
  revealItem(itemId: string): boolean;
  find(command: "open" | "next" | "previous"): void;
  hasFindMatches(): boolean;
};

function anchorNode(container: HTMLElement, anchor: string) {
  return [...container.querySelectorAll<HTMLElement>("[data-transcript-anchor]")].find(
    (node) => node.dataset.transcriptAnchor === anchor,
  );
}
function scrollToAnchor(container: HTMLElement, target: HTMLElement, inset: number) {
  const top = Math.max(
    0,
    target.getBoundingClientRect().top - container.getBoundingClientRect().top + container.scrollTop - inset,
  );
  container.scrollTo({
    top,
    behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "instant" : "smooth",
  });
}

export function Transcript({
  conversation,
  ref: handleRef,
  reviewReply,
}: {
  reviewReply(reply: ReplyReview): void;
  conversation: Conversation;
  ref?: Ref<TranscriptHandle>;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const ref = useRef<HTMLDivElement>(null);
  const segmentsRef = useRef<ReturnType<typeof timelineSegments>>([]);
  const anchored = useRef(true);
  const edge = useRef<"older" | "newer" | undefined>(undefined);
  const anchor = useRef<
    | { identity: string; windowKey: string; id?: string; offset: number; height: number; top: number }
    | undefined
  >(undefined);
  const lastTop = useRef(0);
  const touchY = useRef<number | undefined>(undefined);
  const previous = useRef<string | undefined>(undefined);
  const [file, setFile] = useState<{ path: string; line?: number }>();
  const closeFile = useCallback(() => setFile(undefined), []);
  const [viewer, setViewer] = useState<{ title: string; selection: VisualSelection }>();
  const openVisual = useCallback<OpenVisual>(
    (title, selection = "latest") => setViewer({ title, selection }),
    [],
  );
  const closeViewer = useCallback(() => setViewer(undefined), []);
  const [gallery, setGallery] = useState<{
    group: PhotoGroup;
    hostId: string;
    cwd: string;
    start: GalleryStart;
  }>();
  const closeGallery = useCallback(() => setGallery(undefined), []);
  const [photoImages] = useState(
    () =>
      new PhotoImages(
        (source, signal) => workspace.filePreviews.read(source.hostId, source.path, source.cwd, signal),
        decodedAspect,
      ),
  );
  useEffect(() => () => photoImages.dispose(), [photoImages]);
  const [away, setAway] = useState(false);
  const [finding, setFinding] = useState<{ query: string; focus: number }>();
  const [searched, setSearched] = useState("");
  const [currentMatch, setCurrentMatch] = useState<string>();
  const reveal = useCallback((anchorId: string) => {
    const container = ref.current;
    const target = container && anchorNode(container, anchorId);
    if (container && target) scrollToAnchor(container, target, 80);
  }, []);
  const identity = addressKey(conversation.address);
  const findOpen = finding !== undefined;
  const findQuery = finding?.query;
  const latestRows = useRef(conversation.rows);
  latestRows.current = conversation.rows;
  const matches = useMemo(
    () => (findOpen ? transcriptMatches(searched, conversation.rows) : []),
    [findOpen, searched, conversation.rows],
  );
  const matchIndex = matches.length
    ? currentMatch !== undefined && matches.includes(currentMatch)
      ? matches.indexOf(currentMatch)
      : matches.length - 1
    : undefined;
  useEffect(() => {
    if (findQuery === undefined || !identity) return;
    const timer = setTimeout(
      () => {
        setSearched(findQuery);
        const last = transcriptMatches(findQuery, latestRows.current).at(-1);
        setCurrentMatch(last);
        if (last) reveal(last);
      },
      findQuery.trim() ? 120 : 0,
    );
    return () => clearTimeout(timer);
  }, [findQuery, identity, reveal]);
  const moveMatch = useCallback(
    (direction: "next" | "previous") => {
      if (matchIndex === undefined) return;
      const next = matches[(matchIndex + (direction === "next" ? 1 : -1) + matches.length) % matches.length];
      if (next === undefined) return;
      setCurrentMatch(next);
      reveal(next);
    },
    [matchIndex, matches, reveal],
  );
  const closeFind = useCallback(() => {
    setFinding(undefined);
    setSearched("");
    setCurrentMatch(undefined);
  }, []);
  useImperativeHandle(
    handleRef,
    () => ({
      openVisual: (title: string) => setViewer({ title, selection: "latest" }),
      revealItem(itemId: string) {
        const container = ref.current;
        if (!container) return false;
        const anchor = anchorNode(container, itemId) ? itemId : segmentAnchor(segmentsRef.current, itemId);
        const target = anchor && anchorNode(container, anchor);
        if (!target) return false;
        scrollToAnchor(container, target, Math.max(0, (container.clientHeight - target.offsetHeight) / 2));
        target.classList.remove("search-reveal");
        void target.offsetWidth;
        target.classList.add("search-reveal");
        target.addEventListener("animationend", () => target.classList.remove("search-reveal"), {
          once: true,
        });
        return true;
      },
      find(command) {
        if (command === "open")
          setFinding((current) => ({ query: current?.query ?? "", focus: (current?.focus ?? 0) + 1 }));
        else moveMatch(command);
      },
      hasFindMatches: () => matches.length > 0,
    }),
    [moveMatch, matches],
  );
  const windowKey = conversation.rows.map((row) => row.entry.item.id).join("\0");
  useLayoutEffect(() => {
    if (previous.current !== identity) {
      previous.current = identity;
      edge.current = undefined;
      anchor.current = undefined;
      setFile(undefined);
      setViewer(undefined);
      setGallery(undefined);
      anchored.current = true;
      setAway(false);
      if (ref.current) {
        ref.current.scrollTop = ref.current.scrollHeight;
        lastTop.current = ref.current.scrollTop;
      }
    }
  }, [identity]);
  useLayoutEffect(() => {
    const element = ref.current;
    const held = anchor.current;
    if (!element || !held || held.identity !== identity || held.windowKey === windowKey) return;
    const retained = [...element.querySelectorAll<HTMLElement>("[data-transcript-anchor]")].find(
      (node) => node.dataset.transcriptAnchor === held.id,
    );
    if (retained)
      element.scrollTop +=
        retained.getBoundingClientRect().top - element.getBoundingClientRect().top - held.offset;
    else element.scrollTop = held.top + element.scrollHeight - held.height;
    lastTop.current = element.scrollTop;
    held.windowKey = windowKey;
  }, [identity, windowKey]);
  const page = useCallback(
    (direction: "older" | "newer") => {
      const element = ref.current;
      if (!element || conversation.historyLoading || conversation.status !== "ready") return;
      anchored.current = false;
      setAway(true);
      const top = element.getBoundingClientRect().top;
      const visible = [...element.querySelectorAll<HTMLElement>("[data-transcript-anchor]")].find(
        (node) => node.getBoundingClientRect().bottom > top + 8,
      );
      const held = {
        identity,
        windowKey,
        id: visible?.dataset.transcriptAnchor,
        offset: visible ? visible.getBoundingClientRect().top - top : 0,
        height: element.scrollHeight,
        top: element.scrollTop,
      };
      anchor.current = held;
      void (direction === "older" ? workspace.older() : workspace.newer())
        .catch(() => undefined)
        .finally(() => {
          requestAnimationFrame(() => {
            if (anchor.current === held) anchor.current = undefined;
          });
        });
    },
    [conversation, identity, workspace, windowKey],
  );
  const demand = useCallback(() => {
    const element = ref.current;
    if (!element || conversation.historyError) return;
    if (
      edge.current === "older" &&
      element.scrollTop < 400 &&
      (conversation.older || conversation.historyReloadRequired)
    )
      page("older");
    else if (
      edge.current === "newer" &&
      element.scrollHeight - element.scrollTop - element.clientHeight < 400 &&
      conversation.newer
    )
      page("newer");
  }, [conversation, page]);
  useEffect(() => {
    if (
      !windowKey ||
      conversation.historyLoading ||
      (!conversation.older && !conversation.newer && !conversation.historyReloadRequired)
    )
      return;
    demand();
  }, [
    demand,
    windowKey,
    conversation.historyLoading,
    conversation.older,
    conversation.newer,
    conversation.historyReloadRequired,
  ]);
  useEffect(() => {
    const element = ref.current;
    if (!element) return;
    const wheel = (event: WheelEvent) => {
      if (event.ctrlKey) return;
      if (event.deltaY) edge.current = event.deltaY < 0 ? "older" : "newer";
      demand();
    };
    const start = (event: TouchEvent) => {
      touchY.current = event.touches[0]?.clientY;
    };
    const move = (event: TouchEvent) => {
      const next = event.touches[0]?.clientY;
      if (next !== undefined && touchY.current !== undefined && next !== touchY.current)
        edge.current = next > touchY.current ? "older" : "newer";
      touchY.current = next;
      demand();
    };
    const end = () => {
      touchY.current = undefined;
    };
    const lifetime = new AbortController();
    const options = { passive: true, signal: lifetime.signal };
    element.addEventListener("wheel", wheel, options);
    element.addEventListener("touchstart", start, options);
    element.addEventListener("touchmove", move, options);
    element.addEventListener("touchend", end, options);
    element.addEventListener("touchcancel", end, options);
    return () => lifetime.abort();
  }, [demand]);
  useEffect(() => {
    const element = ref.current;
    const content = element?.querySelector(".transcript-content");
    if (!element || !content) return;
    const observer = new ResizeObserver(() => {
      if (anchored.current) {
        element.scrollTop = element.scrollHeight;
        lastTop.current = element.scrollTop;
      }
    });
    observer.observe(content);
    return () => observer.disconnect();
  }, []);
  const hostId = conversation.address.hostId;
  const segments = timelineSegments(conversation.rows, typeof conversation.activeTurnId === "string");
  segmentsRef.current = segments;
  const outcomes = turnOutcomes(conversation);
  const failures = unresolvedEdits(conversation.rows);
  const [project] = useState(createReplyProjection);
  const changes = project(conversation);
  const drafts = workspace.keptReviewNotes(conversation.address);
  const currentDrafts = drafts.length ? drafts : undefined;
  const changeRows = useMemo(
    () =>
      new Map(
        [...changes].map(([turnId, summary]) => [
          turnId,
          <ReplyEditsRow
            key={`edits-${turnId}`}
            edits={summary}
            drafts={
              currentDrafts?.filter((note) => note.anchor.replyId === turnId && note.text.trim()).length ?? 0
            }
            review={(path) => reviewReply(reviewSelection(changes, summary, path))}
          />,
        ]),
      ),
    [changes, currentDrafts, reviewReply],
  );
  const lastSegment = new Map(
    segments.flatMap((segment, index) => {
      const turnId = segmentTurn(segment);
      return turnId ? [[turnId, index] as const] : [];
    }),
  );
  const firstSegment = new Map<string, number>();
  segments.forEach((segment, index) => {
    const turnId = segmentTurn(segment);
    if (turnId && !firstSegment.has(turnId)) firstSegment.set(turnId, index);
  });
  const questions = conversation.questions;
  const marks = workspace.conversationMarks(conversation.address)?.marks;
  const changeView = marks?.threads[conversation.address.threadId]?.changesView;
  const forksItems = workspace.supportsItemForks(conversation.address);
  const forks = forksAtTurnBoundaries(conversation.header, forksItems);
  const edits = editBases(conversation, forksItems);
  const renderRow = (
    row: Row,
    reply = false,
    visual?: PlacedVisual,
    placements?: Map<number, PlacedVisual>,
    changeRow?: React.ReactNode,
  ) => {
    const turnEnd =
      reply &&
      forks &&
      !conversation.newer &&
      conversation.activeTurnId !== undefined &&
      row.entry.turnId !== conversation.activeTurnId;
    return (
      <div
        key={visual ? `published-visual-${row.entry.item.id}` : row.entry.item.id}
        data-transcript-anchor={visual ? `visual-${row.entry.item.id}` : row.entry.item.id}
        className={
          !visual && matchIndex !== undefined && matches[matchIndex] === row.entry.item.id
            ? "find-current"
            : undefined
        }
      >
        <MessageRow
          key={visual ? `published-visual-${row.entry.item.id}` : row.entry.item.id}
          row={row}
          changeRow={changeRow}
          compaction={
            row.entry.item.type === "contextCompaction" ? compactionPhase(row, conversation) : undefined
          }
          reply={turnEnd}
          countChanges={
            reply &&
            forks &&
            workspace.supports(conversation.address, "changes") &&
            !conversation.newer &&
            conversation.activeTurnId !== undefined &&
            row.entry.turnId !== conversation.activeTurnId &&
            (marks?.schemaVersion ?? 0) >= 4 &&
            !(
              changeView?.kind === "since" &&
              changeView.turnId === row.entry.turnId &&
              changeView.boundary === "end"
            )
          }
          visual={visual}
          placements={placements}
          edit={edits.get(row.entry.item.id)}
          forkItem={
            !turnEnd &&
            forks &&
            forksItems &&
            row.entry.isComplete === true &&
            row.entry.item.type === "agentMessage" &&
            row.entry.item.delivery !== "async" &&
            !row.entry.item.questions &&
            !row.entry.turnId.startsWith("submission-")
          }
          address={conversation.address}
          cwd={conversation.header.cwd}
          question={
            questions.status === "ready"
              ? questions.value.records.find((question) => question.itemId === row.entry.item.id)
              : undefined
          }
          questionReady={questions.status === "ready" && questions.value.coverage === "ready"}
          questionDeliveries={
            row.entry.item.type === "agentMessage" && row.entry.item.questions
              ? questionDeliveries(conversation.rows, row.entry.item.id)
              : undefined
          }
        />
      </div>
    );
  };
  const actions = useCallback(async (event: { target: EventTarget | null; preventDefault(): void }) => {
    const target = event.target as HTMLElement;
    const link = hostLink(target);
    if (link) {
      event.preventDefault();
      setFile(link);
      return;
    }
    await codeBlockAction(target);
  }, []);
  useEffect(() => {
    const element = ref.current;
    if (!element) return;
    const handler = (event: MouseEvent) => {
      void actions(event).catch((error) => workspace.report(error));
    };
    element.addEventListener("click", handler);
    return () => element.removeEventListener("click", handler);
  }, [actions, workspace]);
  const visualCatalog = useMemo(
    () => (viewer ? buildVisualCatalog(conversation.rows, visualCatalogComplete(conversation)) : undefined),
    [viewer, conversation],
  );
  const loadedEntry = viewer && visualCatalog?.visuals.find((visual) => visual.title === viewer.title);
  const viewerEntry =
    viewer &&
    (loadedEntry && viewer.selection !== "latest" && !loadedEntry.versions.includes(viewer.selection)
      ? { ...loadedEntry, versions: [viewer.selection, ...loadedEntry.versions] }
      : (loadedEntry ??
        (viewer.selection !== "latest"
          ? {
              title: viewer.title,
              latestDigest: viewer.selection,
              versionCount: 1,
              versions: [viewer.selection],
            }
          : undefined)));
  return (
    <VisualViewerContext.Provider value={openVisual}>
      <div className="transcript-shell">
        {viewer && viewerEntry && (
          <VisualViewer
            key={`${identity}:${viewer.title}`}
            address={conversation.address}
            entry={viewerEntry}
            complete={visualCatalog?.isComplete ?? false}
            selection={viewer.selection}
            select={(selection) => setViewer({ title: viewer.title, selection })}
            close={closeViewer}
          />
        )}
        {gallery && (
          <PhotoGallery
            key={`${identity}:${gallery.group.id}`}
            images={photoImages}
            group={gallery.group}
            hostId={gallery.hostId}
            cwd={gallery.cwd}
            start={gallery.start}
            close={closeGallery}
          />
        )}
        {finding && (
          <FindBar
            find={{ ...finding, count: matches.length, index: matchIndex }}
            setQuery={(query) => setFinding((current) => current && { ...current, query })}
            move={moveMatch}
            close={closeFind}
          />
        )}
        {file && (
          <FilePreview
            key={`${hostId}:${file.path}`}
            path={file.path}
            hostId={hostId}
            cwd={conversation.header.cwd}
            line={file.line}
            close={closeFile}
          />
        )}
        <div
          ref={ref}
          className="transcript"
          onScroll={() => {
            const element = ref.current;
            if (!element) return;
            if (element.scrollTop !== lastTop.current)
              edge.current = element.scrollTop < lastTop.current ? "older" : "newer";
            lastTop.current = element.scrollTop;
            anchored.current =
              !conversation.newer && element.scrollHeight - element.scrollTop - element.clientHeight < 90;
            setAway(!anchored.current || Boolean(conversation.newer));
            demand();
          }}
        >
          <div className="transcript-content">
            {(conversation.older || conversation.historyReloadRequired) && (
              <button
                type="button"
                className="older-button"
                disabled={Boolean(conversation.historyLoading)}
                onClick={() => page("older")}
              >
                {conversation.historyLoading === "older"
                  ? "Loading earlier messages…"
                  : "Load earlier messages"}
              </button>
            )}
            {conversation.historyError && (
              <div className="inline-error">
                <AlertCircle size={17} />
                <span>{conversation.historyError}</span>
                <button
                  type="button"
                  onClick={() => run(() => workspace.loadConversation(conversation.address))}
                >
                  Refresh history
                </button>
              </div>
            )}
            {conversation.status === "loading" && (
              <p className="subtle loading">Reading this conversation…</p>
            )}
            {conversation.error && (
              <div className="inline-error">
                <AlertCircle size={17} />
                <span>{conversation.error}</span>
                <button
                  type="button"
                  onClick={() => run(() => workspace.loadConversation(conversation.address))}
                >
                  Refresh
                </button>
              </div>
            )}
            {segments.flatMap((segment, index) => {
              const turnId = segmentTurn(segment);
              const last = turnId && lastSegment.get(turnId) === index;
              const outcome = last ? outcomes.get(turnId) : undefined;
              const changeRow = last ? changeRows.get(turnId) : undefined;
              const change =
                turnId && firstSegment.get(turnId) === index ? conversation.switches.get(turnId) : undefined;
              const inline =
                segment.kind === "row" &&
                segment.row.entry.item.type === "agentMessage" &&
                !segment.row.entry.item.questions;
              return [
                ...(change && turnId
                  ? [<HarnessSwitchDivider key={`switch-${turnId}`} change={change} />]
                  : []),
                segment.kind === "timeline" ? (
                  <div
                    key={segment.rows[0]?.entry.item.id ?? "live"}
                    data-transcript-anchor={segment.rows[0]?.entry.item.id}
                  >
                    <Timeline
                      failures={failures}
                      rows={segment.rows}
                      live={segment.live}
                      renderRow={renderRow}
                    />
                  </div>
                ) : segment.kind === "photos" ? (
                  <div
                    key={photoGroupAnchor(segment.group)}
                    data-transcript-anchor={photoGroupAnchor(segment.group)}
                  >
                    <PhotoStrip
                      images={photoImages}
                      group={segment.group}
                      hostId={hostId}
                      cwd={conversation.header.cwd}
                      open={(start) =>
                        setGallery({ group: segment.group, hostId, cwd: conversation.header.cwd, start })
                      }
                    />
                  </div>
                ) : segment.kind === "file" ? (
                  <div key={`media-${segment.id}`} data-transcript-anchor={`media-${segment.id}`}>
                    <ViewedFile media={segment.media} hostId={hostId} cwd={conversation.header.cwd} />
                  </div>
                ) : (
                  renderRow(
                    segment.row,
                    segment.reply,
                    segment.visual,
                    segment.placements,
                    inline ? changeRow : undefined,
                  )
                ),
                ...(outcome && turnId
                  ? [<TurnOutcomeRow key={`outcome-${turnId}`} outcome={outcome} />]
                  : []),
                ...(!inline && changeRow ? [changeRow] : []),
              ];
            })}
            {conversation.requests.map((request) => (
              <ApprovalCard key={request.id} request={request} />
            ))}
            {conversation.activeTurnId === undefined && conversation.status === "ready" && (
              <div className="subtle activity-unknown">
                Turn status unavailable{" "}
                <button
                  type="button"
                  className="text-button"
                  onClick={() => run(() => workspace.loadConversation(conversation.address))}
                >
                  Refresh
                </button>
              </div>
            )}
            {conversation.newer && (
              <button
                type="button"
                className="older-button"
                disabled={Boolean(conversation.historyLoading)}
                onClick={() => page("newer")}
              >
                {conversation.historyLoading === "newer" ? "Loading newer messages…" : "Load newer messages"}
              </button>
            )}
            <div className="transcript-bottom" />
          </div>
        </div>
        {(away || conversation.newer) && (
          <button
            type="button"
            className="jump-latest"
            onClick={() =>
              run(async () => {
                edge.current = undefined;
                anchor.current = undefined;
                if (conversation.newer || conversation.historyReloadRequired)
                  await workspace.loadConversation(conversation.address);
                if (previous.current !== identity) return;
                anchored.current = true;
                setAway(false);
                ref.current?.scrollTo({
                  top: ref.current.scrollHeight,
                  behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "instant" : "smooth",
                });
              })
            }
          >
            <ArrowDown size={16} />
            Latest
          </button>
        )}
      </div>
    </VisualViewerContext.Provider>
  );
}

const segmentTurn = (segment: Segment) =>
  segment.kind === "timeline"
    ? segment.rows.at(-1)?.entry.turnId
    : segment.kind === "photos"
      ? segment.group.turnId
      : segment.row.entry.turnId;

function TurnOutcomeRow({ outcome }: { outcome: TurnOutcome }) {
  return (
    <p className={`turn-outcome ${outcome.kind}`}>
      {outcome.kind === "failed" ? <TriangleAlert size={14} /> : <MessageSquareDashed size={14} />}
      <span>{outcome.text}</span>
    </p>
  );
}
