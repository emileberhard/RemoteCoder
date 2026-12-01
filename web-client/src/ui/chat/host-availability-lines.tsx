import { GlobeOff } from "lucide-react";
import { hostProblem } from "../../workspace/host-presentation";
import type { HostState } from "../../workspace/host-services";
import { useAnchoredPopover } from "../design-system/anchored-popover";
import { useWorkspace } from "../workspace-context";

function HostProblemLine({ host, text, detail }: { host: HostState; text: string; detail?: string }) {
  const workspace = useWorkspace();
  const { id, trigger, surface } = useAnchoredPopover("start");
  return (
    <>
      <button ref={trigger} type="button" className="host-problem" popoverTarget={id}>
        <GlobeOff size={14} aria-hidden="true" />
        <span>{text}</span>
      </button>
      <div ref={surface} id={id} popover="auto" className="popover-surface host-problem-detail">
        <p>{detail ?? text}</p>
        <button
          type="button"
          className="primary"
          onClick={() => {
            surface.current?.hidePopover();
            void workspace.retryHost(host.target);
          }}
        >
          Retry
        </button>
      </div>
    </>
  );
}

export function HostAvailabilityLines({ hosts }: { hosts: readonly HostState[] }) {
  const now = Date.now();
  const lines = hosts.flatMap((host) => {
    const problem = hostProblem(
      { hostName: host.host.name, status: host.status, error: host.error, lastSeen: host.lastSeen },
      now,
    );
    return problem ? [{ host, problem }] : [];
  });
  if (!lines.length) return null;
  return (
    <div className="host-availability">
      {lines.map(({ host, problem }) => (
        <HostProblemLine key={host.host.id} host={host} text={problem.text} detail={problem.detail} />
      ))}
    </div>
  );
}
