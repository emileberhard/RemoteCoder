const encoder = new TextEncoder();

export type VisualContext = {
  title: string;
  version: string;
  open: boolean;
  sent: boolean;
  pins: { n: number; label: string; selector: string }[];
  errors: string[];
  state?: { revision: number; path: string };
};

export function encodeVisualContext(context: VisualContext): string | undefined {
  if (!validVisualContext(context)) return;
  const json = JSON.stringify(context);
  return `<remotecoder_visual_v1 bytes="${encoder.encode(json).length}">\n${json}\n</remotecoder_visual_v1>`;
}

export function decodeVisualContext(text: string): VisualContext | undefined {
  if (text.includes("\n")) return;
  let value: VisualContext;
  try {
    value = JSON.parse(text);
  } catch {
    return;
  }
  return validVisualContext(value) ? value : undefined;
}

function validVisualContext(value: VisualContext): boolean {
  if (
    !value ||
    typeof value.title !== "string" ||
    /^\p{White_Space}*$/u.test(value.title) ||
    encoder.encode(value.title).length > 200 ||
    /\p{Cc}/u.test(value.title) ||
    typeof value.version !== "string" ||
    !/^[0-9a-f]{64}$/.test(value.version) ||
    typeof value.open !== "boolean" ||
    typeof value.sent !== "boolean" ||
    !Array.isArray(value.pins) ||
    value.pins.length > 9 ||
    !value.pins.every(
      (pin, index) =>
        pin &&
        pin.n === index + 1 &&
        typeof pin.label === "string" &&
        [...pin.label].length <= 80 &&
        typeof pin.selector === "string",
    ) ||
    !Array.isArray(value.errors) ||
    value.errors.length > 5 ||
    !value.errors.every((error) => typeof error === "string" && encoder.encode(error).length <= 500)
  )
    return false;
  if (
    value.state !== undefined &&
    (value.state === null ||
      typeof value.state !== "object" ||
      Array.isArray(value.state) ||
      !Number.isSafeInteger(value.state.revision) ||
      value.state.revision <= 0 ||
      typeof value.state.path !== "string" ||
      !value.state.path.startsWith("/"))
  )
    return false;
  return true;
}
