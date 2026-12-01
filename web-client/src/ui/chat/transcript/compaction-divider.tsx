import { Ellipsis, RefreshCw } from "lucide-react";
import type { Address } from "../../../protocol/boundary";
import { useRun, useWorkspace } from "../../workspace-context";
import { type CompactionPhase, compactionTitle } from "./compaction";

export function CompactionDivider({ phase, address }: { phase: CompactionPhase; address: Address }) {
  const workspace = useWorkspace();
  const run = useRun();
  const detail =
    phase.kind === "failed"
      ? phase.message
      : phase.kind === "unconfirmed"
        ? phase.statusKnown
          ? "Compaction could not be confirmed."
          : "Refresh to check the result before continuing."
        : undefined;
  return (
    <div className={`compaction ${phase.kind}`} role="status">
      <div className="compaction-title">
        <span />
        {phase.kind === "running" ? (
          <span className="working-dot" />
        ) : phase.kind === "completed" ? (
          <RefreshCw size={12} />
        ) : (
          <Ellipsis size={12} />
        )}
        <strong>{compactionTitle(phase)}</strong>
        <span />
      </div>
      {detail && <p>{detail}</p>}
      {phase.kind === "unconfirmed" && !phase.statusKnown && (
        <button
          type="button"
          className="text-button"
          onClick={() => run(() => workspace.loadConversation(address))}
        >
          <RefreshCw size={12} />
          Refresh status
        </button>
      )}
    </div>
  );
}
