import { ArrowRightLeft } from "lucide-react";
import { providerNames } from "../../../protocol/agent-provider";
import type { TurnSwitch } from "../../../protocol/conversation-switching";

const coverageLabels: Record<TurnSwitch["coverage"], string | undefined> = {
  native: undefined,
  complete: "Full context",
  partial: "Partial context",
  unavailable: "Earlier context unavailable",
};

export function HarnessSwitchDivider({ change }: { change: TurnSwitch }) {
  const coverage = coverageLabels[change.coverage];
  return (
    <div className="harness-switch" role="note">
      <span />
      <ArrowRightLeft size={12} />
      <strong>
        {providerNames[change.provider]} · {change.model}
      </strong>
      {coverage && <span className={change.coverage === "complete" ? undefined : "partial"}>{coverage}</span>}
      <span />
    </div>
  );
}
