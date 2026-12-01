import {
  Check,
  ChevronDown,
  Circle,
  Code2,
  File,
  Folder,
  GitBranch,
  GitCompareArrows,
  Globe,
  MessageCircle,
  Search,
  Terminal,
} from "lucide-react";
import { memo, useRef } from "react";
import type { Address, QuestionRecord, VisualPublication } from "../../../protocol/boundary";
import type { Row } from "../../../workspace/conversation-session";
import { userMessageCopyText, userMessageText } from "../../../workspace/user-message-text";
import { useContextMenu } from "../../design-system/context-menu";
import { downloadFile } from "../../files/download";
import { basename } from "../../formatting";
import { useRun, useWorkspace } from "../../workspace-context";
import { SpeakButton } from "../media";
import { QuestionCard } from "../questions/question-card";
import type { CompactionPhase } from "../transcript/compaction";
import { CompactionDivider } from "../transcript/compaction-divider";
import { MarkdownBlock } from "../transcript/markdown-block";
import { PublishedVisual } from "../transcript/published-visual";
import { CopyButton } from "./copy-button";
import { Diff } from "./diff";
import { ForkReply } from "./fork-reply";
import { HostAttachment } from "./host-attachment";
import { InlineImage } from "./inline-image";
import { MessageMenu } from "./message-menu";
import { UserText } from "./user-text";

