import { ChevronLeft, ChevronRight, MessageSquareText } from "lucide-react";
import { useState } from "react";
import {
  type ChangeFootprint,
  type FootprintFile,
  fileSummary,
  footprintCount,
  footprintSummary,
} from "../../../workspace/change-footprint";
import { type DiffLine, lineNumber, type ReviewedFile } from "../../../workspace/conversation-changes";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { IconButton } from "../../design-system/icon-button";
import { areaStyle, ChangeKindBadge, LineTotals } from "../transcript/change-footprint";
import type { PreparedFile } from "./change-review-preparation";
import {
  ChangeRow,
  fileNotice,
  LineActions,
  type LineSubject,
  lineStep,
  type NoteProps,
} from "./change-rows";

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
  loading,
  error,
  retry,
  show,
  comment,
  written,
  canAddComments,
  addComments,
  ...noteProps
}: NoteProps & {
  footprint: ChangeFootprint;
  file: FootprintFile;
  change: ReviewedFile | undefined;
  preparation: PreparedFile | undefined;
  loading: boolean;
  error: string | undefined;
  retry(): void;
  show(file?: FootprintFile): void;
  comment(file: ReviewedFile, line: DiffLine): void;
  written: number;
  canAddComments: boolean;
  addComments(): void;
}) {
  const menu = useContextMenu<LineSubject>();
  const [lineLimit, setLineLimit] = useState(lineStep);
  const rows = preparation?.rows.slice(0, lineLimit) ?? [];
  const hidden = (preparation?.rows.length ?? 0) - rows.length;
  const { files, areas, count, lines } = footprint;
  const rank = areas.findIndex((area) => area.files.includes(file));
  const area = areas[rank];
  const listed = area?.files ?? files;
  const index = files.indexOf(file);
  const previous = files[index - 1];
  const next = files[index + 1];
  const first = preparation?.rows.find((row) => row.kind === "line" && row.line.kind !== "context");
  const firstLine = first?.kind === "line" ? first.line : undefined;
  const digits = String(
    Math.max(0, ...rows.map((row) => (row.kind === "line" ? (lineNumber(row.line) ?? 0) : 0))),
  ).length;
  return (
    <div className="changed-file" style={areaStyle(Math.max(rank, 0))}>
      {count > 1 && (
        <div className={`changed-file-position ${area ? "in-area" : ""}`}>
          {area && <strong>{area.name}</strong>}
          {listed.length > 1 && (
            <span>
              {listed.indexOf(file) + 1} of {listed.length}
            </span>
          )}
          <button
            type="button"
            aria-label={`Review all ${footprintSummary(footprint)}`}
            onClick={() => show()}
          >
            All {footprintCount(footprint)}
            {lines && <LineTotals lines={lines} />}
            <ChevronRight size={12} />
          </button>
        </div>
      )}
      <div className="changed-file-rows">
        {change && rows.length ? (
          <div className="change-rows" style={{ "--gutter": `${digits}ch` } as React.CSSProperties}>
            {rows.map((row) => (
              <ChangeRow
                key={row.key}
                file={change}
                row={row}
                comment={comment}
                triggers={menu.triggerProps}
                consumeHold={menu.consumeHold}
                {...noteProps}
              />
            ))}
            {hidden > 0 && (
              <button
                type="button"
                className="change-more"
                onClick={() => setLineLimit((limit) => limit + lineStep)}
              >
                Show {Math.min(hidden, lineStep).toLocaleString()} more lines
              </button>
            )}
            <ContextMenu surface={menu.surface}>
              {menu.subject && <LineActions {...menu.subject} comment={comment} />}
            </ContextMenu>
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
          <button type="button" className="primary" disabled={!canAddComments} onClick={addComments}>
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
