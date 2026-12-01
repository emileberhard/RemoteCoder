import { AlertTriangle, Search } from "lucide-react";
import { useMemo, useState } from "react";
import type { Address } from "../../protocol/boundary";
import { failure } from "../../workspace/load-state";
import { Dialog } from "../design-system/dialog";
import { useWorkspace } from "../workspace-context";
import { ClusterCoverageStrip } from "./cluster-coverage-strip";

export function AgentPlacementDialog({ agent, close }: { agent: Address; close(): void }) {
  const workspace = useWorkspace();
  const [query, setQuery] = useState("");
  const [moving, setMoving] = useState(false);
  const [error, setError] = useState<string>();
  const candidates = useMemo(() => workspace.agentParentCandidates(agent, query), [workspace, agent, query]);
  const move = async (parent: Address) => {
    setMoving(true);
    setError(undefined);
    try {
      await workspace.moveAgent(agent, parent);
      close();
    } catch (reason) {
      setError(failure(reason));
      setMoving(false);
    }
  };
  return (
    <Dialog title="Move under…" close={close}>
      <div className="agent-placement">
        <label className="search">
          <Search size={15} aria-hidden="true" />
          <input
            type="search"
            aria-label="Search agents"
            placeholder="Search agents"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
          />
        </label>
        <ClusterCoverageStrip coverage={workspace.agentCoverage} />
        {error && (
          <p className="roster-note">
            <AlertTriangle size={13} aria-hidden="true" />
            <span>{error}</span>
          </p>
        )}
        <div className="agent-placement-list">
          {candidates.map((candidate) => (
            <button
              key={`${candidate.address.hostId}\u0000${candidate.address.threadId}`}
              type="button"
              className="history-row"
              disabled={moving}
              onClick={() => void move(candidate.address)}
            >
              <span className="history-row-content">
                <span className="history-title">{candidate.title}</span>
                <span className="history-meta">{candidate.hostName}</span>
              </span>
            </button>
          ))}
        </div>
      </div>
    </Dialog>
  );
}
