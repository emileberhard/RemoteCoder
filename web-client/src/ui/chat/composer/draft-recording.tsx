import { Captions, X } from "lucide-react";
import { type Ref, useCallback, useRef } from "react";
import type { LocalDictationAudio } from "../../../platform/dictation";
import { downloadPlaybackClip, readPlaybackClips } from "../../../platform/dictation-playback";
import { audioOnlyLabel } from "../../../protocol/boundary";
import type { DictationClip, TextEdit } from "../../../workspace/composer-draft-store";
import { maximumDraftTextLength } from "../../../workspace/composer-draft-store";
import { isChipPaste, nextPasteToken, pasteToken, retainedPastes } from "../../../workspace/composer-pastes";
import { removeDraftRecording } from "../../../workspace/dictation-editor";
import { useWorkspace } from "../../workspace-context";
import { useDictation } from "../media";
import { RecordingPlayer } from "../recording-player";

export function DraftRecordingPill({
  playerKey,
  load,
  local,
  remove,
  convert,
  pending,
}: {
  playerKey: string;
  load?: Parameters<typeof RecordingPlayer>[0]["load"];
  local?: LocalDictationAudio;
  remove(): void;
  convert?: () => void;
  pending?: boolean;
}) {
  return (
    <div className="draft-recording">
      <RecordingPlayer
        key={playerKey}
        load={load}
        durationMs={local?.durationMs}
        levels={local?.levels}
        before={
          <button
            type="button"
            className="recording-action"
            aria-label="Remove recording"
            title="Remove recording"
            onClick={remove}
          >
            <X size={17} />
          </button>
        }
        after={
          convert && (
            <button
              type="button"
              className="recording-action"
              aria-label="Convert recording to text"
              title="Convert recording to text"
              onClick={convert}
            >
              <Captions size={18} />
            </button>
          )
        }
      />
      {pending && (
        <span className="recording-status" role="status">
          Transcribing…
        </span>
      )}
    </div>
  );
}

export function ComposerRecording({
  clip,
  span,
  local,
  pending,
  routeKey,
}: {
  clip?: DictationClip;
  span?: TextEdit;
  local?: LocalDictationAudio;
  pending?: boolean;
  routeKey: string;
}) {
  const workspace = useWorkspace();
  const { execute } = useDictation();
  const draft = workspace.draft;
  const draftKey = workspace.draftKey;
  const hostTarget = workspace.selectedHost?.target;
  const edit = (keepTranscript: boolean) => {
    if (!clip || !span || workspace.draftKey !== draftKey || workspace.draft.revision !== draft.revision)
      return;
    workspace.updateDraft(removeDraftRecording(draft, clip, span, keepTranscript), draftKey, span);
  };
  return (
    <DraftRecordingPill
      playerKey={JSON.stringify([draftKey, routeKey, local?.id ?? clip?.uploadId, clip?.sha256])}
      local={local}
      pending={pending}
      load={
        local
          ? async () => local
          : clip && hostTarget?.hostId === clip.hostId
            ? async (signal) => {
                const [details] = await readPlaybackClips(
                  workspace.featureTransport(hostTarget),
                  {
                    uploadId: clip.uploadId,
                    sha256: clip.sha256,
                  },
                  signal,
                );
                if (!details) throw new Error("Recording unavailable");
                const blob = await downloadPlaybackClip(clip.hostId, details, signal);
                return { blob, durationMs: details.durationMs, levels: details.levels };
              }
            : undefined
      }
      remove={
        pending
          ? () => {
              if (local) execute((dictation) => dictation.discardFinishing(local.id));
            }
          : () => edit(false)
      }
      convert={
        clip && span && draft.text.slice(span.start, span.end) !== audioOnlyLabel
          ? () => edit(true)
          : undefined
      }
    />
  );
}

