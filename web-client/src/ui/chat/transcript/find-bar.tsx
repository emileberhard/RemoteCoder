import { ChevronDown, ChevronUp, CircleX, Search } from "lucide-react";
import { useEffect, useRef } from "react";
import { IconButton } from "../../design-system/icon-button";

export function FindBar({
  find,
  setQuery,
  move,
  close,
}: {
  find: Readonly<{ query: string; focus: number; count: number; index?: number }>;
  setQuery(query: string): void;
  move(direction: "next" | "previous"): void;
  close(): void;
}) {
  const field = useRef<HTMLInputElement>(null);
  useEffect(() => {
    if (find.focus) field.current?.select();
  }, [find.focus]);
  const hasMatches = find.count > 0;
  return (
    <search className="find-bar">
      <Search size={14} aria-hidden="true" />
      <input
        ref={field}
        type="search"
        placeholder="Find in Conversation"
        aria-label="Find in Conversation"
        value={find.query}
        onChange={(event) => setQuery(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter") {
            event.preventDefault();
            move(event.shiftKey ? "previous" : "next");
          } else if (event.key === "Escape") {
            event.preventDefault();
            close();
          }
        }}
      />
      {find.query && (
        <output className="find-status">
          {find.index === undefined ? "No matches" : `${find.index + 1} of ${find.count}`}
        </output>
      )}
      <IconButton label="Previous Match" disabled={!hasMatches} onClick={() => move("previous")}>
        <ChevronUp size={15} />
      </IconButton>
      <IconButton label="Next Match" disabled={!hasMatches} onClick={() => move("next")}>
        <ChevronDown size={15} />
      </IconButton>
      <IconButton label="Close Find" onClick={close}>
        <CircleX size={15} />
      </IconButton>
    </search>
  );
}
