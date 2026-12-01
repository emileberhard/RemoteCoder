import { Zap } from "lucide-react";
import { type ConversationSpeed, draftSpeed } from "../../../workspace/composer-draft-store";
import type { ModelChoice } from "../../../workspace/host-services";
import { Menu, MenuChoice } from "../../design-system/menu";
import { useRun, useWorkspace } from "../../workspace-context";

const labels: Record<ConversationSpeed, string> = {
  standard: "Standard",
  fast: "Fast",
  ultrafast: "Ultrafast",
};

export function SpeedControl({ choice }: { choice?: ModelChoice }) {
  const workspace = useWorkspace();
  const run = useRun();
  const speed = draftSpeed(workspace.draft);
  const supports = (candidate: ConversationSpeed) =>
    candidate === "standard" || (candidate === "fast" ? choice?.fast === true : choice?.ultrafast === true);
  const available = choice !== undefined && (choice.fast || choice.ultrafast === true);
  const select = (next: ConversationSpeed) => {
    if (next !== speed && supports(next)) run(() => workspace.chooseSpeed(next));
  };
  const tap = () => {
    if (!choice?.fast) select(speed === "ultrafast" ? "standard" : "ultrafast");
    else select(speed === "fast" ? "standard" : "fast");
  };
  const icon = (
    <span className="speed-bolt" aria-hidden="true">
      <Zap size={17} fill={speed === "standard" ? "none" : "currentColor"} />
    </span>
  );
  const className = `speed-control ${speed} ${available ? "" : "unavailable"}`;
  if (choice?.ultrafast)
    return (
      <Menu label={`Speed: ${labels[speed]}`} icon={icon} className={className} primaryAction={tap}>
        {(["standard", "fast", "ultrafast"] as const).filter(supports).map((candidate) => (
          <MenuChoice key={candidate} selected={candidate === speed} onSelect={() => select(candidate)}>
            {labels[candidate]}
          </MenuChoice>
        ))}
      </Menu>
    );
  return (
    <button
      type="button"
      className={`icon-button ${className}`}
      aria-pressed={speed !== "standard"}
      aria-label="Fast mode"
      title={available ? `Speed: ${labels[speed]}` : "Speed: Unavailable"}
      disabled={!available}
      onClick={tap}
    >
      {icon}
    </button>
  );
}
