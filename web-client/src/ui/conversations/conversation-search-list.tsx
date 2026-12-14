import { SearchX, Sparkles } from "lucide-react";
import {
  additionalHitLabel,
  type ConversationSearchRow,
  type ConversationSearchSnapshot,
  isSearchComplete,
  type SearchTextSegment,
  searchStatusSummary,
} from "../../workspace/conversation-search";
import { ProviderMark } from "../design-system/provider-mark";
import { age } from "../formatting";
import { useWorkspace } from "../workspace-context";

const sectionTitles = { titles: "Titles", messages: "Messages", meaning: "By meaning" } as const;

function Segments({ segments }: { segments: readonly SearchTextSegment[] }) {
  return segments.map((segment, index) =>
    segment.strong ? (
      // biome-ignore lint/suspicious/noArrayIndexKey: segments are positional and immutable
      <strong key={index}>{segment.text}</strong>
    ) : (
      segment.text
    ),
  );
}

function SearchResultRow({ row, open }: { row: ConversationSearchRow; open(): void }) {
  const hits = additionalHitLabel(row.additionalHitCount);
  return (
    <button type="button" className="history-row search-result" onClick={open}>
      <span className="history-row-content">
        <span className="history-row-top">
          <span className={`history-title ${row.headline.kind === "untitled" ? "untitled" : ""}`}>
            {row.headline.kind === "title" ? (
              row.headline.text
            ) : row.headline.kind === "excerpt" ? (
              <Segments segments={row.headline.segments} />
            ) : (
              "Untitled"
            )}
          </span>
          {row.recency !== undefined && <small className="history-age">{age(row.recency)}</small>}
        </span>
        <span className="history-meta">
          <ProviderMark provider={row.provider} />
          {row.folder && <span className="history-path">{row.folder}</span>}
          {row.hostName && <span className="history-host">· {row.hostName}</span>}
          {hits && <small className="search-hits">{hits}</small>}
        </span>
        {row.excerpt && (
          <span className={`search-excerpt ${row.section === "meaning" ? "meaning" : ""}`}>
            <Segments segments={row.excerpt} />
          </span>
        )}
      </span>
    </button>
  );
}

export function ConversationSearchList({
  search,
  open,
  ask,
}: {
  search: ConversationSearchSnapshot;
  open(row: ConversationSearchRow): void;
  ask(): void;
}) {
  const workspace = useWorkspace();
  const summary = searchStatusSummary(search.status);
  const empty = search.active && search.sections.every((section) => !section.rows.length);
  return (
    <>
      {search.sections.map(
        (section) =>
          section.rows.length > 0 && (
            <section key={section.kind} aria-label={sectionTitles[section.kind]}>
              <h3 className="section-header">{sectionTitles[section.kind]}</h3>
              {section.visibleRows.map((row) => (
                <SearchResultRow key={row.id} row={row} open={() => open(row)} />
              ))}
              {section.hiddenRowCount > 0 && (
                <button
                  type="button"
                  className="show-more"
                  onClick={() => workspace.revealSearchSection(section.kind)}
                >
                  Show {section.hiddenRowCount} more
                </button>
              )}
            </section>
          ),
      )}
      {empty && isSearchComplete(search.status) && (
        <div className="empty-card">
          <SearchX size={22} />
          <strong>No matches in indexed messages</strong>
        </div>
      )}
      <p className="search-status" role="status">
        {search.status.searching && <span className="row-spinner" aria-hidden="true" />}
        <span>{summary ?? " "}</span>
      </p>
      <button type="button" className="show-more search-ask" onClick={ask}>
        <Sparkles size={15} aria-hidden="true" />
        Ask an agent
      </button>
    </>
  );
}
