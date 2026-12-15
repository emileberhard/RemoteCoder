import { ArrowDownLeft, ChevronDown, CornerUpLeft } from "lucide-react";
import { type AgentInput, agentText } from "../../../protocol/agent-input";
import type { Address } from "../../../protocol/boundary";
import { useRun, useWorkspace } from "../../workspace-context";
import { CopyButton } from "./copy-button";

export function AgentInputRow({
  input,
  address,
  original,
}: {
  input: AgentInput;
  address: Address;
  original: string;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const sender = workspace.agentSender(input.sender);
  const callback = sender?.address.hostId === address.hostId && sender.address.threadId === address.threadId;
  const name = callback ? "Callback" : sender?.title || "Agent";
  const text = agentText(input);
  const preview = text.trimStart().split(/\r?\n/, 1)[0];
  const completion = input.kind === "completion" ? input : undefined;
  const status = completion
    ? { completed: "Completed", failed: "Failed", stopped: "Stopped" }[completion.outcome]
    : input.kind === "notice"
      ? "Pending"
      : undefined;
  return (
    <details className="agent-input">
      <summary aria-label={[name, status, preview].filter(Boolean).join(", ")}>
        {callback ? <CornerUpLeft size={15} /> : <ArrowDownLeft size={15} />}
        <strong>{status ?? name}</strong>
        <span>{preview}</span>
        <ChevronDown size={14} />
      </summary>
      {completion?.reason && <div>{completion.reason}</div>}
      {completion?.effects && (
        <div>{completion.effects === "mayHaveRun" ? "Work may have run" : "Work did not start"}</div>
      )}
      {completion?.result.state === "unavailable" && <div>Result unavailable</div>}
      <div>{text}</div>
      {completion?.result.state === "available" && completion.result.truncated && (
        <small>Preview truncated</small>
      )}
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
      {original !== text && (
        <details>
          <summary>Original input</summary>
          <code>{original}</code>
        </details>
      )}
    </details>
  );
}
