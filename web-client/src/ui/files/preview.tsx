import { File } from "lucide-react";
import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { resolvedHostPath } from "../../platform/host-files";
import { type MarkdownBlocks, MarkdownRendering } from "../../rendering";
import { codeBlockAction, hostLink, MarkdownBlock } from "../chat/transcript/markdown-block";
import { Dialog } from "../design-system/dialog";
import { basename } from "../formatting";
import { useRead } from "../remote-operations";
import { useRun, useWorkspace } from "../workspace-context";
import { downloadFile } from "./download";
import { byteCount, filePreviewKind, imageMimeType } from "./file-kind";

type Target = Readonly<{ path: string; line?: number }>;

const textLimit = 512 * 1024;
const markdownLimit = 2 * 1024 * 1024;

export const FilePreview = memo(function FilePreview({
  path,
  hostId,
  cwd,
  line,
  close,
}: {
  path: string;
  hostId: string;
  cwd: string;
  line?: number;
  close(): void;
}) {
  const [target, setTarget] = useState<Target>({ path, ...(line ? { line } : {}) });
  return (
    <Dialog title={basename(target.path)} close={close} wide>
      <FileContent key={target.path} target={target} hostId={hostId} cwd={cwd} open={setTarget} />
    </Dialog>
  );
});

