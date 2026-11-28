type Block = { start: string; header: RegExp; end: string; maximumBytes: number; nonblank: boolean };

const length = '([1-9][0-9]{0,9})">\\n';
const reply: Block = {
  start: '<remotecoder_visual_reply_v1 turn="',
  header: new RegExp(`^[!#-;=?-~]{1,128}" visual="[0-9a-f]{64}" bytes="${length}`),
  end: "\n</remotecoder_visual_reply_v1>",
  maximumBytes: 16 * 1024,
  nonblank: true,
};
const opaqueBlocks: Block[] = [
  {
    start: '<remotecoder_literal_text_v2 bytes="',
    header: new RegExp(`^${length}`),
    end: "\n</remotecoder_literal_text_v2>",
    maximumBytes: Number.MAX_SAFE_INTEGER,
    nonblank: false,
  },
  {
    start: '<remotecoder_pasted_text_v2 id="',
    header: new RegExp(
      `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" bytes="${length}`,
      "i",
    ),
    end: "\n</remotecoder_pasted_text_v2>",
    maximumBytes: Number.MAX_SAFE_INTEGER,
    nonblank: true,
  },
];
const context: Block = {
  start: '<remotecoder_visual_v1 bytes="',
  header: new RegExp(`^${length}`),
  end: "\n</remotecoder_visual_v1>",
  maximumBytes: Number.MAX_SAFE_INTEGER,
  nonblank: true,
};
const blocks = [context, reply, ...opaqueBlocks];
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true });

export type VisualContext = {
  title: string;
  version: string;
  open: boolean;
  sent: boolean;
  pins: { n: number; label: string; selector: string }[];
  errors: string[];
  state?: { revision: number; path: string };
};

function decodeContext(text: string): VisualContext | undefined {
  if (text.includes("\n")) return;
  let value: VisualContext;
  try {
    value = JSON.parse(text);
  } catch {
    return;
  }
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
    return;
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
    return;
  return value;
}

export function parseVisualContexts(text: string) {
  let result = "";
  const contexts: VisualContext[] = [];
  let cursor = 0;
  let found = nextBlock(text, 0);
  while (found) {
    const parsed = parseBlock(text, found.index, found.block);
    if (parsed && found.block === reply) {
      result += text.slice(cursor, found.index) + parsed.text;
      cursor = parsed.next;
    } else if (parsed && found.block === context) {
      const decoded = decodeContext(parsed.text);
      if (decoded) {
        contexts.push(decoded);
        result += text.slice(cursor, found.index).replace(/[ \t\r\n]+$/, "");
        cursor = parsed.next;
      }
    }
    found = nextBlock(text, parsed ? parsed.next : found.index + 1);
  }
  const remainder = text.slice(cursor);
  return { text: result + (contexts.length ? remainder.replace(/[ \t\r\n]+$/, "") : remainder), contexts };
}

function nextBlock(text: string, from: number) {
  let found: { index: number; block: Block } | undefined;
  for (const block of blocks) {
    const index = text.indexOf(block.start, from);
    if (index >= 0 && (!found || index < found.index)) found = { index, block };
  }
  return found;
}

function parseBlock(text: string, index: number, block: Block) {
  const headerStart = index + block.start.length;
  const match = block.header.exec(text.slice(headerStart, headerStart + 256));
  if (!match) return undefined;
  const length = Number(match[1]);
  if (length > block.maximumBytes) return undefined;
  const payloadStart = headerStart + match[0].length;
  const endBytes = encoder.encode(block.end);
  const window = encoder.encode(text.slice(payloadStart, payloadStart + length + block.end.length));
  if (
    window.length < length + endBytes.length ||
    endBytes.some((byte, offset) => window[length + offset] !== byte)
  )
    return undefined;
  let payload: string;
  try {
    payload = decoder.decode(window.subarray(0, length));
  } catch {
    return undefined;
  }
  if (block.nonblank && !payload.trim()) return undefined;
  return { text: payload, next: payloadStart + payload.length + block.end.length };
}
