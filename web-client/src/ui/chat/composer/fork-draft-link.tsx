import { GitBranch } from "lucide-react";
import type { ExecutionTarget } from "../../../execution-context";
import type { Draft } from "../../../workspace/composer-draft-store";
import { useRun, useWorkspace } from "../../workspace-context";

export function ForkDraftLink({ draft, target }: { draft: Draft; target?: ExecutionTarget }) {
  const workspace = useWorkspace();
  const run = useRun();
  const fork = draft.forkPoint;
  if (!fork || !target || workspace.selectedConversation) return null;
  return (
    <button
      type="button"
      className="fork-draft-link"
      title="Open the original conversation"
      onClick={() => run(() => workspace.selectConversation({ ...target, threadId: fork.threadId }))}
    >
      <GitBranch size={14} />
      Fork draft
    </button>
  );
}
