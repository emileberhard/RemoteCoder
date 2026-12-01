import { ChevronRight, CircleAlert, CircleCheck, CircleHelp, X } from "lucide-react";
import { useEffect, useState } from "react";
import type { ForegroundAlert } from "../../workspace/foreground-alerts";
import { IconButton } from "../design-system/icon-button";
import { useRun, useWorkspace } from "../workspace-context";

const visibleMilliseconds = 6000;
const symbols = { success: CircleCheck, failure: CircleAlert, question: CircleHelp };

export function CompletionBanner({ alert, onOpen }: { alert: ForegroundAlert; onOpen(): void }) {
  const workspace = useWorkspace();
  const run = useRun();
  const [held, setHeld] = useState(false);
  useEffect(() => {
    if (held) return;
    const timer = setTimeout(() => workspace.dismissAlert(alert.id), visibleMilliseconds);
    return () => clearTimeout(timer);
  }, [workspace, alert.id, held]);
  const OutcomeIcon = symbols[alert.outcome];
  return (
    <div
      className={`completion-banner ${alert.outcome}`}
      role="status"
      onPointerEnter={() => setHeld(true)}
      onPointerLeave={() => setHeld(false)}
      onFocus={() => setHeld(true)}
      onBlur={() => setHeld(false)}
    >
      <button
        type="button"
        className="completion-banner-open"
        onClick={() => {
          onOpen();
          run(() => workspace.openAlert(alert.id));
        }}
      >
        <OutcomeIcon size={20} aria-hidden="true" />
        <span>
          <small>{alert.title}</small>
          <span>{alert.body}</span>
        </span>
        <ChevronRight size={14} aria-hidden="true" />
      </button>
      <IconButton label="Dismiss" onClick={() => workspace.dismissAlert(alert.id)}>
        <X size={14} />
      </IconButton>
    </div>
  );
}
