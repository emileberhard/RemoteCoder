import { Copy, File } from "lucide-react";
import { useState } from "react";
import { ContextMenu, useContextMenu } from "../../design-system/context-menu";
import { MenuItem } from "../../design-system/menu";
import { downloadFile } from "../../files/download";
import { FilePreview, filePreviewKind, imageMimeType } from "../../files/preview";
import { basename } from "../../formatting";
import { useRun } from "../../workspace-context";
import { HostImagePreview } from "../transcript/viewed-media";

export function HostAttachment({ path, hostId, cwd }: { path: string; hostId: string; cwd: string }) {
  const run = useRun();
  const menu = useContextMenu<true>();
  const name = basename(path);
  const type = imageMimeType(path);
  const kind = filePreviewKind(path);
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
            onClick={() => (kind ? setPreview(true) : run(() => downloadFile(hostId, path, cwd)))}
          >
            <File size={15} />
            {name}
          </button>
        )}
      </span>
      {preview && kind && (
        <FilePreview path={path} hostId={hostId} cwd={cwd} kind={kind} close={() => setPreview(false)} />
      )}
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
