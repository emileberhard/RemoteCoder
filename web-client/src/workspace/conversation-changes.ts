import { RpcError } from "../gateway";
import {
  array,
  type EditedFile,
  editCount,
  editedFile,
  editFlag,
  identifier,
  object,
  string,
} from "../protocol/boundary";
import type { LineCounts } from "./change-footprint";

const omissions = ["tooLarge", "reviewFull", "expired"] as const;
export type ReviewedFile = Omit<EditedFile, "checkout"> & {
  key: string;
  checkout: string;
  patch: string;
  omitted?: (typeof omissions)[number];
  replacedInvalidUtf8: boolean;
};
export type EditsReview = {
  checkouts: string[];
  files: ReviewedFile[];
  complete: boolean;
  unlistedFiles: number;
  capturedAtMs: number;
};
export type DiffLine = {
  offset: number;
  text: string;
  kind: "context" | "addition" | "deletion";
  oldNumber?: number;
  newNumber?: number;
  lacksFinalNewline?: true;
};
export type DiffHunk = { offset: number; oldStart: number; oldCount: number; lines: DiffLine[] };
type Reader = {
  request(
    method: string,
    params: Record<string, unknown>,
    options?: { signal?: AbortSignal },
  ): Promise<unknown>;
};

const hunkHeader = /^@@ -(\d+),(\d+) \+(\d+),(\d+) @@$/;

export function diffHunks(patch: string): DiffHunk[] {
  const hunks: DiffHunk[] = [];
  let oldNumber = 0;
  let newNumber = 0;
  let oldLeft = 0;
  let newLeft = 0;
  let nextOffset = 0;
  for (const raw of patch.split("\n")) {
    const offset = nextOffset;
    nextOffset += raw.length + 1;
    const lines = hunks.at(-1)?.lines;
    const text = raw.slice(1).replace(/\r$/, "");
    if (raw.startsWith("\\")) {
      const last = lines?.at(-1);
      if (last) last.lacksFinalNewline = true;
    } else if (!lines || (!oldLeft && !newLeft)) {
      const header = hunkHeader.exec(raw);
      if (!header) continue;
      [oldNumber, oldLeft, newNumber, newLeft] = header.slice(1).map(Number) as [
        number,
        number,
        number,
        number,
      ];
      hunks.push({ offset, oldStart: oldNumber, oldCount: oldLeft, lines: [] });
    } else if (raw.startsWith("-")) {
      lines.push({ offset, text, kind: "deletion", oldNumber: oldNumber++ });
      oldLeft--;
    } else if (raw.startsWith("+")) {
      lines.push({ offset, text, kind: "addition", newNumber: newNumber++ });
      newLeft--;
    } else {
      lines.push({ offset, text, kind: "context", oldNumber: oldNumber++, newNumber: newNumber++ });
      oldLeft--;
      newLeft--;
    }
  }
  return hunks;
}

export function decodeEditsReview(value: unknown): EditsReview {
  const review = object(value);
  const checkouts = array(review.checkouts, 2000).map((root) => identifier(root));
  return {
    checkouts,
    complete: editFlag(review.complete),
    unlistedFiles: editCount(review.unlistedFiles),
    capturedAtMs: editCount(review.capturedAtMs),
    files: array(review.files, 2000).map((value) => {
      const file = object(value);
      const { checkout, ...edit } = editedFile(file, checkouts);
      const root = checkouts[checkout] ?? "";
      const omitted = omissions.find((omission) => omission === file.omitted);
      return {
        ...edit,
        key: `${root}\0${edit.path}`,
        checkout: root,
        patch: string(file.patch),
        ...(omitted ? { omitted } : {}),
        replacedInvalidUtf8: editFlag(file.replacedInvalidUtf8),
      };
    }),
  };
}

export async function readEdits(
  reader: Reader,
  threadId: string,
  turnId: string | undefined,
  signal: AbortSignal,
): Promise<EditsReview> {
  try {
    return decodeEditsReview(
      await reader.request("edits/read", { threadId, ...(turnId ? { turnId } : {}) }, { signal }),
    );
  } catch (error) {
    if (error instanceof RpcError && (error.code === -32601 || error.code === -32600))
      throw new Error("Update RemoteCoder on this host to review changes.");
    throw error;
  }
}

export function reviewLines({ files, complete, unlistedFiles }: EditsReview): LineCounts | undefined {
  if (!complete || unlistedFiles) return;
  return {
    additions: files.reduce((sum, { lines }) => sum + (lines?.additions ?? 0), 0),
    deletions: files.reduce((sum, { lines }) => sum + (lines?.deletions ?? 0), 0),
  };
}

export type ReviewAnchor = {
  checkout: string;
  path: string;
  side: DiffLine["kind"];
  line: number;
  excerpt: string;
};
export type ReviewNote = { anchor: ReviewAnchor; text: string };

export const lineNumber = (line: DiffLine) => (line.kind === "deletion" ? line.oldNumber : line.newNumber);

export const reviewAnchor = (file: ReviewedFile, line: DiffLine): ReviewAnchor => ({
  checkout: file.checkout,
  path: file.path,
  side: line.kind,
  line: lineNumber(line) ?? 0,
  excerpt: line.text,
});

export const reviewAnchorKey = ({ checkout, path, side, line, excerpt }: ReviewAnchor) =>
  JSON.stringify([checkout, path, side, line, excerpt]);

const markers = { addition: "+", deletion: "-", context: " " };
const quotedCharacters = 200;

export function reviewCommentsPrompt(notes: readonly ReviewNote[]): string | undefined {
  const written = notes
    .filter((note) => note.text.trim())
    .toSorted(
      ({ anchor: a }, { anchor: b }) =>
        Number(a.checkout > b.checkout) - Number(a.checkout < b.checkout) ||
        Number(a.path > b.path) - Number(a.path < b.path) ||
        a.line - b.line,
    );
  const sections: string[] = [];
  let checkout: string | undefined;
  for (const { anchor, text } of written) {
    if (anchor.checkout !== checkout) {
      checkout = anchor.checkout;
      sections.push(`Review comments on your changes in ${checkout}:`);
    }
    const characters = [...anchor.excerpt];
    const excerpt =
      characters.length > quotedCharacters
        ? `${characters.slice(0, quotedCharacters).join("")}…`
        : anchor.excerpt;
    const removed = anchor.side === "deletion" ? " (removed line)" : "";
    sections.push(
      `${anchor.path}:${anchor.line}${removed}\n> ${markers[anchor.side]} ${excerpt}\n${text.trim()}`,
    );
  }
  return sections.length ? sections.join("\n\n") : undefined;
}
