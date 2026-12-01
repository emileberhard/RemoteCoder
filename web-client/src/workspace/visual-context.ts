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

export type VisualPin = Readonly<{ title: string; version: string; label: string; selector: string }>;
export type VisualFacts = Readonly<{ errors: readonly string[]; state?: { revision: number; path: string } }>;

const maximumPins = 9;
const maximumBlocks = 4;
const maximumLabel = 80;
const maximumSelectorBytes = 2048;

export function pinnedVisual(pins: readonly VisualPin[], pin: VisualPin): VisualPin[] {
  if (!/^[0-9a-f]{64}$/.test(pin.version)) throw new Error("This visual version is invalid.");
  const selector = pin.selector.trim();
  if (!selector || encoder.encode(selector).length > maximumSelectorBytes)
    throw new Error("This element can’t be pinned.");
  const label = [...pin.label.replace(/\s+/gu, " ").trim()].slice(0, maximumLabel).join("") || "Element";
  const kept = pins.filter((existing) => existing.title !== pin.title || existing.version === pin.version);
  const same = kept.filter((existing) => existing.title === pin.title);
  if (same.some((existing) => existing.selector === selector)) return kept;
  if (same.length >= maximumPins) throw new Error("A visual holds at most nine pins.");
  if (!same.length && new Set(kept.map((existing) => existing.title)).size >= maximumBlocks)
    throw new Error("A message can point at four visuals at most.");
  return [...kept, { title: pin.title, version: pin.version, label, selector }];
}

export function unpinnedVisual(pins: readonly VisualPin[], title: string, selector?: string): VisualPin[] {
  return pins.filter((pin) => pin.title !== title || (selector !== undefined && pin.selector !== selector));
}

export function pinContexts(pins: readonly VisualPin[], facts: (title: string) => VisualFacts): string {
  const titles = [...new Set(pins.map((pin) => pin.title))];
  if (titles.length > maximumBlocks) throw new Error("A message can point at four visuals at most.");
  return titles
    .map((title) => {
      const own = pins.filter((pin) => pin.title === title);
      const version = own[0]?.version ?? "";
      const known = facts(title);
      const block = encodeVisualContext({
        title,
        version,
        open: false,
        sent: false,
        pins: own.map((pin, index) => ({ n: index + 1, label: pin.label, selector: pin.selector })),
        errors: [...known.errors],
        ...(known.state ? { state: known.state } : {}),
      });
      if (!block || own.some((pin) => pin.version !== version))
        throw new Error(`The pins on “${title}” are invalid. Remove them and point again.`);
      return block;
    })
    .join("\n\n");
}
