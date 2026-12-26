import { ChevronLeft, ChevronRight, MessageSquareText } from "lucide-react";
import { useRef } from "react";
import {
  type ChangeFootprint,
  type FootprintFile,
  fileSummary,
  footprintSummary,
} from "../../../workspace/change-footprint";
import { type ChangeFile, type DiffLine, reviewAnchor } from "../../../workspace/conversation-changes";
import { useContextMenu } from "../../design-system/context-menu";
import { IconButton } from "../../design-system/icon-button";
import { areaStyle, ChangeKindBadge, LineTotals } from "../transcript/change-footprint";
import type { PreparedFile } from "./change-review-preparation";
import { ChangeRow, fileNotice, lineNumber, type NoteProps } from "./change-rows";

export function ChangedFileHeading({ file }: { file: FootprintFile }) {
  return (
    <h2 className="changed-file-heading" aria-label={fileSummary(file)}>
      <ChangeKindBadge kind={file.source.kind} />
      <span className="footprint-path">
        <span>{file.name}</span>
        {file.directory && (
          <small>
            <bdi>{file.directory}</bdi>
          </small>
        )}
      </span>
      {file.source.lines && <LineTotals lines={file.source.lines} omitZero />}
    </h2>
  );
}

export function ChangedFile({
  footprint,
  file,
  change,
  preparation,
  comparison,
  loading,
  error,
  retry,
  show,
  comment,
  written,
  addComments,
  ...noteProps
}: NoteProps & {
  footprint: ChangeFootprint;
  file: FootprintFile;
  change: ChangeFile | undefined;
  preparation: PreparedFile | undefined;
  comparison: string;
  loading: boolean;
  error: string | undefined;
  retry(): void;
  show(file?: FootprintFile): void;
  comment(file: ChangeFile, line: DiffLine): void;
  written: number;
  addComments(): void;
}) {
  const menu = useContextMenu<{ file: ChangeFile; line: DiffLine }>();
  const rows = useRef<HTMLDivElement>(null);
  const { files, areas, count, lines } = footprint;
  const rank = areas.findIndex((area) => area.files.includes(file));
  const area = areas[rank];
  const listed = area?.files ?? files;
  const index = files.indexOf(file);
  const previous = files[index - 1];
  const next = files[index + 1];
  const first = preparation?.rows.find(
    (row) => row.kind === "line" && row.line.kind !== "context" && row.line.kind !== "header",
  );
  const firstLine =
    change && first?.kind === "line" && reviewAnchor(change, first.line, comparison) ? first.line : undefined;
  const digits = String(
    Math.max(
      0,
      ...(preparation?.rows ?? []).map((row) => (row.kind === "line" ? (lineNumber(row.line) ?? 0) : 0)),
    ),
  ).length;
  return (
    <div className="changed-file" style={areaStyle(Math.max(rank, 0))}>
      <div className={`changed-file-position ${area ? "in-area" : ""}`}>
        {area && <strong>{area.name}</strong>}
        {listed.length > 1 && (
          <span>
            {listed.indexOf(file) + 1} of {listed.length}
          </span>
        )}
        {count > 1 && (
          <button
            type="button"
            aria-label={`Review all ${footprintSummary(footprint)}`}
            onClick={() => show()}
          >
            All {count}
            {lines && <LineTotals lines={lines} />}
            <ChevronRight size={12} />
          </button>
        )}
      </div>
      <div ref={rows} className="changed-file-rows">
        {change && preparation?.rows.length ? (
          <div className="change-rows" style={{ "--gutter": `${digits}ch` } as React.CSSProperties}>
            {preparation.rows.map((row) => (
              <ChangeRow
                key={row.key}
                file={change}
                row={row}
                comment={comment}
                comparison={comparison}
                triggers={menu.triggerProps}
                consumeHold={menu.consumeHold}
                {...noteProps}
              />
            ))}
          </div>
        ) : error ? (
          <div className="changes-message" role="status">
            <h3>Couldn’t Read Changes</h3>
            <p>{error}</p>
            <button type="button" onClick={retry}>
              Try Again
            </button>
          </div>
        ) : (
          <p className="change-notice">
            {change && preparation
              ? fileNotice(change, preparation)
              : loading || change
                ? "Preparing…"
                : "Diff unavailable"}
          </p>
        )}
      </div>
      <div className="changed-file-bar">
        {files.length > 1 && (
          <>
            <IconButton label="Previous File" disabled={!previous} onClick={() => previous && show(previous)}>
              <ChevronLeft size={18} />
            </IconButton>
            <button
              type="button"
              className="changed-file-next"
              disabled={!next}
              onClick={() => next && show(next)}
            >
              <ChevronRight size={18} />
              Next file
            </button>
          </>
        )}
        {written > 0 ? (
          <button type="button" className="primary" onClick={addComments}>
            <MessageSquareText size={16} />
            {written === 1 ? "Add Comment" : `Add ${written} Comments`}
          </button>
        ) : (
          <button
            type="button"
            className="primary"
            disabled={!firstLine}
            onClick={() => change && firstLine && comment(change, firstLine)}
          >
            <MessageSquareText size={16} />
            Comment
          </button>
        )}
      </div>
    </div>
  );
}
