import {
  AudioLines,
  ChevronDown,
  Download,
  Ellipsis,
  File,
  Folder,
  Maximize2,
  MessageCircleQuestion,
  SquarePen,
  Users,
} from "lucide-react";
import { memo, useMemo, useRef, useState } from "react";
import { playbackClientIds } from "../../../platform/dictation-playback";
import {
  type Address,
  addressKey,
  type DictationDelivery,
  type QuestionRecord,
} from "../../../protocol/boundary";
import type { Row } from "../../../workspace/conversation-session";
import { userInputText } from "../../../workspace/sent-prompt-recall";
import { displayDeliveries } from "../../../workspace/submission-input";
import { userMessageCopyText, userMessageText } from "../../../workspace/user-message-text";
import { useContextMenu } from "../../design-system/context-menu";
import { Dialog } from "../../design-system/dialog";
import { IconButton } from "../../design-system/icon-button";
import { Menu, MenuItem } from "../../design-system/menu";
import { downloadFile } from "../../files/download";
import { useRun, useWorkspace } from "../../workspace-context";
import { SpeakMenuItem } from "../media";
import { QuestionCard } from "../questions/question-card";
import type { QuestionDelivery } from "../questions/question-flow";
import type { CompactionPhase } from "../transcript/compaction";
import { CompactionDivider } from "../transcript/compaction-divider";
import type { EditBase } from "../transcript/fork-points";
import { MarkdownBlock } from "../transcript/markdown-block";
import { PublishedVisual } from "../transcript/published-visual";
import { timelineEvent } from "../transcript/timeline-event";
import { TimelineEventRow } from "../transcript/timeline-event-row";
import type { PlacedVisual } from "../transcript/timeline-segments";
import { exportVisual, useOpenVisual, VisualCaption } from "../visual/visual-viewer";
import { InputRow } from "./agent-input-row";
import { CopyButton } from "./copy-button";
import { Diff } from "./diff";
import { ForkReply } from "./fork-reply";
import { adjacentRuns, HostAttachment, sentPhoto } from "./host-attachment";
import { InlineImage } from "./inline-image";
import { MessageMenu, MessageOptions } from "./message-menu";
import { renderedPlainText } from "./rendered-plain-text";
import { SentRecordings } from "./sent-recording";
import { UserText } from "./user-text";

const inlineImage = /^data:image\/(png|jpeg|gif|webp);base64,/;
type UserInput = Extract<Row["entry"]["item"], { type: "userMessage" }>["content"][number];
const isSentPhoto = (input: UserInput) =>
  input.type === "localImage" ||
  input.type === "localAudio" ||
  input.type === "mention" ||
  input.type === "skill"
    ? sentPhoto(input.path)
    : input.type === "image" && "url" in input && inlineImage.test(input.url);

