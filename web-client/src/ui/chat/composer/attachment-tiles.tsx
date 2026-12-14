import { AlignLeft, File, RotateCw, X } from "lucide-react";
import { type ReactNode, useEffect, useState } from "react";
import type { PendingUpload } from "../../../workspace/attachment-uploads";
import type { Attachment } from "../../../workspace/composer-draft-store";
import { type DraftPaste, pasteToken } from "../../../workspace/composer-pastes";
import { pastedTextTitle } from "../../../workspace/inline-pasted-text";
import { lineCountLabel } from "../../../workspace/user-message-text";
import { Dialog } from "../../design-system/dialog";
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
  pastes,
  attachments,
  pending,
  hostId,
  cwd,
  recordings,
}: {
  recordings: ReactNode;
  pastes: readonly DraftPaste[];
  attachments: readonly Attachment[];
  pending: readonly PendingUpload[];
  hostId: string | undefined;
  cwd: string;
}) {
  const workspace = useWorkspace();
  const [editing, setEditing] = useState<DraftPaste>();
  return (
    <div className="attachments">
      {recordings}
      {pastes.map((paste) => (
        <div className="attachment-tile paste-tile" key={paste.id}>
          <button
            type="button"
            className="paste-open"
            aria-label={`Pasted text, ${pastedTextTitle(paste.text)}`}
            onClick={() => setEditing(paste)}
          >
            <AlignLeft size={18} />
            <span>
              {pastedTextTitle(paste.text)}
              <small>
                {pasteToken(paste)} · {lineCountLabel(paste.text)}
              </small>
            </span>
          </button>
          <IconButton
            label="Remove pasted text"
            onClick={() => {
              const draft = workspace.draft;
              workspace.updateDraft({
                text: draft.text.replaceAll(pasteToken(paste), ""),
                pastes: (draft.pastes ?? []).filter((entry) => entry.id !== paste.id),
              });
            }}
          >
            <X size={13} />
          </IconButton>
        </div>
      ))}
      {editing && (
        <PastedTextEditor
          text={editing.text}
          close={() => setEditing(undefined)}
          save={(text) => {
            const draft = workspace.draft;
            const pastes = draft.pastes ?? [];
            if (!text.trim())
              workspace.updateDraft({
                text: draft.text.replaceAll(pasteToken(editing), ""),
                pastes: pastes.filter((entry) => entry.id !== editing.id),
              });
            else
              workspace.updateDraft({
                pastes: pastes.map((entry) => (entry.id === editing.id ? { ...entry, text } : entry)),
              });
            setEditing(undefined);
          }}
        />
      )}
      {attachments.map((attachment) => (
        <Tile
          key={attachment.id}
          name={attachment.name}
          label={
            attachment.bytes === undefined
              ? `File, ${attachment.name}, uploaded`
              : `File, ${attachment.name}, ${fileSize(attachment.bytes)}, uploaded`
          }
          image={
            hostId && imageMimeType(attachment.path) ? (
              <HostThumbnail hostId={hostId} path={attachment.path} cwd={cwd} />
            ) : undefined
          }
          status={
            <small>
              {attachment.bytes === undefined ? "Uploaded" : `${fileSize(attachment.bytes)} · Uploaded`}
            </small>
          }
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
        : state.status === "paused"
          ? `upload paused at ${Math.round(state.fraction * 100)} percent, continues automatically`
          : "waiting to upload";
  const progress = state.status !== "failed" && (
    <progress
      className={state.status === "uploading" ? undefined : "waiting"}
      max={1}
      value={state.status === "uploading" || state.status === "paused" ? state.fraction : 0}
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
    <div className={`attachment-tile ${image ? "image" : ""}`} title={label}>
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

function PastedTextEditor({ text, close, save }: { text: string; close(): void; save(text: string): void }) {
  const [value, setValue] = useState(text);
  return (
    <Dialog title="Pasted Text" close={close} wide>
      <textarea
        className="pasted-text-editor"
        aria-label="Pasted text"
        value={value}
        onChange={(event) => setValue(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
            event.preventDefault();
            save(value);
          }
        }}
      />
      <div className="dialog-actions">
        <button type="button" className="secondary" onClick={close}>
          Cancel
        </button>
        <button type="button" className="primary" onClick={() => save(value)}>
          Save
        </button>
      </div>
    </Dialog>
  );
}
