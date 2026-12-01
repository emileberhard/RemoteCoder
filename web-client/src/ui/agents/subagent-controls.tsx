import { Eye } from "lucide-react";
import type { Conversation } from "../../workspace/conversation-session";
import { usePendingQuestions } from "../chat/questions/pending-question-bar";
import { useRun, useWorkspace } from "../workspace-context";

export function SubagentControls({ conversation }: { conversation: Conversation }) {
  const workspace = useWorkspace();
  const run = useRun();
  const questions = usePendingQuestions(conversation);
  const model = conversation.header.model;
  return (
    <div className="composer-dock">
      <div className="composer-width">
        <div className="subagent-controls">
          <span className="subagent-model">
            <Eye size={15} aria-hidden="true" />
            {model && <span className="visually-hidden">Read-only subagent, </span>}
            <span>{model ?? "Read-only subagent"}</span>
          </span>
          {questions.pending.length > 0 && (
            <button type="button" onClick={questions.reveal}>
              View Question
            </button>
          )}
          {workspace.subagentContext?.askTarget && (
            <button type="button" onClick={() => run(() => workspace.askAgentParent())}>
              Ask Parent
            </button>
          )}
          {typeof conversation.activeTurnId === "string" && (
            <button type="button" className="danger" onClick={() => run(() => workspace.interrupt())}>
              Stop
            </button>
          )}
        </div>
      </div>
      {questions.presented}
    </div>
  );
}