export const MessageRow = memo(function MessageRow({
  row,
  reply,
  countChanges,
  address,
  cwd,
  question,
  questionReady,
  visual,
  placements,
  compaction,
  edit,
  forkItem = false,
  questionDeliveries = [],
  changeRow,
}: {
  changeRow?: React.ReactNode;
  row: Row;
  questionDeliveries?: readonly QuestionDelivery[];
  edit?: EditBase;
  forkItem?: boolean;
  compaction?: CompactionPhase;
  reply: boolean;
  countChanges: boolean;
  address: Address;
  cwd: string;
  question?: QuestionRecord;
  questionReady: boolean;
  visual?: PlacedVisual;
  placements?: Map<number, PlacedVisual>;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const menu = useContextMenu<true>();
  const openVisual = useOpenVisual();
  const [deliveryDetail, setDeliveryDetail] = useState<DictationDelivery>();
  const rendered = useRef<HTMLDivElement>(null);
  const hostId = address.hostId;
  const item = row.entry.item;
  const primaryId = item.type === "userMessage" ? item.clientId : undefined;
  const mergedIds = item.type === "userMessage" ? item.mergedClientIds : undefined;
  const clientIds = useMemo(() => playbackClientIds(primaryId, mergedIds), [primaryId, mergedIds]);
  const menuTriggers = {
    ...menu.triggerProps(true),
    onClickCapture(event: { preventDefault(): void; stopPropagation(): void }) {
      if (!menu.consumeHold()) return;
      event.preventDefault();
      event.stopPropagation();
    },
  };
  const forkFromHere = () =>
    reply
      ? workspace.forkFrom(address, row.entry.turnId)
      : workspace.forkFrom(address, row.entry.turnId, item.id);
  const countChangesFromHere = () =>
    workspace.selectChangesView(address, { kind: "since", turnId: row.entry.turnId, boundary: "end" });
  const displayVisual = (visual: PlacedVisual) => (
    <div key={visual.marker} data-placed-visual="">
      {visual.earlier ? (
        <div className="agent-row">
          <VisualCaption
            address={address}
            title={visual.title}
            digest={visual.digest}
            selection={visual.digest}
            earlier
          />
        </div>
      ) : (
        <PublishedVisual visual={visual} address={address} />
      )}
    </div>
  );
  if (visual) return displayVisual(visual);
  if (item.type === "userMessage") {
    const projection = item.rcInput;
    if (projection?.kind === "agent")
      return <InputRow input={projection} address={address} original={userInputText(item.content)} />;
    const mixed = item.content.some((input) => input.type === "rcDictation");
    const display = mixed
      ? [
          { type: "text" as const, text: userInputText(item.content), text_elements: [] },
          ...item.content.filter((input) => input.type !== "text" && input.type !== "rcDictation"),
        ]
      : item.content;
    const copyText = projection
      ? userInputText(item.content)
      : display
          .flatMap((input) =>
            input.type === "text" ? [userMessageCopyText(userMessageText(input.text))] : [],
          )
          .join("\n\n");
    const editAsFork = edit ? () => workspace.editAsFork(address, edit.text, edit.lastTurnId) : undefined;
    const settled = row.delivery === undefined || row.delivery === "admitted";
    const dictationDelivery = displayDeliveries(
      item.rcDictationDelivery,
      !row.delivery || row.delivery === "admitted" ? row.dictationFallbacks : undefined,
    );
    const playable =
      (!row.delivery || row.delivery === "admitted") &&
      clientIds.length > 0 &&
      Boolean(mixed || row.dictationRefs?.length || item.rcDictationDelivery?.length);
    const plain =
      !projection && display.length === 1 && display[0]?.type === "text"
        ? userMessageText(display[0].text)
        : undefined;
    const standaloneTranscript =
      plain?.body &&
      !plain.inline &&
      !plain.pasted.length &&
      !plain.filePaths.length &&
      !plain.visualContexts.length &&
      !plain.questionReplies
        ? plain.body
        : undefined;
    const content = projection
      ? null
      : adjacentRuns(
          display.map((input, index) => ({ input, index })),
          ({ input }) => isSentPhoto(input),
        ).map((run) => {
          const parts = run.items.map(({ input, index }) =>
            input.type === "text" ? (
              <UserText key={`part:${index}`} text={input.text} hostId={hostId} cwd={cwd} />
            ) : input.type === "localImage" ||
              input.type === "localAudio" ||
              input.type === "mention" ||
              input.type === "skill" ? (
              <HostAttachment key={`part:${index}`} path={input.path} hostId={hostId} cwd={cwd} />
            ) : input.type === "image" && "url" in input && inlineImage.test(input.url) ? (
              <InlineImage key={`part:${index}`} src={input.url} name="Attachment" />
            ) : (
              <span className="attachment-link" key={`part:${index}`}>
                <File size={15} />
                {input.type}
              </span>
            ),
          );
          return run.matches && run.items.length > 1 ? (
            <div className="sent-photos" key={`photos:${run.items[0]?.index}`}>
              {parts}
            </div>
          ) : (
            parts
          );
        });
    return (
      <>
        <article className="user-row" {...menuTriggers}>
          {projection ? (
            <InputRow input={projection} address={address} original={copyText} />
          ) : (
            <div className="user-bubble">
              {playable ? (
                <SentRecordings
                  key={JSON.stringify([
                    addressKey(address),
                    address.enrollment?.generation,
                    clientIds,
                    row.dictationRefs,
                  ])}
                  address={address}
                  clientIds={clientIds}
                  standaloneTranscript={standaloneTranscript}
                >
                  {content}
                </SentRecordings>
              ) : (
                content
              )}
              {dictationDelivery.map((delivery) => {
                const label = delivery.mode === "text" ? "Sent as text" : "Dictation audio";
                const title =
                  dictationDelivery.length > 1 ? `Dictation ${delivery.ordinal + 1} · ${label}` : label;
                return (
                  <button
                    key={delivery.ordinal}
                    type="button"
                    className="attachment-link"
                    onClick={() => setDeliveryDetail(delivery)}
                  >
                    {delivery.mode !== "text" && <AudioLines size={14} aria-hidden="true" />}
                    {title}
                  </button>
                );
              })}
            </div>
          )}
          {settled && (copyText.trim() || editAsFork) && (
            <div className="message-actions">
              {copyText.trim() && <CopyButton label="Copy message" text={copyText} />}
              {editAsFork && (
                <IconButton label="Edit as Fork" onClick={() => run(editAsFork)}>
                  <SquarePen size={15} />
                </IconButton>
              )}
            </div>
          )}
          {deliveryDetail && (
            <Dialog
              title={`Dictation ${deliveryDetail.ordinal + 1}`}
              close={() => setDeliveryDetail(undefined)}
            >
              <p>
                {deliveryDetail.mode === "audio"
                  ? "Audio attached"
                  : deliveryDetail.mode === "file"
                    ? "Audio linked as a file"
                    : "Sent as text"}
              </p>
              {deliveryDetail.reason && <p>{deliveryDetail.reason}</p>}
            </Dialog>
          )}
          {row.delivery && (row.delivery !== "admitted" || row.steer) && (
            <div className={`delivery ${row.delivery}`}>
              {row.delivery === "sending" && !row.steer
                ? "Sending…"
                : row.delivery === "sending" || row.delivery === "admitted"
                  ? "Steer pending"
                  : row.delivery === "failed"
                    ? "Not sent"
                    : "Unconfirmed"}
              {row.error && <span>{row.error}</span>}
              {row.steer &&
                (row.delivery === "uncertain" ||
                  (row.delivery === "failed" && workspace.canRestoreSteer(address, item.id))) && (
                  <button
                    type="button"
                    className="delivery-action"
                    onClick={() => run(async () => workspace.restoreSteer(address, item.id))}
                  >
                    Move to composer
                  </button>
                )}
            </div>
          )}
        </article>
        <MessageMenu
          surface={menu.surface}
          open={menu.subject === true}
          actions={{
            text: copyText,
            ...(row.delivery === "failed" ? { remove: () => workspace.removeNotSent(address, item.id) } : {}),
            editAsFork,
          }}
        />
      </>
    );
  }
  if (item.type === "agentMessage" || item.type === "plan") {
    if (item.type === "agentMessage" && item.delivery === "async" && item.questions)
      return question ? (
        <QuestionCard record={question} ready={questionReady} deliveries={questionDeliveries} />
      ) : (
        <article className="question-unavailable">
          <MessageCircleQuestion size={17} />
          <span>{item.text || "Agent question"}</span>
          <button type="button" onClick={() => run(() => workspace.refreshQuestions())}>
            Refresh question status
          </button>
        </article>
      );
    const text = placements?.size ? (row.markdown?.visualProse ?? item.text) : item.text;
    const complete = item.type === "agentMessage" && row.entry.isComplete === true;
    const placed = placements ? [...placements.values()] : [];
    const exportPage = !text && placed.length === 1 ? placed[0] : undefined;
    const actions = {
      text,
      rendered: text && row.markdown?.blocks.length ? rendered : undefined,
      forkFromHere: complete && (reply || forkItem) ? forkFromHere : undefined,
      countChanges: complete && countChanges ? countChangesFromHere : undefined,
    };
    const ready = !item.text.includes("](rc-visual:") || row.markdown?.revision === row.revision;
    return (
      <>
        <article
          className={`agent-row ${item.type === "agentMessage" && item.phase === "commentary" ? "commentary" : ""}`}
          {...(text || actions.forkFromHere || actions.countChanges ? menuTriggers : {})}
        >
          {item.type === "plan" && <div className="agent-label">Plan</div>}
          <div className="markdown" ref={rendered}>
            {row.markdown?.blocks.length ? (
              row.markdown.blocks.map((html, index) => {
                if (typeof html !== "string") {
                  const visual = placements?.get(index);
                  return visual ? displayVisual(visual) : null;
                }
                return (
                  <MarkdownBlock
                    key={`part:${index}`}
                    html={html}
                    complete={row.entry.isComplete === true}
                    hostId={hostId}
                    cwd={cwd}
                  />
                );
              })
            ) : item.text.includes("](rc-visual:") ? null : (
              <p className="raw-message">{item.text}</p>
            )}
            {row.markdown?.error && <p className="error">{row.markdown.error}</p>}
          </div>
          {changeRow}
          {complete && ready && (text || placed.length > 0) && (
            <div className="message-actions" data-visual={placed.length > 0 || undefined}>
              {actions.forkFromHere && (
                <ForkReply address={address} turnId={row.entry.turnId} itemId={reply ? undefined : item.id} />
              )}
              {text && (
                <CopyButton
                  text={() => (rendered.current ? renderedPlainText(rendered.current) || text : text)}
                  label="Copy message"
                />
              )}
              {exportPage && (
                <IconButton
                  label="Export HTML"
                  onClick={() => exportVisual(hostId, exportPage.title, exportPage.digest)}
                >
                  <Download size={15} />
                </IconButton>
              )}
              <Menu label="More" icon={<Ellipsis size={15} />} align="start">
                <MessageOptions actions={actions} />
                {text && <SpeakMenuItem id={`${hostId}:${item.id}`} text={text} />}
                {placed.map((page) => (
                  <MenuItem
                    key={page.marker}
                    icon={<Maximize2 size={15} />}
                    disabled={!openVisual}
                    onSelect={() => openVisual?.(page.title, page.digest)}
                  >
                    {placed.length === 1 ? "Open Visual" : page.title}
                  </MenuItem>
                ))}
              </Menu>
            </div>
          )}
        </article>
        <MessageMenu surface={menu.surface} open={menu.subject === true} actions={actions} />
      </>
    );
  }
  if (item.type === "reasoning") {
    const thoughts = [...item.summary, ...item.content].map((text) => text.trim()).filter(Boolean);
    if (!thoughts.length) return null;
    return (
      <details className="reasoning-row">
        <summary>
          <span>Thinking</span>
          <span className="reasoning-preview">
            {thoughts[0]?.split("\n")[0]?.replace(/^\*\*(.+?)\*\*$/, "$1")}
          </span>
          <ChevronDown size={13} />
        </summary>
        <div>
          {thoughts.map((text, index) => (
            <p key={`part:${index}`}>{text}</p>
          ))}
        </div>
      </details>
    );
  }
  const openAgent = (threadId: string) =>
    run(() => workspace.openAgentConversation({ ...address, threadId }, address));
  const event = timelineEvent(item);
  if (item.type === "hookPrompt" && !event) return null;
  if (item.type === "commandExecution" && event)
    return (
      <TimelineEventRow row={row} event={event} durationMs={item.durationMs}>
        <div className="tool-meta">
          <Folder size={12} />
          {item.cwd}
          {item.exitCode != null && <span>Exit {item.exitCode}</span>}
        </div>
        <pre>{item.aggregatedOutput ?? "Output unavailable"}</pre>
      </TimelineEventRow>
    );
  if (item.type === "fileChange" && event && item.changes.length)
    return item.changes.map((change, index) => (
      <TimelineEventRow
        key={JSON.stringify([change.path, index])}
        row={row}
        event={timelineEvent({ ...item, changes: [change] }) ?? event}
      >
        <button
          type="button"
          className="file-path"
          onClick={() => run(() => downloadFile(hostId, change.path, cwd))}
        >
          <File size={13} />
          {change.path}
        </button>
        {change.diff == null ? <p className="subtle">Diff unavailable</p> : <Diff text={change.diff} />}
      </TimelineEventRow>
    ));
  if ((item.type === "mcpToolCall" || item.type === "dynamicToolCall") && event)
    return (
      <TimelineEventRow row={row} event={event} durationMs={item.durationMs}>
        <pre>{JSON.stringify(item.arguments, null, 2)}</pre>
        {item.type === "mcpToolCall" ? (
          <pre>{item.error?.message ?? JSON.stringify(item.result, null, 2) ?? "Result unavailable"}</pre>
        ) : (
          item.contentItems?.map((content, index) =>
            content.type === "inputText" ? (
              <pre key={`part:${index}`}>{content.text}</pre>
            ) : content.type === "inputImage" && content.imageUrl ? (
              <img
                key={`part:${index}`}
                className="message-image"
                src={content.imageUrl}
                alt="Tool result"
                loading="lazy"
              />
            ) : null,
          )
        )}
      </TimelineEventRow>
    );
  if (item.type === "unknown" && item.wireType === "rcHistoryUnavailable")
    return <p className="muted">This part of the chat is unavailable.</p>;
  if (item.type === "contextCompaction")
    return <CompactionDivider phase={compaction ?? { kind: "completed" }} address={address} />;
  if (item.type === "imageGeneration")
    return (
      <div className="agent-row">
        <p className={item.status === "failed" ? "failed" : undefined}>
          {item.status === "failed" ? "Image generation failed" : "Generated image"}
        </p>
        {item.result.startsWith("data:image/") ? (
          <InlineImage src={item.result} name="Generated image" />
        ) : item.savedPath ? (
          <HostAttachment path={item.savedPath} hostId={hostId} cwd={cwd} />
        ) : (
          <pre>{item.result}</pre>
        )}
      </div>
    );
  if (item.type === "collabAgentToolCall" && event && !event.agentThreadId && item.receiverThreadIds.length)
    return (
      <TimelineEventRow row={row} event={event}>
        {item.receiverThreadIds.map((threadId) => (
          <button
            type="button"
            className="attachment-link"
            key={threadId}
            onClick={() => openAgent(threadId)}
          >
            <Users size={15} />
            {threadId}
          </button>
        ))}
      </TimelineEventRow>
    );
  if (event) return <TimelineEventRow row={row} event={event} openAgent={openAgent} />;
  return (
    <details className="tool-row">
      <summary>
        <span>{item.type === "unknown" ? item.wireType : item.type}</span>
        <ChevronDown size={13} />
      </summary>
      <pre>{JSON.stringify(item.type === "unknown" ? item.payload : item, null, 2)}</pre>
    </details>
  );
});
