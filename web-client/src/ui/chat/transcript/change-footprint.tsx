import { ChevronRight, MessageSquareText } from "lucide-react";
import { type CSSProperties, memo, useState } from "react";
import {
  type ChangeFootprint,
  type FootprintFile,
  fileCount,
  fileSummary,
  footprintSummary,
  footprintTitle,
  type LineCounts,
} from "../../../workspace/change-footprint";

const listedRows = 8;
const areaColors = 5;

export const areaStyle = (rank: number) =>
  ({
    "--area": `var(--area-${Math.min(rank, areaColors - 1)})`,
    "--on-area": `var(--on-area-${Math.min(rank, areaColors - 1)})`,
  }) as CSSProperties;

export function LineTotals({ lines, omitZero = false }: { lines: LineCounts; omitZero?: boolean }) {
  return (
    <span className="line-totals">
      {(!omitZero || lines.additions > 0 || lines.deletions === 0) && (
        <span className="added">+{lines.additions}</span>
      )}
      {(!omitZero || lines.deletions > 0) && <span className="removed">−{lines.deletions}</span>}
    </span>
  );
}

const badges = { added: "A", edited: "M", deleted: "D" } as const;

export function ChangeKindBadge({ kind }: { kind: FootprintFile["source"]["kind"] }) {
  return (
    <span className={`change-kind ${kind}`} aria-hidden="true">
      {badges[kind]}
    </span>
  );
}

function FileList({
  files,
  inArea,
  open,
}: {
  files: FootprintFile[];
  inArea: boolean;
  open(file: FootprintFile): void;
}) {
  const listed = files.length > listedRows ? listedRows - 1 : files.length;
  const next = files[listed];
  return (
    <ul className="footprint-files">
      {files.slice(0, listed).map((file) => {
        const folder = inArea ? file.directoryInArea : file.directory;
        return (
          <li key={file.key}>
            <button type="button" aria-label={fileSummary(file)} onClick={() => open(file)}>
              <ChangeKindBadge kind={file.source.kind} />
              <span className="footprint-path">
                <span>{file.name}</span>
                {folder && (
                  <small>
                    <bdi>{folder}</bdi>
                  </small>
                )}
              </span>
              {file.source.lines && <LineTotals lines={file.source.lines} omitZero />}
              <ChevronRight size={13} />
            </button>
          </li>
        );
      })}
      {next && (
        <li>
          <button type="button" className="footprint-more" onClick={() => open(next)}>
            {files.length - listed} more
          </button>
        </li>
      )}
    </ul>
  );
}

export const ChangeFootprintCard = memo(function ChangeFootprintCard({
  footprint,
  drafts,
  review,
}: {
  footprint: ChangeFootprint;
  drafts: number;
  review(footprint: ChangeFootprint, file?: FootprintFile): void;
}) {
  const [openKey, setOpenKey] = useState<string>();
  const { areas, files } = footprint;
  const opened = areas.findIndex((area) => area.key === openKey);
  const openArea = areas[opened];
  const open = (file: FootprintFile) => review(footprint, file);
  return (
    <section
      className="change-footprint"
      data-transcript-anchor={`footprint-${footprint.turnId}`}
      aria-label="Changed files"
    >
      {(footprint.count > 1 || !footprint.complete) && (
        <button
          type="button"
          className="footprint-header"
          aria-label={footprintSummary(footprint)}
          onClick={() => review(footprint)}
        >
          <span>{footprintTitle(footprint)}</span>
          {drafts > 0 && (
            <span className="footprint-drafts">
              <MessageSquareText size={13} />
              {drafts}
            </span>
          )}
          {footprint.lines && <LineTotals lines={footprint.lines} />}
          <ChevronRight size={14} />
        </button>
      )}
      {areas.length === 0 ? (
        <FileList files={files} inArea={false} open={open} />
      ) : (
        <>
          <div className="footprint-bar" aria-hidden="true">
            {areas.map((area, rank) => (
              <span
                key={area.key}
                className={openArea && rank !== opened ? "dimmed" : undefined}
                style={{ ...areaStyle(rank), flexGrow: area.files.length }}
              />
            ))}
          </div>
          <div className="footprint-chips">
            {areas.map((area, rank) => (
              <button
                key={area.key}
                type="button"
                aria-expanded={rank === opened}
                aria-label={`${area.name}, ${fileCount(area.files.length)}`}
                style={areaStyle(rank)}
                onClick={() => setOpenKey(rank === opened ? undefined : area.key)}
              >
                <span>{area.name}</span>
                <span className="footprint-count">{area.files.length}</span>
              </button>
            ))}
          </div>
          {openArea && (
            <>
              <section className="footprint-area" style={areaStyle(opened)} aria-label={openArea.name}>
                <header>
                  <strong>{openArea.name}</strong>
                  <small>{fileCount(openArea.files.length)}</small>
                  {openArea.lines && <LineTotals lines={openArea.lines} />}
                </header>
                <FileList files={openArea.files} inArea open={open} />
              </section>
              <button type="button" className="footprint-all" onClick={() => review(footprint)}>
                Review all {footprintTitle(footprint)}
                <ChevronRight size={12} />
              </button>
            </>
          )}
        </>
      )}
    </section>
  );
});
