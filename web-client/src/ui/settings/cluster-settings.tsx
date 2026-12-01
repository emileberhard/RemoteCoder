import { CircleCheck, Clock, GlobeOff, RotateCw } from "lucide-react";
import { useEffect } from "react";
import type { ClusterMember, ClusterReachability } from "../../workspace/cluster-model";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

const reachability: Record<ClusterReachability, string> = {
  reachable: "Reachable",
  unreachable: "Unreachable",
  unsupported: "Too old",
  unknown: "Unknown",
};

function MemberRow({ member, busy }: { member: ClusterMember; busy: boolean }) {
  const workspace = useWorkspace();
  const run = useRun();
  const pressure =
    member.load?.memoryPressure === "warn"
      ? "Memory warning"
      : member.load?.memoryPressure === "critical"
        ? "Memory critical"
        : undefined;
  const load = [
    member.load?.cpuPercent !== undefined && `CPU ${Math.round(member.load.cpuPercent)}%`,
    pressure,
    member.load?.activeAgents !== undefined && `${member.load.activeAgents} active`,
  ].filter(Boolean);
  return (
    <div className="cluster-row">
      <span>
        <strong>{member.name}</strong>
        <small>
          {member.reachability === "reachable" ? <CircleCheck size={12} /> : <GlobeOff size={12} />}
          {reachability[member.reachability]}
          {member.version && ` · ${member.version}`}
        </small>
        {load.length > 0 && <small>{load.join(" · ")}</small>}
        {member.state === "remove_pending" && (
          <small className="cluster-pending">
            <Clock size={12} />
            Remove pending
          </small>
        )}
      </span>
      <button
        type="button"
        className="secondary"
        disabled={busy}
        onClick={() =>
          window.confirm(`Remove ${member.name} from the cluster?`) &&
          run(() => workspace.removeFromCluster(member.hostId))
        }
      >
        Remove
      </button>
    </div>
  );
}

export function ClusterSettings() {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts, cluster, selectedHostId } = useSnapshot();
  const connected = hosts
    .filter((state) => state.status === "connected")
    .map((state) => state.host.id)
    .join(",");
  useEffect(() => {
    if (connected) run(() => workspace.refreshCluster());
  }, [workspace, run, connected]);
  const anchorHost = selectedHostId ? cluster.listings.get(selectedHostId) : undefined;
  const anchor = anchorHost?.local.hostId;
  const busy = cluster.running.size > 0;
  const name = (gatewayId: string) =>
    hosts.find((state) => workspace.clusterGatewayId(state.host.id) === gatewayId)?.host.name ??
    anchorHost?.members.find((member) => member.hostId === gatewayId)?.name ??
    gatewayId;
  const joinable = hosts.filter((state) => {
    const gatewayId = cluster.listings.get(state.host.id)?.local.hostId;
    return !anchor || !gatewayId || !workspace.isClusterMember(gatewayId, anchor);
  });
  const anchorFailure = selectedHostId ? cluster.failures.get(selectedHostId) : undefined;
  return (
    <>
      <section className="settings-section">
        <h3>Cluster</h3>
        {cluster.persistenceFailure && <p className="error">{cluster.persistenceFailure}</p>}
        {cluster.operationFailure && <p className="error">{cluster.operationFailure}</p>}
        <div className="host-cards">
          {anchorHost && (
            <div className="cluster-row">
              <span>
                <strong>{anchorHost.local.name}</strong>
                <small>{anchorHost.local.version}</small>
              </span>
            </div>
          )}
          {anchorHost?.members.map((member) => (
            <MemberRow key={member.hostId} member={member} busy={busy} />
          ))}
          {!anchorHost && !anchorFailure && (
            <p className="subtle">{cluster.refreshing ? "Loading…" : "Unknown"}</p>
          )}
        </div>
        {anchorFailure && <p className="error">{anchorFailure}</p>}
        <button
          type="button"
          className="secondary"
          disabled={cluster.refreshing}
          onClick={() => run(() => workspace.refreshCluster())}
        >
          <RotateCw size={15} />
          Refresh cluster
        </button>
      </section>
      {joinable.length > 0 && (
        <section className="settings-section">
          <h3>Known hosts</h3>
          <div className="host-cards">
            {joinable.map((state) => {
              const gatewayId = cluster.listings.get(state.host.id)?.local.hostId;
              return (
                <div className="cluster-row" key={state.host.id}>
                  <span>
                    <strong>{state.host.name}</strong>
                    {!gatewayId && <small>Identity unresolved</small>}
                  </span>
                  <button
                    type="button"
                    className="secondary"
                    disabled={!gatewayId || !anchor || gatewayId === anchor || busy}
                    onClick={() => gatewayId && run(() => workspace.joinCluster(gatewayId))}
                  >
                    Join
                  </button>
                </div>
              );
            })}
          </div>
        </section>
      )}
      {cluster.pairs
        .filter((pair) => !(pair.firstComplete && pair.secondComplete))
        .map((pair) => (
          <section className="settings-section" key={pair.membership}>
            <h3>{pair.operation === "join" ? "Join" : "Remove"}</h3>
            <div className="host-cards">
              <div className="cluster-row">
                <span>{name(pair.first)}</span>
                <small>{pair.firstComplete ? "Done" : "Pending"}</small>
              </div>
              <div className="cluster-row">
                <span>{name(pair.second)}</span>
                <small>{pair.secondComplete ? "Done" : "Pending"}</small>
              </div>
            </div>
            {pair.error && <p className="error">{pair.error}</p>}
            <button
              type="button"
              className="secondary"
              disabled={cluster.running.has(pair.membership) || busy}
              onClick={() => run(() => workspace.retryCluster(pair.membership))}
            >
              <RotateCw size={15} />
              Retry
            </button>
          </section>
        ))}
    </>
  );
}
