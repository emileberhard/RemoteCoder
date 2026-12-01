import { CodeXml, Copy, Download, Image, Minimize2 } from "lucide-react";
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import type { DiagramResult } from "../../../platform/diagrams";
import { Dialog } from "../../design-system/dialog";
import { saveBlob } from "../../files/download";
import { useRun } from "../../workspace-context";

type View = Readonly<{ scale: number; x: number; y: number }>;

const minimumScale = 0.2;
const maximumScale = 12;
const maximumExportPixels = 8192;

export function DiagramViewer({
  diagram,
  source,
  close,
}: {
  diagram: DiagramResult;
  source: string;
  close(): void;
}) {
  const run = useRun();
  const stage = useRef<HTMLDivElement>(null);
  const canvas = useRef<HTMLDivElement>(null);
  const drag = useRef<{ id: number; x: number; y: number } | undefined>(undefined);
  const [showsSource, setShowsSource] = useState(false);
  const [view, setView] = useState<View>({ scale: 1, x: 0, y: 0 });
  const zoom = useCallback(
    (factor: number, x: number, y: number) =>
      setView((current) => {
        const scale = Math.min(maximumScale, Math.max(minimumScale, current.scale * factor));
        const applied = scale / current.scale;
        return { scale, x: x - (x - current.x) * applied, y: y - (y - current.y) * applied };
      }),
    [],
  );
  const fit = useCallback(() => {
    const element = stage.current;
    if (!element) return;
    const scale = Math.min(
      (element.clientWidth - 40) / diagram.width,
      (element.clientHeight - 40) / diagram.height,
      maximumScale,
    );
    setView({
      scale,
      x: (element.clientWidth - diagram.width * scale) / 2,
      y: (element.clientHeight - diagram.height * scale) / 2,
    });
  }, [diagram]);
  useLayoutEffect(() => {
    const element = canvas.current;
    if (!element) return;
    const parsed = new DOMParser().parseFromString(diagram.svg, "image/svg+xml");
    element.replaceChildren(document.importNode(parsed.documentElement, true));
    fit();
  }, [diagram, fit]);
  useEffect(() => {
    const element = stage.current;
    if (!element) return;
    const wheel = (event: WheelEvent) => {
      event.preventDefault();
      const bounds = element.getBoundingClientRect();
      zoom(
        Math.exp(-event.deltaY * (event.ctrlKey ? 0.01 : 0.002)),
        event.clientX - bounds.left,
        event.clientY - bounds.top,
      );
    };
    element.addEventListener("wheel", wheel, { passive: false });
    return () => element.removeEventListener("wheel", wheel);
  }, [zoom]);
  const title = diagram.title?.trim() || "Diagram";
  return (
    <Dialog title="Diagram" close={close} wide>
      <div className="diagram-viewer">
        {showsSource && (
          <pre className="diagram-viewer-source">
            <code>{source}</code>
          </pre>
        )}
        <div
          ref={stage}
          hidden={showsSource}
          className="diagram-stage"
          role="img"
          aria-label={diagram.description ?? title}
          onPointerDown={(event) => {
            event.currentTarget.setPointerCapture(event.pointerId);
            drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY };
          }}
          onPointerMove={(event) => {
            const start = drag.current;
            if (!start || start.id !== event.pointerId) return;
            drag.current = { ...start, x: event.clientX, y: event.clientY };
            setView((current) => ({
              ...current,
              x: current.x + event.clientX - start.x,
              y: current.y + event.clientY - start.y,
            }));
          }}
          onPointerUp={() => {
            drag.current = undefined;
          }}
          onPointerCancel={() => {
            drag.current = undefined;
          }}
          onDoubleClick={(event) => {
            const bounds = event.currentTarget.getBoundingClientRect();
            zoom(2, event.clientX - bounds.left, event.clientY - bounds.top);
          }}
        >
          <div
            ref={canvas}
            className="diagram-canvas"
            style={{
              width: diagram.width,
              height: diagram.height,
              transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})`,
            }}
          />
        </div>
        <div className="panel-actions">
          <button type="button" onClick={() => setShowsSource((value) => !value)}>
            <CodeXml size={15} />
            {showsSource ? "Show diagram" : "Show source"}
          </button>
          <button type="button" onClick={() => run(() => navigator.clipboard.writeText(source))}>
            <Copy size={15} />
            Copy source
          </button>
          {!showsSource && (
            <button type="button" onClick={fit}>
              <Minimize2 size={15} />
              Fit diagram
            </button>
          )}
          <button type="button" onClick={() => saveBlob(svgBlob(diagram.svg), `${title}.svg`)}>
            <Download size={15} />
            SVG
          </button>
          <button
            type="button"
            onClick={() =>
              run(async () =>
                saveBlob(await pngBlob(diagram, stage.current ?? document.body), `${title}.png`),
              )
            }
          >
            <Image size={15} />
            PNG
          </button>
        </div>
      </div>
    </Dialog>
  );
}

function svgBlob(svg: string) {
  return new Blob([`<?xml version="1.0" encoding="UTF-8"?>\n${svg}`], { type: "image/svg+xml" });
}

async function pngBlob(diagram: DiagramResult, backdrop: Element): Promise<Blob> {
  const url = URL.createObjectURL(svgBlob(diagram.svg));
  try {
    const image = new window.Image();
    image.decoding = "async";
    image.src = url;
    await image.decode();
    const scale = Math.min(2, maximumExportPixels / Math.max(diagram.width, diagram.height));
    const output = document.createElement("canvas");
    output.width = Math.round(diagram.width * scale);
    output.height = Math.round(diagram.height * scale);
    const context = output.getContext("2d");
    if (!context) throw new Error("This browser can’t export images.");
    context.fillStyle = getComputedStyle(backdrop).backgroundColor || "#fff";
    context.fillRect(0, 0, output.width, output.height);
    context.drawImage(image, 0, 0, output.width, output.height);
    return await new Promise<Blob>((resolve, reject) =>
      output.toBlob(
        (blob) => (blob ? resolve(blob) : reject(new Error("The diagram couldn’t be exported."))),
        "image/png",
      ),
    );
  } finally {
    URL.revokeObjectURL(url);
  }
}
