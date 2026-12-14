import { Copy, File } from "lucide-react";
import { useState } from "react";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { MenuItem } from "../../design-system/menu";
import { imageMimeType } from "../../files/file-kind";
import { FilePreview } from "../../files/preview";
import { basename } from "../../formatting";
import { useRun } from "../../workspace-context";
import { HostImagePreview } from "../transcript/viewed-media";

export const sentPhoto = (path: string) => imageMimeType(path) !== undefined;

export function adjacentRuns<T>(items: readonly T[], matches: (item: T) => boolean) {
  const runs: { matches: boolean; items: T[] }[] = [];
  for (const item of items) {
    const matched = matches(item);
    const last = runs.at(-1);
    if (last?.matches === matched) last.items.push(item);
    else runs.push({ matches: matched, items: [item] });
  }
  return runs;
}

export function HostAttachment({ path, hostId, cwd }: { path: string; hostId: string; cwd: string }) {
  const run = useRun();
  const menu = useContextMenu<true>();
  const name = basename(path);
  const type = imageMimeType(path);
  const [preview, setPreview] = useState(false);
  const triggers = menu.triggerProps(true);
  return (
    <>
      <span
        className="host-attachment"
        role="none"
        {...triggers}
        onContextMenu={(event) => {
          event.stopPropagation();
          triggers.onContextMenu(event);
        }}
        onPointerDown={(event) => {
          event.stopPropagation();
          triggers.onPointerDown(event);
        }}
        onClickCapture={(event) => {
          if (!menu.consumeHold()) return;
          event.preventDefault();
          event.stopPropagation();
        }}
      >
        {type ? (
          <HostImagePreview media={{ path, name, mimeType: type }} hostId={hostId} cwd={cwd} />
        ) : (
          <button
            type="button"
            className="attachment-link"
            aria-label={`File ${name}`}
            onClick={() => setPreview(true)}
          >
            <File size={15} />
            {name}
          </button>
        )}
      </span>
      {preview && <FilePreview path={path} hostId={hostId} cwd={cwd} close={() => setPreview(false)} />}
      <ContextMenu surface={menu.surface}>
        {menu.subject && (
          <MenuItem icon={<Copy size={16} />} onSelect={() => run(() => navigator.clipboard.writeText(path))}>
            Copy Path
          </MenuItem>
        )}
      </ContextMenu>
    </>
  );
}
