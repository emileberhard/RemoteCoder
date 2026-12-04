import { array, identifier, object, string } from "../protocol/boundary";

export type UsageWindow = {
  id: string;
  label: string;
  durationMinutes?: number;
  usedPercent: number;
  resetsAt?: number;
  model?: string;
  observedAt?: number;
};
function optionalNumber(value: unknown): number | undefined {
  if (value == null) return undefined;
  if (typeof value !== "number" || !Number.isFinite(value)) throw new Error("Invalid account usage number");
  return value;
}

function optionalText(value: unknown): string | undefined {
  return value == null ? undefined : string(value);
}

export function usageWindows(value: unknown): UsageWindow[] {
  const seen = new Set<string>();
  return array(value, 32).map((value) => {
    const window = object(value);
    const id = identifier(window.id);
    const usedPercent = optionalNumber(window.usedPercent);
    const durationMinutes = optionalNumber(window.durationMinutes);
    if (
      seen.has(id) ||
      usedPercent === undefined ||
      usedPercent < 0 ||
      usedPercent > 100 ||
      (durationMinutes !== undefined && !Number.isSafeInteger(durationMinutes))
    )
      throw new Error("Invalid account usage window");
    seen.add(id);
    return {
      id,
      label: string(window.label),
      usedPercent,
      durationMinutes,
      resetsAt: optionalNumber(window.resetsAt),
      model: optionalText(window.model),
      observedAt: optionalNumber(window.observedAt),
    };
  });
}