export const MessageRow = memo(function MessageRow({
  row,
  reply,
  countChanges,
  address,
  cwd,
  question,
  questionReady,
  visual,
  compaction,
}: {
  row: Row;
  compaction?: CompactionPhase;
  reply: boolean;
  countChanges: boolean;
  address: Address;
  cwd: string;
  question?: QuestionRecord;
  questionReady: boolean;
  visual?: VisualPublication & { earlier: boolean };
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const menu = useContextMenu<true>();
  const rendered = useRef<HTMLDivElement>(null);
  const hostId = address.hostId;
  const item = row.entry.item;
  const menuTriggers = {
    ...menu.triggerProps(true),
    onClickCapture(event: { preventDefault(): void; stopPropagation(): void }) {
      if (!menu.consumeHold()) return;
      event.preventDefault();
      event.stopPropagation();
    },
  };
  const forkFromHere = () => workspace.forkFrom(address, row.entry.turnId);
  const countChangesFromHere = () =>
    workspace.selectChangesView(address, { kind: "since", turnId: row.entry.turnId, boundary: "end" });
  if (visual)
    return visual.earlier ? (
      <p className="agent-label">{visual.title} · earlier version</p>
    ) : (
      <PublishedVisual visual={visual} address={address} />
    );
  if (item.type === "hookPrompt") return null;
  if (item.type === "userMessage") {
    const copyText = item.content
      .flatMap((input) => (input.type === "text" ? [userMessageCopyText(userMessageText(input.text))] : []))
      .join("\n\n");
    return (
      <>
        <article className="user-row" {...menuTriggers}>
          <div className="user-bubble">
            {item.content.map((input, index) =>
              input.type === "text" ? (
                <UserText key={`part:${index}`} text={input.text} hostId={hostId} cwd={cwd} />
              ) : input.type === "localImage" ||
                input.type === "localAudio" ||
                input.type === "mention" ||
                input.type === "skill" ? (
                <HostAttachment key={`part:${index}`} path={input.path} hostId={hostId} cwd={cwd} />
              ) : input.type === "image" &&
                "url" in input &&
                /^data:image\/(png|jpeg|gif|webp);base64,/.test(input.url) ? (
                <InlineImage key={`part:${index}`} src={input.url} name="Attachment" />
              ) : (
                <span className="attachment-link" key={`part:${index}`}>
                  <File size={15} />
                  {input.type}
                </span>
              ),
            )}
          </div>
          <div className="message-actions">
            <CopyButton label="Copy message" text={copyText} />
          </div>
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
              {row.steer && row.delivery === "uncertain" && (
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
          }}
        />
      </>
    );
  }
  if (item.type === "agentMessage" || item.type === "plan") {
    if (item.type === "agentMessage" && item.delivery === "async" && item.questions)
      return question ? (
        <QuestionCard record={question} ready={questionReady} />
      ) : (
        <article className="question-unavailable">
          <MessageCircle size={17} />
          <span>{item.text || "Agent question"}</span>
          <button type="button" onClick={() => run(() => workspace.refreshQuestions())}>
            Refresh question status
          </button>
        </article>
      );
    const complete = item.type === "agentMessage" && row.entry.isComplete === true;
    return (
      <>
        <article
          className={`agent-row ${item.type === "agentMessage" && item.phase === "commentary" ? "commentary" : ""}`}
          {...menuTriggers}
        >
          {item.type === "plan" && <div className="agent-label">Plan</div>}
          <div className="markdown" ref={rendered}>
            {row.markdown?.blocks.length ? (
              row.markdown.blocks.map((html, index) => (
                <MarkdownBlock
                  key={`part:${index}`}
                  html={html}
                  complete={row.entry.isComplete === true}
                  hostId={hostId}
                  cwd={cwd}
                />
              ))
            ) : (
              <p className="raw-message">{item.text}</p>
            )}
            {row.markdown?.error && <p className="error">{row.markdown.error}</p>}
          </div>
          {item.type === "agentMessage" && row.entry.isComplete === true && (
            <div className="message-actions">
              <CopyButton text={item.text} label="Copy message" />
              <SpeakButton id={`${hostId}:${item.id}`} text={item.text} />
              {reply && <ForkReply address={address} turnId={row.entry.turnId} />}
              {countChanges && (
                <button
                  type="button"
                  className="icon-button"
                  aria-label="Count changes from here"
                  title="Count changes from here"
                  onClick={() => run(countChangesFromHere)}
                >
                  <GitCompareArrows size={15} />
                </button>
              )}
            </div>
          )}
        </article>
        <MessageMenu
          surface={menu.surface}
          open={menu.subject === true}
          actions={{
            text: item.text,
            ...(row.markdown?.blocks.length ? { rendered } : {}),
            ...(complete && reply ? { forkFromHere } : {}),
            ...(complete && countChanges ? { countChanges: countChangesFromHere } : {}),
          }}
        />
      </>
    );
  }
  if (item.type === "reasoning") {
    const thoughts = [...item.summary, ...item.content].map((text) => text.trim()).filter(Boolean);
    if (!thoughts.length) return null;
    return (
      <details className="reasoning-row">
        <summary>
          <Circle size={13} />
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
  if (item.type === "commandExecution")
    return (
      <details className={`tool-row ${item.status === "failed" ? "failed" : ""}`}>
        <summary>
          <Terminal size={15} />
          <code>{item.command}</code>
          {item.status === "inProgress" ? <span className="working-dot" /> : <Check size={14} />}
          <ChevronDown size={13} />
        </summary>
        <div className="tool-content">
          <div className="tool-meta">
            <Folder size={12} />
            {item.cwd}
            {item.exitCode != null && <span>Exit {item.exitCode}</span>}
          </div>
          <pre>{item.aggregatedOutput ?? "Output unavailable"}</pre>
        </div>
      </details>
    );
  if (item.type === "fileChange")
    return (
      <details className="tool-row file-change">
        <summary>
          <GitBranch size={15} />
          <span>
            {item.changes.length} {item.changes.length === 1 ? "file changed" : "files changed"}
          </span>
          <span className="tool-path">{item.changes[0] ? basename(item.changes[0].path) : ""}</span>
          <ChevronDown size={13} />
        </summary>
        <div className="tool-content">
          {item.changes.map((change) => (
            <div key={change.path}>
              <button
                type="button"
                className="file-path"
                onClick={() => run(() => downloadFile(hostId, change.path, cwd))}
              >
                <File size={13} />
                {change.path}
              </button>
              <Diff text={change.diff ?? ""} />
            </div>
          ))}
        </div>
      </details>
    );
  if (item.type === "mcpToolCall" || item.type === "dynamicToolCall")
    return (
      <details className="tool-row">
        <summary>
          <Globe size={15} />
          <span>
            {item.type === "mcpToolCall" ? `${item.server} / ` : item.namespace ? `${item.namespace} / ` : ""}
            {item.tool}
          </span>
          <span className="tool-path">{item.status}</span>
          <ChevronDown size={13} />
        </summary>
        <div className="tool-content">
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
        </div>
      </details>
    );
  if (item.type === "contextCompaction")
    return <CompactionDivider phase={compaction ?? { kind: "completed" }} address={address} />;
  if (item.type === "webSearch")
    return (
      <details className="tool-row">
        <summary>
          <Search size={15} />
          <span>Search the web</span>
          <code>{item.query}</code>
          <ChevronDown size={13} />
        </summary>
        <pre>{JSON.stringify(item.action, null, 2)}</pre>
      </details>
    );
  if (item.type === "imageGeneration")
    return (
      <div className="agent-row">
        <p>Image generation · {item.status}</p>
        {item.result.startsWith("data:image/") ? (
          <InlineImage src={item.result} name="Generated image" />
        ) : item.savedPath ? (
          <HostAttachment path={item.savedPath} hostId={hostId} cwd={cwd} />
        ) : (
          <pre>{item.result}</pre>
        )}
      </div>
    );
  if (item.type === "collabAgentToolCall" || item.type === "subAgentActivity")
    return (
      <details className="tool-row">
        <summary>
          <GitBranch size={15} />
          <span>{item.type === "collabAgentToolCall" ? item.tool : item.kind}</span>
          <ChevronDown size={13} />
        </summary>
        <div className="tool-content">
          {(item.type === "collabAgentToolCall" ? item.receiverThreadIds : [item.agentThreadId]).map(
            (threadId) => (
              <button
                type="button"
                className="attachment-link"
                key={threadId}
                onClick={() => run(() => workspace.openAgentConversation({ ...address, threadId }, address))}
              >
                <GitBranch size={15} />
                {item.type === "subAgentActivity" ? item.agentPath : threadId}
              </button>
            ),
          )}
        </div>
      </details>
    );
  return (
    <details className="tool-row">
      <summary>
        <Code2 size={15} />
        <span>{item.type === "unknown" ? item.wireType : item.type}</span>
        <ChevronDown size={13} />
      </summary>
      <pre>{JSON.stringify(item.type === "unknown" ? item.payload : item, null, 2)}</pre>
    </details>
  );
});
