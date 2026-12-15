import { ChevronRight, Maximize2 } from "lucide-react";
import { useState } from "react";
import { type ChangeLineTotals, editOriginLabel } from "../../../workspace/conversation-changes";
import type { ReplyEdits } from "../../../workspace/reply-edits";

function Counts({ value }: { value: ChangeLineTotals }) {
  return (
    <span className="change-counts">
      <span className="added">+{value.additions}</span> <span className="removed">−{value.deletions}</span>
    </span>
  );
}

function Preview({ file }: { file: ReplyEdits["files"][number] }) {
  const more = file.additions + file.deletions - file.lines.length;
  return (
    <>
      {editOriginLabel(file.origin) && <small>{editOriginLabel(file.origin)}</small>}
      {file.count > 1 && (
        <small>
          Edit {file.count} of {file.count}
        </small>
      )}
      {file.missing ? (
        <small>Diff unavailable</small>
      ) : file.lines.length === 0 ? (
        file.clipped ? null : (
          <small>No lines to preview</small>
        )
      ) : (
        file.lines.map((line) => (
          <div key={line.offset} className={`change-line ${line.kind}`}>
            <span className="change-number">
              {line.kind === "addition" ? line.newNumber : line.oldNumber}
            </span>
            <span className="change-marker">{line.kind === "addition" ? "+" : "−"}</span>
            <code>{line.text}</code>
          </div>
        ))
      )}
      {file.clipped ? (
        <small>
          {file.lines.length ? "Excerpt · Open review for the full edit" : "Open review for the full edit"}
        </small>
      ) : (
        more > 0 && (
          <small>
            {more} more {more === 1 ? "line" : "lines"}
          </small>
        )
      )}
    </>
  );
}

export function ReplyEditsRow({
  edits,
  drafts,
  review,
}: {
  edits: ReplyEdits;
  drafts: number;
  review(path?: string): void;
}) {
  const [expanded, setExpanded] = useState(false);
  const [selected, setSelected] = useState<string>();
  const one = edits.totals.files === 1 ? edits.files[0] : undefined;
  const more = edits.totals.files - edits.files.length;
  const summary = edits.interrupted
    ? "Edits before interruption"
    : edits.committedOnly
      ? one
        ? `${one.label} · Committed`
        : `${edits.totals.files} files committed`
      : edits.observedCount
        ? one
          ? `${one.label} · Changed during reply`
          : edits.observedCount === edits.totals.files
            ? `${edits.totals.files} files changed during reply`
            : `${edits.totals.files - edits.observedCount} edited · ${edits.observedCount} observed`
        : (one?.label ?? `${edits.totals.files} files edited`);
  return (
    <section className="reply-edits">
      <button type="button" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
        <span>{summary}</span>
        {edits.totals.lines ? (
          <Counts value={edits.totals.lines} />
        ) : (
          one && one.count > 1 && <span>{one.count} edits</span>
        )}
        <ChevronRight size={14} />
        {drafts > 0 && (
          <span className="reply-draft">
            {drafts} {drafts === 1 ? "draft" : "drafts"}
          </span>
        )}
      </button>
      {edits.missing > 0 &&
        (!expanded || edits.missing > edits.files.filter((file) => file.missing).length) && (
          <small>
            {edits.missing} {edits.missing === 1 ? "diff" : "diffs"} unavailable
          </small>
        )}
      {expanded && (
        <div className="reply-preview">
          {one ? (
            <>
              {summary !== one.label && <small>{one.label}</small>}
              <Preview file={one} />
            </>
          ) : (
            edits.files.map((file) => (
              <div key={file.path}>
                <button
                  type="button"
                  aria-expanded={selected === file.path}
                  onClick={() => setSelected(selected === file.path ? undefined : file.path)}
                >
                  <span>{file.label}</span>
                  {file.missing ? (
                    <span className="reply-missing">Diff unavailable</span>
                  ) : file.count > 1 ? (
                    <span>{file.count} edits</span>
                  ) : (
                    file.hasLineCounts && <Counts value={file} />
                  )}
                  <ChevronRight size={14} />
                </button>
                {selected === file.path && <Preview file={file} />}
              </div>
            ))
          )}
          {more > 0 && (
            <small>
              And {more} more {more === 1 ? "file" : "files"}
            </small>
          )}
          {edits.incomplete ? (
            <small>Some edits may be missing.</small>
          ) : (
            edits.commands > 0 &&
            !edits.hasShellRecord && (
              <small>
                {edits.commands === 1
                  ? "1 command ran. Some changes may be missing."
                  : `${edits.commands} commands ran. Some changes may be missing.`}
              </small>
            )
          )}
          <button type="button" className="reply-review" onClick={() => review(one?.path ?? selected)}>
            {one || edits.incomplete ? "Review changes" : `Review all ${edits.totals.files} files`}
            <Maximize2 size={15} />
          </button>
        </div>
      )}
    </section>
  );
}