function FileContent({
  target: { path, line },
  hostId,
  cwd,
  open,
}: {
  target: Target;
  hostId: string;
  cwd: string;
  open(target: Target): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const kind = filePreviewKind(path);
  const [url, setURL] = useState<string>();
  const [showsSource, setShowsSource] = useState(false);
  const [htmlLoaded, setHTMLLoaded] = useState(false);
  const preview = useRead(JSON.stringify([hostId, path, cwd, kind]), async (signal) => {
    if (kind === "html") return {};
    if (kind === "file")
      return { metadata: await workspace.filePreviews.metadata(hostId, path, cwd, signal) };
    const blob = await workspace.filePreviews.read(hostId, path, cwd, signal);
    if (kind === "pdf" || kind === "image")
      return {
        blob: new Blob([blob], {
          type: kind === "pdf" ? "application/pdf" : (imageMimeType(path) ?? blob.type),
        }),
      };
    if (blob.size > (kind === "markdown" ? markdownLimit : textLimit))
      throw new Error("This file is too large to preview. Download it to read the full file.");
    return { text: await blob.text() };
  });
  useEffect(() => {
    if (!preview.value?.blob) return;
    const retained = URL.createObjectURL(preview.value.blob);
    setURL(retained);
    return () => {
      URL.revokeObjectURL(retained);
      setURL(undefined);
    };
  }, [preview.value]);
  const text = preview.value?.text;
  const rendered = useRenderedMarkdown(kind === "markdown" ? text : undefined);
  const pre = useRef<HTMLPreElement>(null);
  const mark = useRef<HTMLElement>(null);
  const selected = useMemo(() => {
    if (text === undefined || line === undefined) return;
    const lines = text.split("\n");
    if (line < 1 || line > lines.length) return;
    return {
      before: lines.slice(0, line - 1).join("\n") + (line > 1 ? "\n" : ""),
      selected: lines[line - 1],
      after: line < lines.length ? `\n${lines.slice(line).join("\n")}` : "",
    };
  }, [text, line]);
  const renders = kind === "markdown" && !showsSource;
  useLayoutEffect(() => {
    if (renders || !selected || !pre.current || !mark.current) return;
    pre.current.scrollTop = mark.current.offsetTop - pre.current.clientHeight / 2;
  }, [selected, renders]);
  const directory = path.slice(0, path.lastIndexOf("/")) || "/";
  const markdown = useRef<HTMLDivElement>(null);
  const showsRendered = Boolean(renders && rendered && !rendered.error);
  useEffect(() => {
    const element = markdown.current;
    if (!showsRendered || !element) return;
    const handler = (event: MouseEvent) => {
      const clicked = event.target as HTMLElement;
      const link = hostLink(clicked);
      if (link) {
        event.preventDefault();
        open(link);
        return;
      }
      void codeBlockAction(clicked).catch((error) => workspace.report(error));
    };
    element.addEventListener("click", handler);
    return () => element.removeEventListener("click", handler);
  }, [showsRendered, open, workspace]);
  const metadata = preview.value?.metadata;
  return (
    <>
      {preview.error ? (
        <div className="inline-error">
          <span>{preview.error}</span>
          <button type="button" onClick={preview.refresh}>
            Retry
          </button>
        </div>
      ) : kind === "html" ? (
        <div className="file-html">
          <iframe
            src={`/api/hosts/${encodeURIComponent(hostId)}/files/html?${new URLSearchParams({ path: resolvedHostPath(path, cwd) })}`}
            title={basename(path)}
            sandbox="allow-scripts allow-modals allow-popups allow-popups-to-escape-sandbox"
            referrerPolicy="no-referrer"
            onLoad={() => setHTMLLoaded(true)}
          />
          {!htmlLoaded && (
            <p className="subtle" role="status">
              Opening HTML…
            </p>
          )}
        </div>
      ) : metadata ? (
        <div className="file-details">
          <h3>
            <File size={20} />
            {metadata.name}
          </h3>
          <p className="subtle">This file is ready to download.</p>
          <dl className="inspector-fields">
            <dt>Size</dt>
            <dd>{byteCount(metadata.bytes)}</dd>
            {metadata.modifiedAt !== undefined && (
              <>
                <dt>Modified</dt>
                <dd>{new Date(metadata.modifiedAt * 1000).toLocaleString()}</dd>
              </>
            )}
          </dl>
          <p className="subtle selectable">{metadata.path}</p>
        </div>
      ) : url && kind === "image" ? (
        <img className="viewed-media-full" src={url} alt={basename(path)} />
      ) : url ? (
        <iframe className="file-pdf" src={url} title={basename(path)} />
      ) : renders && rendered ? (
        rendered.error ? (
          <div className="inline-error">
            <span>{rendered.error}</span>
          </div>
        ) : (
          <div ref={markdown} className="file-markdown">
            {rendered.blocks.map(
              (html, index) =>
                typeof html === "string" && (
                  <MarkdownBlock key={String(index)} html={html} complete hostId={hostId} cwd={directory} />
                ),
            )}
          </div>
        )
      ) : text !== undefined && !renders ? (
        <pre ref={pre} className="file-text">
          {selected ? (
            <>
              {selected.before}

              <mark ref={mark}>{selected.selected}</mark>
              {selected.after}
            </>
          ) : (
            text
          )}
        </pre>
      ) : (
        <p className="subtle" role="status">
          Loading preview…
        </p>
      )}
      <div className="panel-actions">
        {kind === "markdown" && text !== undefined && (
          <button type="button" onClick={() => setShowsSource((value) => !value)}>
            {showsSource ? "Rendered" : "Source"}
          </button>
        )}
        <button type="button" onClick={() => run(() => downloadFile(hostId, path, cwd))}>
          Download
        </button>
        <button type="button" onClick={() => run(() => navigator.clipboard.writeText(path))}>
          Copy path
        </button>
        {text !== undefined && (
          <button type="button" onClick={() => run(() => navigator.clipboard.writeText(text))}>
            Copy text
          </button>
        )}
      </div>
    </>
  );
}

function useRenderedMarkdown(source: string | undefined) {
  const [result, setResult] = useState<MarkdownBlocks>();
  useEffect(() => {
    if (source === undefined) return;
    const rendering = new MarkdownRendering((_, blocks) => setResult(blocks));
    rendering.update("file", source, 1, true);
    return () => {
      rendering.dispose();
      setResult(undefined);
    };
  }, [source]);
  return result;
}