export function ComposerTextField({
  span,
  fieldRef,
  label = "Message",
  placeholder,
  send,
  stop,
  attach,
}: {
  span: TextEdit;
  fieldRef?: Ref<HTMLTextAreaElement>;
  label?: string;
  placeholder?: string;
  send(): void;
  stop?: () => void;
  attach(files: FileList): void;
}) {
  const workspace = useWorkspace();
  const draft = workspace.draft;
  const key = workspace.draftKey;
  const text = draft.text.slice(span.start, span.end);
  const input = useRef<{ text: string; key: string; edit: TextEdit; kind: string }>(undefined);
  const bind = useCallback(
    (field: HTMLTextAreaElement | null) => {
      const cleanup = typeof fieldRef === "function" ? fieldRef(field) : undefined;
      if (fieldRef && typeof fieldRef !== "function") fieldRef.current = field;
      if (!field) return;
      const record = (event: InputEvent) => {
        input.current = {
          key: workspace.draftKey,
          text: field.value,
          kind: event.inputType,
          edit: { start: field.selectionStart, end: field.selectionEnd },
        };
      };
      field.addEventListener("beforeinput", record);
      return () => {
        field.removeEventListener("beforeinput", record);
        if (typeof cleanup === "function") cleanup();
        else if (typeof fieldRef === "function") fieldRef(null);
        else if (fieldRef) fieldRef.current = null;
        input.current = undefined;
      };
    },
    [fieldRef, workspace],
  );
  const replace = (value: string, localEdit?: TextEdit, pasted?: string) => {
    const current = workspace.draft;
    if (workspace.draftKey !== key || draft.text !== current.text) return;
    const updated = current.text.slice(0, span.start) + value + current.text.slice(span.end);
    if (updated === current.text && (!localEdit || localEdit.start === localEdit.end)) return;
    const delta = value.length - text.length;
    const precise =
      localEdit &&
      localEdit.start >= 0 &&
      localEdit.end <= text.length &&
      localEdit.end + delta >= localEdit.start &&
      value.startsWith(text.slice(0, localEdit.start)) &&
      value.slice(localEdit.end + delta) === text.slice(localEdit.end);
    const edit = precise
      ? { start: span.start + localEdit.start, end: span.start + localEdit.end }
      : undefined;
    const pastes = current.pastes ?? [];
    const retained = retainedPastes(
      updated,
      pasted ? [...pastes, { id: crypto.randomUUID(), token: nextPasteToken(pastes), text: pasted }] : pastes,
    );
    workspace.updateDraft(
      retained.length === pastes.length && !pasted ? { text: updated } : { text: updated, pastes: retained },
      key,
      edit ?? (span.start === 0 && span.end === current.text.length ? undefined : span),
    );
  };
  const changed = (field: HTMLTextAreaElement) => {
    const recorded = input.current;
    input.current = undefined;
    let edit: TextEdit | undefined;
    if (recorded?.key === key && recorded.text === text) {
      edit = recorded.edit;
      const removed = text.length - field.value.length;
      if (edit.start === edit.end && removed > 0) {
        if (recorded.kind.endsWith("Backward")) edit = { start: edit.start - removed, end: edit.end };
        if (recorded.kind.endsWith("Forward")) edit = { start: edit.start, end: edit.end + removed };
      }
    }
    replace(field.value, edit);
  };
  return (
    <textarea
      ref={bind}
      aria-label={label}
      placeholder={placeholder}
      value={text}
      maxLength={Math.max(0, maximumDraftTextLength - (draft.text.length - text.length))}
      onInput={(event) => changed(event.currentTarget)}
      onChange={(event) => changed(event.currentTarget)}
      onKeyDown={(event) => {
        if (event.nativeEvent.isComposing) return;
        if (event.key === "Enter" && !event.shiftKey && !event.altKey) {
          event.preventDefault();
          send();
        } else if (event.key === "Escape" && stop && !document.querySelector("dialog[open], :popover-open")) {
          event.preventDefault();
          event.stopPropagation();
          stop();
        }
      }}
      onPaste={(event) => {
        if (event.clipboardData.files.length) {
          event.preventDefault();
          attach(event.clipboardData.files);
          return;
        }
        const pasted = event.clipboardData.getData("text/plain");
        if (!isChipPaste(pasted)) return;
        event.preventDefault();
        const field = event.currentTarget;
        const { selectionStart: start, selectionEnd: end } = field;
        const token = pasteToken({ token: nextPasteToken(draft.pastes ?? []) });
        replace(text.slice(0, start) + token + text.slice(end), { start, end }, pasted);
        const caret = start + token.length;
        requestAnimationFrame(() => field.setSelectionRange(caret, caret));
      }}
      disabled={!workspace.selectedHost}
      rows={1}
    />
  );
}
