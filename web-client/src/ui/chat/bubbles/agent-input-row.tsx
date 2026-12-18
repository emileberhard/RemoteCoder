import { ArrowDownLeft, ChevronDown, Clock, Code, CornerUpLeft } from "lucide-react";
import { agentText, type ProjectedInput } from "../../../protocol/agent-input";
import type { Address } from "../../../protocol/boundary";
import { useRun, useWorkspace } from "../../workspace-context";
import { CopyButton } from "./copy-button";

export function InputRow({
  input,
  address,
  original,
}: {
  input: ProjectedInput;
  address: Address;
  original: string;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const agent = input.kind === "agent" ? input.agent : undefined;
  const sender = agent && workspace.agentSender(agent.sender);
  const callback = sender?.address.hostId === address.hostId && sender.address.threadId === address.threadId;
  const runs = input.kind === "automation" ? input.runs : undefined;
  const document = input.kind === "xml" ? input : undefined;
  const name = document
    ? `XML · ${document.root}`
    : runs
      ? runs.length === 1
        ? runs[0]?.name
        : `${runs.length} runs`
      : callback
        ? "Callback"
        : sender?.title || "Agent";
  const text = agent && agentText(agent);
  const preview = document?.preview ?? runs?.[0]?.summary ?? text?.trimStart().split(/\r?\n/, 1)[0];
  const completion = agent?.kind === "completion" ? agent : undefined;
  const status = completion
    ? { completed: "Completed", failed: "Failed", stopped: "Stopped" }[completion.outcome]
    : agent?.kind === "notice"
      ? "Pending"
      : undefined;
  const occurrences = new Map<string, number>();
  function key(label: string) {
    const next = (occurrences.get(label) ?? 0) + 1;
    occurrences.set(label, next);
    return `${label}:${next}`;
  }
  return (
    <details className="agent-input">
      <summary aria-label={[name, status, preview].filter(Boolean).join(", ")}>
        {document ? (
          <Code size={15} />
        ) : runs ? (
          <Clock size={15} />
        ) : callback ? (
          <CornerUpLeft size={15} />
        ) : (
          <ArrowDownLeft size={15} />
        )}
        <strong>{status ?? name}</strong>
        <span>{preview}</span>
        <ChevronDown size={14} />
      </summary>
      {completion?.reason && <div>{completion.reason}</div>}
      {completion?.effects && (
        <div>{completion.effects === "mayHaveRun" ? "Work may have run" : "Work did not start"}</div>
      )}
      {completion?.result.state === "unavailable" && <div>Result unavailable</div>}
      {runs?.map((entry) => (
        <div key={key(entry.runId)}>
          {runs.length > 1 && <strong>{entry.name}</strong>}
          <div>{entry.summary}</div>
          <details>
            <summary>Task</summary>
            {entry.task}
          </details>
          <details>
            <summary>Event</summary>
            {entry.event}
          </details>
        </div>
      ))}
      {document?.fields.map((field) => (
        <div key={key(field.label)}>
          <small>{field.label}</small>
          <div>{field.text}</div>
        </div>
      ))}
      {text !== undefined && <div>{text}</div>}
      {completion?.result.state === "available" && completion.result.truncated && (
        <small>Preview truncated</small>
      )}
      {text !== undefined && (
        <footer>
          {!callback && sender && (
            <button
              type="button"
              onClick={() => run(() => workspace.openAgentConversation(sender.address, address))}
            >
              {name} ↗
            </button>
          )}
          <CopyButton text={text} label="Copy message" />
        </footer>
      )}
      {original !== text && (
        <details>
          <summary>Original input</summary>
          <code>{original}</code>
        </details>
      )}
    </details>
  );
}
