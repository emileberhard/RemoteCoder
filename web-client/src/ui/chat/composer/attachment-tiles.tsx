import { File, RotateCw, X } from "lucide-react";
import { useEffect, useState } from "react";
import type { PendingUpload } from "../../../workspace/attachment-uploads";
import type { Attachment } from "../../../workspace/composer-draft-store";
import { IconButton } from "../../design-system/icon-button";
import { imageMimeType } from "../../files/file-kind";
import { useRun, useWorkspace } from "../../workspace-context";

const sizeFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
export function fileSize(bytes: number) {
  if (bytes < 1000) return `${bytes} bytes`;
  if (bytes < 1_000_000) return `${sizeFormat.format(bytes / 1000)} KB`;
  return `${sizeFormat.format(bytes / 1_000_000)} MB`;
}

export function AttachmentTiles({
  attachments,
  pending,
  hostId,
  cwd,
}: {
  attachments: readonly Attachment[];
  pending: readonly PendingUpload[];
  hostId: string | undefined;
  cwd: string;
}) {
  const workspace = useWorkspace();
  if (!attachments.length && !pending.length) return null;
  return (
    <div className="attachments">
      {attachments.map((attachment) => (
        <Tile
          key={attachment.id}
          name={attachment.name}
          label={`File, ${attachment.name}, ${fileSize(attachment.bytes)}, uploaded`}
          image={
            hostId && imageMimeType(attachment.path) ? (
              <HostThumbnail hostId={hostId} path={attachment.path} cwd={cwd} />
            ) : undefined
          }
          status={<small>{fileSize(attachment.bytes)} · Uploaded</small>}
          remove={() =>
            workspace.updateDraft({
              attachments: workspace.draft.attachments.filter((file) => file.id !== attachment.id),
            })
          }
        />
      ))}
      {pending.map((upload) => (
        <PendingTile key={upload.id} upload={upload} />
      ))}
    </div>
  );
}

function PendingTile({ upload }: { upload: PendingUpload }) {
  const workspace = useWorkspace();
  const run = useRun();
  const { state } = upload;
  const retry = () => run(() => workspace.retryUpload(upload.id));
  const status =
    state.status === "failed"
      ? `upload failed, ${state.error}`
      : state.status === "uploading"
        ? `uploading, ${Math.round(state.fraction * 100)} percent`
        : "waiting to upload";
  const progress = state.status !== "failed" && (
    <progress
      className={state.status === "waiting" ? "waiting" : undefined}
      max={1}
      value={state.status === "uploading" ? state.fraction : 0}
    />
  );
  return (
    <Tile
      name={upload.name}
      label={`File, ${upload.name}, ${fileSize(upload.bytes)}, ${status}`}
      image={
        upload.preview ? (
          <>
            <img src={upload.preview} alt="" />
            {state.status === "failed" ? (
              <button
                type="button"
                className="tile-retry"
                aria-label="Retry upload"
                title="Retry upload"
                onClick={retry}
              >
                <RotateCw size={13} strokeWidth={2.6} />
              </button>
            ) : (
              progress
            )}
          </>
        ) : undefined
      }
      status={
        state.status === "failed" ? (
          <small className="tile-failure">
            <span title={state.error}>{state.error}</span>
            <button type="button" aria-label="Retry upload" title="Retry upload" onClick={retry}>
              <RotateCw size={12} strokeWidth={2.6} />
            </button>
          </small>
        ) : state.status === "waiting" ? (
          <small>{fileSize(upload.bytes)} · Waiting</small>
        ) : (
          progress
        )
      }
      remove={() => workspace.removeUpload(upload.id)}
    />
  );
}

function Tile({
  name,
  label,
  image,
  status,
  remove,
}: {
  name: string;
  label: string;
  image?: React.ReactNode;
  status: React.ReactNode;
  remove(): void;
}) {
  return (
    <div className={`attachment-tile ${image ? "image" : ""}`} role="group" aria-label={label}>
      {image ? (
        <span className="tile-image">{image}</span>
      ) : (
        <>
          <File size={21} />
          <span>
            {name}
            {status}
          </span>
        </>
      )}
      <IconButton label="Remove attachment" onClick={remove}>
        <X size={13} />
      </IconButton>
    </div>
  );
}

function HostThumbnail({ hostId, path, cwd }: { hostId: string; path: string; cwd: string }) {
  const workspace = useWorkspace();
  const [url, setURL] = useState<string>();
  useEffect(() => {
    const controller = new AbortController();
    let retained: string | undefined;
    void workspace.filePreviews
      .read(hostId, path, cwd, controller.signal)
      .then((blob) => {
        if (controller.signal.aborted) return;
        retained = URL.createObjectURL(blob);
        setURL(retained);
      })
      .catch(() => undefined);
    return () => {
      controller.abort();
      if (retained) URL.revokeObjectURL(retained);
      setURL(undefined);
    };
  }, [workspace, hostId, path, cwd]);
  return url ? <img src={url} alt="" /> : <File size={21} />;
}
