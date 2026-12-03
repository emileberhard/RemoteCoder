export type VisualRequest = Readonly<
  | { kind: "send"; text: string }
  | { kind: "load" }
  | { kind: "save"; json: string }
  | { kind: "run"; argv: string[]; cwd?: string; timeoutMs: number }
  | { kind: "error"; message: string }
  | { kind: "pin"; label: string; selector: string }
  | { kind: "unpin"; selector: string }
  | { kind: "place"; x: number; y: number; typing: boolean }
>;
export type ParsedVisualRequest = Readonly<{ id: number } & ({ request: VisualRequest } | { error: string })>;

const encoder = new TextEncoder();
const maximumSendBytes = 16 * 1024;
const maximumStateBytes = 256 * 1024;
const maximumErrorBytes = 500;
const maximumTimeout = 120_000;
const maximumSelectorBytes = 2048;

export function visualRequest(value: unknown): ParsedVisualRequest | undefined {
  if (!value || typeof value !== "object") return;
  const message = value as Record<string, unknown>;
  const id = message.id;
  if (typeof id !== "number" || !Number.isSafeInteger(id)) return;
  const parsed = request(message);
  return typeof parsed === "string" ? { id, error: parsed } : { id, request: parsed };
}

function request(message: Record<string, unknown>): VisualRequest | string {
  switch (message.kind) {
    case "send": {
      const text = message.text;
      if (typeof text !== "string" || !text.trim() || encoder.encode(text).length > maximumSendBytes)
        return "send requires non-empty text of at most 16 KiB.";
      return { kind: "send", text };
    }
    case "load":
      return { kind: "load" };
    case "save": {
      const json = message.json;
      if (typeof json !== "string") return "save requires a JSON value.";
      if (encoder.encode(json).length > maximumStateBytes) return "Visual state exceeds 256 KiB.";
      return { kind: "save", json };
    }
    case "run": {
      const argv = message.argv;
      if (!Array.isArray(argv) || !argv.every((part) => typeof part === "string") || !argv[0])
        return "run requires an array of strings with a non-empty command.";
      const cwd = message.cwd;
      if (cwd != null && typeof cwd !== "string") return "run cwd must be a string.";
      const timeout = message.timeoutMs;
      if (timeout != null && (typeof timeout !== "number" || !Number.isFinite(timeout)))
        return "run timeoutMs must be a finite number.";
      return {
        kind: "run",
        argv,
        ...(typeof cwd === "string" ? { cwd } : {}),
        timeoutMs: Math.max(1, Math.min(timeout ?? maximumTimeout, maximumTimeout)),
      };
    }
    case "error":
      return { kind: "error", message: truncated(String(message.message ?? "")) };
    case "pin":
    case "unpin": {
      const selector = message.selector;
      if (typeof selector !== "string" || !selector || encoder.encode(selector).length > maximumSelectorBytes)
        return `${message.kind} requires an element selector.`;
      if (message.kind === "unpin") return { kind: "unpin", selector };
      const label = message.label;
      if (typeof label !== "string") return "pin requires a label.";
      return { kind: "pin", label: [...label].slice(0, 80).join(""), selector };
    }
    case "place": {
      const { x, y, typing } = message;
      if (
        typeof x !== "number" ||
        typeof y !== "number" ||
        !Number.isFinite(x) ||
        !Number.isFinite(y) ||
        typeof typing !== "boolean"
      )
        return "place requires a scroll offset and typing.";
      return { kind: "place", x, y, typing };
    }
    default:
      return "Unauthorized visual message.";
  }
}

function truncated(text: string) {
  const bytes = new Uint8Array(maximumErrorBytes);
  const { written } = encoder.encodeInto(text.slice(0, maximumErrorBytes), bytes);
  return new TextDecoder().decode(bytes.subarray(0, written));
}
