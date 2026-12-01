import { memo, useContext, useEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { browserDiagrams, type DiagramResult } from "../../../platform/diagrams";
import { DiagramThemeContext } from "../../design-system/appearance";
import { saveBlob } from "../../files/download";
import { codeSnippetFilename, imageMimeType } from "../../files/file-kind";
import { DiagramViewer } from "./diagram-viewer";
import { HostImagePreview } from "./viewed-media";

export const MarkdownBlock = memo(function MarkdownBlock({
  html,
  complete,
  hostId,
  cwd,
}: {
  html: string;
  complete: boolean;
  hostId: string;
  cwd: string;
}) {
  const root = useRef<HTMLDivElement>(null);
  const [images, setImages] = useState<{ target: HTMLElement; path: string; caption: string; key: string }[]>(
    [],
  );
  const imageIdentity = useRef(0);
  useEffect(() => {
    const element = root.current;
    if (!element || !complete || !html) {
      setImages([]);
      return;
    }
    setImages(
      [...element.querySelectorAll<HTMLElement>("[data-host-image]")].slice(0, 16).map((target) => ({
        target,
        key: String(++imageIdentity.current),
        path: target.dataset.hostImage ?? "",
        caption: target.dataset.hostCaption || "Image",
      })),
    );
  }, [html, complete]);
  const dark = useContext(DiagramThemeContext);
  const [viewer, setViewer] = useState<{ diagram: DiagramResult; source: string }>();
  const terminal = complete && html.includes('data-mermaid-complete="false"');
  useEffect(() => {
    const element = root.current;
    if (!element || !html) return;
    const lifetimes: { dispose(): void }[] = [];
    for (const block of Array.from(element.querySelectorAll<HTMLElement>("[data-mermaid-source]")).slice(
      0,
      16,
    )) {
      const preview = block.querySelector<HTMLElement>(".diagram-preview");
      const status = block.querySelector<HTMLElement>(".diagram-status");
      const source = block.querySelector<HTMLDetailsElement>(".diagram-source");
      const retry = block.querySelector<HTMLButtonElement>("[data-retry-diagram]");
      const opener = block.querySelector<HTMLButtonElement>("[data-open-diagram]");
      if (!preview) continue;
      let lifetime: { dispose(): void } | undefined;
      let ready: DiagramResult | undefined;
      const open = () => {
        if (ready) setViewer({ diagram: ready, source: block.dataset.mermaidSource ?? "" });
      };
      const mount = () => {
        lifetime?.dispose();
        lifetime = browserDiagrams.mount(preview, block.dataset.mermaidSource ?? "", {
          dark,
          complete: terminal || block.dataset.mermaidComplete === "true",
          onState: (state) => {
            block.dataset.diagramStatus = state.status;
            if (status)
              status.textContent =
                state.status === "failed"
                  ? (state.error ?? "Diagram could not be rendered")
                  : state.status === "rendering"
                    ? "Drawing diagram…"
                    : !terminal && block.dataset.mermaidComplete !== "true"
                      ? "Diagram is being written"
                      : "";
            if (retry) retry.hidden = state.status !== "failed";
            ready = state.status === "ready" ? state.result : undefined;
            if (opener) opener.hidden = !ready;
            preview.classList.toggle("opens", Boolean(ready));
            if (state.status === "ready" && source) source.open = false;
          },
        });
      };
      retry?.addEventListener("click", mount);
      opener?.addEventListener("click", open);
      preview.addEventListener("click", open);
      mount();
      lifetimes.push({
        dispose: () => {
          retry?.removeEventListener("click", mount);
          opener?.removeEventListener("click", open);
          preview.removeEventListener("click", open);
          lifetime?.dispose();
        },
      });
    }
    return () => {
      for (const lifetime of lifetimes) lifetime.dispose();
    };
  }, [html, terminal, dark]);
  return (
    <>
      <div ref={root} className="markdown-block" dangerouslySetInnerHTML={{ __html: html }} />
      {viewer && (
        <DiagramViewer diagram={viewer.diagram} source={viewer.source} close={() => setViewer(undefined)} />
      )}
      {images.map(({ target, path, caption, key }) =>
        createPortal(
          <HostImagePreview
            media={{ path, name: caption, mimeType: imageMimeType(path) ?? "image/*" }}
            hostId={hostId}
            cwd={cwd}
          />,
          target,
          key,
        ),
      )}
    </>
  );
});

export async function codeBlockAction(target: HTMLElement) {
  const block = target.closest<HTMLElement>(".code-block");
  const code = block?.querySelector("code")?.textContent;
  if (!block || code == null) return;
  const toggle = target.closest<HTMLButtonElement>("[data-toggle-code]");
  if (toggle) {
    const folded = block.dataset.codeFolded !== "true";
    block.dataset.codeFolded = String(folded);
    toggle.textContent = folded ? `Show all ${block.dataset.codeLines} lines` : "Show fewer lines";
    return;
  }
  if (target.closest("[data-save-code]")) {
    saveBlob(new Blob([code], { type: "text/plain" }), codeSnippetFilename(block.dataset.codeLanguage));
    return;
  }
  const copy = target.closest<HTMLButtonElement>("[data-copy-code]");
  if (!copy) return;
  await navigator.clipboard.writeText(code);
  copy.textContent = "Copied";
  setTimeout(() => {
    if (copy.isConnected) copy.textContent = "Copy";
  }, 1500);
}

export function hostLink(target: HTMLElement): { path: string; line?: number } | undefined {
  const link = target.closest<HTMLAnchorElement>("[data-host-path]");
  const path = link?.dataset.hostPath;
  if (!path) return;
  const line = Number(link.dataset.hostLine);
  return { path, ...(Number.isSafeInteger(line) && line > 0 ? { line } : {}) };
}
