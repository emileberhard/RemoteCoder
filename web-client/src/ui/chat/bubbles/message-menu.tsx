import { Copy, FileText, GitBranch, GitCompareArrows, Share, SquarePen, Trash2 } from "lucide-react";
import type { RefObject } from "react";
import { ContextMenu } from "../../design-system/context-menu";
import { MenuItem } from "../../design-system/menu";
import { useRun } from "../../workspace-context";
import { renderedPlainText } from "./rendered-plain-text";

export type MessageMenuActions = Readonly<{
  text: string;
  rendered?: RefObject<HTMLElement | null>;
  remove?: () => unknown;
  editAsFork?: () => unknown;
  forkFromHere?: () => unknown;
  countChanges?: () => unknown;
}>;

export function MessageMenu({
  surface,
  open,
  actions,
}: {
  surface: RefObject<HTMLDivElement | null>;
  open: boolean;
  actions: MessageMenuActions;
}) {
  const run = useRun();
  const copy = (text: string) => run(() => navigator.clipboard.writeText(text));
  const share = typeof navigator.share === "function";
  return (
    <ContextMenu surface={surface}>
      {open && (
        <>
          {actions.remove && (
            <MenuItem icon={<Trash2 size={16} />} onSelect={() => run(actions.remove ?? (() => undefined))}>
              Remove
            </MenuItem>
          )}
          <MenuItem
            icon={<Copy size={16} />}
            onSelect={() => {
              const rendered = actions.rendered?.current;
              copy(rendered ? renderedPlainText(rendered) : actions.text);
            }}
          >
            Copy
          </MenuItem>
          {actions.rendered && (
            <MenuItem icon={<FileText size={16} />} onSelect={() => copy(actions.text)}>
              Copy as Markdown
            </MenuItem>
          )}
          {share && (
            <MenuItem
              icon={<Share size={16} />}
              onSelect={() =>
                run(() =>
                  navigator.share({ text: actions.text }).catch((error: unknown) => {
                    if (!(error instanceof DOMException && error.name === "AbortError")) throw error;
                  }),
                )
              }
            >
              Share
            </MenuItem>
          )}
          {actions.editAsFork && (
            <MenuItem
              icon={<SquarePen size={16} />}
              onSelect={() => run(actions.editAsFork ?? (() => undefined))}
            >
              Edit as Fork
            </MenuItem>
          )}
          {actions.forkFromHere && (
            <MenuItem
              icon={<GitBranch size={16} />}
              onSelect={() => run(actions.forkFromHere ?? (() => undefined))}
            >
              Fork from Here
            </MenuItem>
          )}
          {actions.countChanges && (
            <MenuItem
              icon={<GitCompareArrows size={16} />}
              onSelect={() => run(actions.countChanges ?? (() => undefined))}
            >
              Count Changes from Here
            </MenuItem>
          )}
        </>
      )}
    </ContextMenu>
  );
}
