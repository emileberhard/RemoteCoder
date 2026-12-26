import type { EditedFile, TurnEdits } from "../protocol/boundary";
import type { EditsReview } from "./conversation-changes";
import type { Conversation } from "./conversation-session";

export type LineCounts = NonNullable<EditedFile["lines"]>;
type ChangedSource = Omit<EditedFile, "checkout">;
export type FootprintFile = {
  key: string;
  source: ChangedSource;
  root: string;
  name: string;
  directory: string;
  directoryInArea: string;
};
export type FootprintArea = { key: string; name: string; files: FootprintFile[]; lines?: LineCounts };
export type ChangeFootprint = {
  turnId: string;
  files: FootprintFile[];
  areas: FootprintArea[];
  count: number;
  lines?: LineCounts;
  complete: boolean;
};

export const directlyListedFiles = 3;
export const maximumAreas = 6;

type Located = { source: ChangedSource; root: string; name: string; folders: string[] };

export function newestTurnEdits({ rows, edits }: Pick<Conversation, "rows" | "edits">) {
  const newest = rows.findLast(({ entry }) => !entry.turnId.startsWith("submission-"));
  const record = newest && edits.get(newest.entry.turnId);
  return record && (record.files.length || !record.complete) ? record : undefined;
}

const footprints = new WeakMap<TurnEdits, ChangeFootprint>();

export function changeFootprint(edits: TurnEdits): ChangeFootprint | undefined {
  const known = footprints.get(edits);
  if (known) return known;
  const footprint = grouped(
    edits,
    edits.files.map((source) => ({ source, root: edits.checkouts[source.checkout] ?? "" })),
  );
  if (footprint) footprints.set(edits, footprint);
  return footprint;
}

export const reviewFootprint = (turnId: string, review: EditsReview) =>
  grouped(
    { turnId, ...review },
    review.files.map((source) => ({ source, root: source.checkout })),
  );

function grouped(
  edits: Pick<TurnEdits, "turnId" | "complete" | "checkouts" | "unlistedFiles" | "unlistedLines">,
  changed: { source: ChangedSource; root: string }[],
): ChangeFootprint | undefined {
  if (!changed.length) return;
  const located = changed.map(({ source, root }): Located => {
    const parts = source.path.split("/").filter(Boolean);
    const name = parts.pop() ?? source.path;
    const checkout = root.split("/").filter(Boolean).at(-1) ?? root;
    return { source, root, name, folders: edits.checkouts.length > 1 ? [checkout, ...parts] : parts };
  });
  const areas = located.length > directlyListedFiles ? areasOf(located, edits.complete) : [];
  const files = areas.length ? areas.flatMap((area) => area.files) : located.map((file) => listed(file, 0));
  return {
    turnId: edits.turnId,
    files,
    areas,
    count: files.length + edits.unlistedFiles,
    complete: edits.complete,
    ...(edits.complete && (!edits.unlistedFiles || edits.unlistedLines)
      ? { lines: total([...changed.map(({ source }) => source.lines), edits.unlistedLines]) }
      : {}),
  };
}

function areasOf(located: Located[], complete: boolean): FootprintArea[] {
  const first = located[0]?.folders ?? [];
  let depth = first.length;
  for (const { folders } of located) {
    let shared = 0;
    while (shared < depth && folders[shared] === first[shared]) shared++;
    depth = shared;
  }
  const area = (key: string, name: string, files: FootprintFile[]): FootprintArea => {
    const counted = files.flatMap((file) => file.source.lines ?? []);
    return {
      key,
      name,
      files,
      ...(counted.length && (complete || counted.length === files.length) ? { lines: total(counted) } : {}),
    };
  };
  const ranked = [...Map.groupBy(located, ({ folders }) => folders[depth] ?? "")].sort(
    ([, left], [, right]) => right.length - left.length,
  );
  const shown = ranked.length > maximumAreas ? maximumAreas - 1 : ranked.length;
  const areas = ranked.slice(0, shown).map(([folder, files]) =>
    area(
      folder,
      folder || first[depth - 1] || "Top level",
      files.map((file) => listed(file, folder ? depth + 1 : depth)),
    ),
  );
  const rest = ranked.slice(shown).flatMap(([, files]) => files.map((file) => listed(file, depth)));
  return rest.length ? [...areas, area("/", "Other", rest)] : areas;
}

const listed = ({ source, root, name, folders }: Located, depth: number): FootprintFile => ({
  key: `${root}\0${source.path}`,
  source,
  root,
  name,
  directory: folders.join("/"),
  directoryInArea: folders.slice(depth).join("/"),
});

const total = (lines: readonly (LineCounts | undefined)[]): LineCounts => ({
  additions: lines.reduce((sum, line) => sum + (line?.additions ?? 0), 0),
  deletions: lines.reduce((sum, line) => sum + (line?.deletions ?? 0), 0),
});

export const fileCount = (count: number) => (count === 1 ? "1 file" : `${count} files`);

type FootprintCount = Pick<ChangeFootprint, "count" | "complete">;

export const footprintCount = ({ count, complete }: FootprintCount) => (complete ? `${count}` : `${count}+`);

export const footprintTitle = (footprint: FootprintCount) =>
  footprint.complete ? fileCount(footprint.count) : `${footprintCount(footprint)} files`;

export const footprintSummary = ({ count, complete, lines }: ChangeFootprint) =>
  [complete ? fileCount(count) : `At least ${fileCount(count)}`, ...spokenLines(lines)].join(", ");

export const fileSummary = ({ name, directory, source }: FootprintFile) =>
  [name, source.kind, ...(directory ? [`in ${directory}`] : []), ...spokenLines(source.lines)].join(", ");

const spokenLines = (lines: LineCounts | undefined) =>
  lines ? [`${lines.additions} added`, `${lines.deletions} removed`] : [];
