import { useId } from "react";
import { providerNames } from "../../protocol/agent-provider";
import type { Provider } from "../../protocol/boundary";
import { providerMarks } from "./provider-marks";

const gradients: Partial<Record<Provider, readonly string[]>> = {
  codex: ["#f4f6ff", "#c4d3ff", "#7a9dff"],
  antigravity: ["#4796e3", "#9168c0", "#d96570"],
};

export function ProviderMark({ provider }: { provider: Provider }) {
  const gradient = useId();
  const stops = gradients[provider];
  return (
    <svg
      className={`provider-mark ${provider}`}
      viewBox="0 0 24 24"
      role="img"
      aria-label={`${providerNames[provider]} conversation`}
    >
      {stops && (
        <defs>
          <linearGradient id={gradient} x1="0" y1="0" x2="1" y2="1">
            {stops.map((color, index) => (
              <stop key={color} offset={index / (stops.length - 1)} stopColor={color} />
            ))}
          </linearGradient>
        </defs>
      )}
      <path fillRule="evenodd" fill={stops ? `url(#${gradient})` : "#d97757"} d={providerMarks[provider]} />
    </svg>
  );
}
