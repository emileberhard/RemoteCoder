import { CircleAlert, CircleCheck, CircleHelp, CircleMinus, ClockAlert, GlobeOff } from "lucide-react";
import { type ClusterCoverage, type CoverageState, coverageStatus } from "../../workspace/cluster-coverage";

const icons: Record<CoverageState, typeof CircleCheck> = {
  ok: CircleCheck,
  unreachable: GlobeOff,
  unsupported: ClockAlert,
  stale: ClockAlert,
  unknown: CircleHelp,
  refused: CircleMinus,
  unavailable: CircleAlert,
};

export function ClusterCoverageStrip({ coverage }: { coverage: readonly ClusterCoverage[] }) {
  if (coverage.every((member) => member.state === "ok")) return null;
  return (
    <ul className="cluster-coverage" aria-label="Host coverage">
      {coverage.map((member) => {
        const Icon = icons[member.state];
        return (
          <li key={member.hostId} className={member.state === "ok" ? "" : "degraded"}>
            <Icon size={13} aria-hidden="true" />
            <span>{member.name ?? member.hostId}</span>
            <span>{coverageStatus(member)}</span>
          </li>
        );
      })}
    </ul>
  );
}
