import { ChevronLeft, ChevronRight, Download, Grid2x2, ImageOff, X } from "lucide-react";
import {
  type PointerEvent,
  type ReactNode,
  type Ref,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { createPortal, flushSync } from "react-dom";
import { IconButton } from "../../design-system/icon-button";
import { downloadFile } from "../../files/download";
import { useRun } from "../../workspace-context";
import { type GalleryStart, PhotoThumbnail, photoName, photoSourceOf, usePhotos } from "./photo-group";
import type { PhotoImages, PhotoSource, PhotoState } from "./photo-images";
import { collage, fit, overviewPage, overviewPageCount, overviewRange, type Rect } from "./photo-layout";
import type { PhotoGroup, PhotoOccurrence } from "./timeline-segments";

type SurfaceHandle = { move(direction: 1 | -1): void };
type SheetHandle = {
  focus(): void;
  dismiss(): void;
  pull(y: number): void;
  release(y: number, speed: number): void;
};
type SurfaceProps = {
  ref: Ref<SurfaceHandle>;
  images: PhotoImages;
  photos: readonly PhotoOccurrence[];
  sources: readonly PhotoSource[];
  sheet: SheetHandle;
};
type Frame = Record<string, string>;

const easing = "cubic-bezier(.22,.74,.18,1)";
const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;
const clamp = (value: number, limit: number) => Math.max(-limit, Math.min(limit, value));

function box(rect: Rect): Frame {
  return {
    left: `${rect.x}px`,
    top: `${rect.y}px`,
    width: `${rect.width}px`,
    height: `${rect.height}px`,
  };
}

async function animate(element: HTMLElement | null, frames: Frame[], duration: number, curve = easing) {
  if (!element) return;
  await element.animate(frames, { duration, easing: curve }).finished.catch(() => undefined);
  Object.assign(element.style, frames.at(-1));
}

export function PhotoGallery({
  images,
  group,
  hostId,
  cwd,
  start,
  close,
}: {
  images: PhotoImages;
  group: PhotoGroup;
  hostId: string;
  cwd: string;
  start: GalleryStart;
  close(): void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const content = useRef<SurfaceHandle>(null);
  const mounted = useRef(true);
  const [surface, setSurface] = useState(start);
  const count = group.photos.length;
  const sources = useMemo(
    () => group.photos.map((photo) => photoSourceOf(photo, hostId, cwd)),
    [group, hostId, cwd],
  );
  useLayoutEffect(() => {
    const element = dialog.current;
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : undefined;
    element?.showModal();
    return () => {
      mounted.current = false;
      element?.close();
      if (opener?.isConnected) opener.focus({ preventScroll: true });
    };
  }, []);
  const { sheet, scrim, handle } = useSheet(close);
  const surfaceProps = { ref: content, images, photos: group.photos, sources, sheet: handle };
  return createPortal(
    <dialog
      ref={dialog}
      className="photo-gallery"
      aria-label={count === 1 ? "Image" : `${count} images`}
      onCancel={(event) => {
        event.preventDefault();
        handle.dismiss();
      }}
      onClose={() => {
        if (mounted.current) close();
      }}
      onKeyDown={(event) => {
        if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
        event.preventDefault();
        content.current?.move(event.key === "ArrowRight" ? 1 : -1);
      }}
    >
      <button
        ref={scrim}
        type="button"
        className="photo-scrim"
        tabIndex={-1}
        aria-label="Close images"
        onClick={handle.dismiss}
      />
      <section ref={sheet} className="photo-sheet" tabIndex={-1}>
        {surface.kind === "overview" ? (
          <PhotoOverview
            {...surfaceProps}
            page={surface.page}
            setPage={(page) => setSurface({ kind: "overview", page })}
            open={(index) => setSurface({ kind: "viewer", index })}
          />
        ) : (
          <PhotoViewer
            {...surfaceProps}
            index={surface.index}
            select={(index) => setSurface({ kind: "viewer", index })}
            showAll={() => setSurface({ kind: "overview", page: overviewPage(surface.index) })}
            hostId={hostId}
            cwd={cwd}
          />
        )}
      </section>
    </dialog>,
    document.body,
  );
}

function useSheet(close: () => void) {
  const sheet = useRef<HTMLElement>(null);
  const scrim = useRef<HTMLButtonElement>(null);
  const closing = useRef(false);
  const handle = useMemo<SheetHandle>(() => {
    const settle = (frames: Frame[], duration: number) => animate(sheet.current, frames, duration);
    const place = () => sheet.current?.style.transform || "translateY(0)";
    const dismiss = async () => {
      if (closing.current) return;
      closing.current = true;
      await Promise.all([
        reducedMotion()
          ? settle([{ opacity: "1" }, { opacity: "0" }], 180)
          : settle([{ transform: place() }, { transform: "translateY(100%)" }], 260),
        animate(scrim.current, [{ opacity: "1" }, { opacity: "0" }], 240),
      ]);
      close();
    };
    return {
      focus: () => sheet.current?.focus({ preventScroll: true }),
      dismiss: () => void dismiss(),
      pull(y) {
        if (closing.current || !sheet.current) return;
        for (const animation of sheet.current.getAnimations()) animation.cancel();
        sheet.current.style.transform = `translateY(${Math.max(0, y)}px)`;
      },
      release(y, speed) {
        if (y > 80 || (y > 20 && speed > 0.5)) void dismiss();
        else if (!closing.current) void settle([{ transform: place() }, { transform: "translateY(0)" }], 180);
      },
    };
  }, [close]);
  useLayoutEffect(() => {
    const motion = reducedMotion()
      ? sheet.current?.animate([{ opacity: 0 }, { opacity: 1 }], 180)
      : sheet.current?.animate([{ transform: "translateY(100%)" }, { transform: "translateY(0)" }], {
          duration: 300,
          easing,
        });
    const shade = scrim.current?.animate([{ opacity: 0 }, { opacity: 1 }], 240);
    return () => {
      motion?.cancel();
      shade?.cancel();
    };
  }, []);
  return { sheet, scrim, handle };
}

function SheetHeader({ title, close, children }: { title: ReactNode; close(): void; children?: ReactNode }) {
  return (
    <header className="photo-sheet-header">
      <span className="photo-sheet-grabber" aria-hidden="true" />
      <IconButton label="Close" onClick={close}>
        <X size={19} />
      </IconButton>
      {title}
      <div className="photo-sheet-actions">{children}</div>
    </header>
  );
}

function PhotoPager({
  index,
  count,
  unit,
  move,
}: {
  index: number;
  count: number;
  unit: "image" | "page";
  move(direction: 1 | -1): void;
}) {
  return (
    <div className="photo-pager">
      <IconButton label={`Previous ${unit}`} disabled={index === 0} onClick={() => move(-1)}>
        <ChevronLeft size={20} />
      </IconButton>
      <span>
        {index + 1} / {count}
      </span>
      <IconButton label={`Next ${unit}`} disabled={index === count - 1} onClick={() => move(1)}>
        <ChevronRight size={20} />
      </IconButton>
    </div>
  );
}

function PhotoOverview({
  ref,
  images,
  photos,
  sources,
  sheet,
  page,
  setPage,
  open,
}: SurfaceProps & {
  page: number;
  setPage(page: number): void;
  open(index: number): void;
}) {
  const area = useRef<HTMLDivElement>(null);
  const dragged = useRef(false);
  const drag = useRef<{ id: number; x: number; y: number; t: number; axis?: "x" | "y" }>(undefined);
  const [size, setSize] = useState({ width: 0, height: 0 });
  const pages = overviewPageCount(photos.length);
  const { start, end } = overviewRange(page, photos.length);
  const states = usePhotos(images, sources.slice(start, end), true, true);
  const settled = states.every((state) => state.status !== "loading");
  const aspects = states.map((state) => (settled && state.status === "ready" ? state.aspect : 1)).join(",");
  const rects = useMemo(
    () => collage(aspects.split(",").map(Number), size.width, size.height, 5, 44),
    [aspects, size.width, size.height],
  );
  useLayoutEffect(() => {
    const element = area.current;
    if (!element) return;
    const measure = () =>
      setSize((current) =>
        current.width === element.clientWidth && current.height === element.clientHeight
          ? current
          : { width: element.clientWidth, height: element.clientHeight },
      );
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, []);
  useEffect(() => sheet.focus(), [sheet]);
  const turn = (direction: 1 | -1) => {
    const next = page + direction;
    if (next < 0 || next >= pages) return;
    setPage(next);
    if (!reducedMotion())
      area.current?.animate(
        [
          { transform: `translateX(${direction * 48}px)`, opacity: 0 },
          { transform: "translateX(0)", opacity: 1 },
        ],
        { duration: 220, easing },
      );
  };
  useImperativeHandle(ref, () => ({ move: turn }));
  const release = (event: PointerEvent<HTMLElement>) => {
    const gesture = drag.current;
    if (gesture?.id !== event.pointerId) return;
    drag.current = undefined;
    if (!gesture.axis) return;
    dragged.current = true;
    const dx = event.clientX - gesture.x;
    const dy = event.clientY - gesture.y;
    const ended = event.type === "pointerup";
    if (gesture.axis === "x") {
      if (area.current) area.current.style.transform = "";
      if (ended && Math.abs(dx) > 50) turn(dx < 0 ? 1 : -1);
      return;
    }
    sheet.release(ended ? dy : 0, dy / Math.max(1, event.timeStamp - gesture.t));
  };
  return (
    <div
      className="photo-surface"
      onPointerDown={(event) => {
        if (!event.isPrimary || event.button !== 0 || (event.target as Element).closest(".icon-button"))
          return;
        dragged.current = false;
        drag.current = { id: event.pointerId, x: event.clientX, y: event.clientY, t: event.timeStamp };
      }}
      onPointerMove={(event) => {
        const gesture = drag.current;
        if (gesture?.id !== event.pointerId) return;
        const dx = event.clientX - gesture.x;
        const dy = event.clientY - gesture.y;
        if (!gesture.axis) {
          if (Math.max(Math.abs(dx), Math.abs(dy)) < 6) return;
          gesture.axis = pages > 1 && Math.abs(dx) > Math.abs(dy) ? "x" : "y";
          event.currentTarget.setPointerCapture(event.pointerId);
        }
        if (gesture.axis === "y") sheet.pull(dy);
        else if (gesture.axis === "x" && area.current) {
          const edge = (dx > 0 && page === 0) || (dx < 0 && page === pages - 1);
          area.current.style.transform = `translateX(${edge ? dx * 0.2 : dx}px)`;
        }
      }}
      onPointerUp={release}
      onPointerCancel={release}
      onClickCapture={(event) => {
        if (!dragged.current) return;
        dragged.current = false;
        event.preventDefault();
        event.stopPropagation();
      }}
    >
      <SheetHeader title={<h2>{photos.length} images</h2>} close={sheet.dismiss} />
      <div ref={area} className="photo-overview-page">
        {photos.slice(start, end).map((photo, offset) => {
          const rect = rects[offset];
          const state = states[offset];
          return (
            rect && (
              <button
                key={photo.id}
                type="button"
                className="photo-overview-tile"
                style={{ left: rect.x, top: rect.y, width: rect.width, height: rect.height }}
                aria-label={
                  state?.status === "failed" ? `${photoName(photo)}, unavailable` : photoName(photo)
                }
                onClick={() => open(start + offset)}
              >
                <PhotoThumbnail state={state} />
              </button>
            )
          );
        })}
      </div>
      {pages > 1 && <PhotoPager index={page} count={pages} unit="page" move={turn} />}
    </div>
  );
}

type Zoom = Readonly<{ scale: number; x: number; y: number }>;
type Drag = { id: number; x: number; y: number; t: number; axis?: "x" | "y" | "pan"; zoom: Zoom };
type Pinch = { distance: number; zoom: Zoom; x: number; y: number };
const unzoomed: Zoom = { scale: 1, x: 0, y: 0 };

function PhotoViewer({
  ref,
  images,
  photos,
  sources,
  sheet,
  index,
  select,
  showAll,
  hostId,
  cwd,
}: SurfaceProps & {
  index: number;
  select(index: number): void;
  showAll(): void;
  hostId: string;
  cwd: string;
}) {
  const run = useRun();
  const layer = useRef<HTMLDivElement>(null);
  const main = useRef<HTMLDivElement>(null);
  const other = useRef<HTMLDivElement>(null);
  const alive = useRef(true);
  const busy = useRef(false);
  const drag = useRef<Drag>(undefined);
  const pinch = useRef<Pinch>(undefined);
  const pointers = useRef(new Map<number, { x: number; y: number }>());
  const zoom = useRef<Zoom>(unzoomed);
  const [neighbor, setNeighbor] = useState<number>();
  const [, setResized] = useState(0);
  const count = photos.length;
  const nearby = [index - 1, index, index + 1].filter((value) => value >= 0 && value < count);
  const states = usePhotos(
    images,
    nearby.flatMap((value) => sources[value] ?? []),
    true,
    true,
  );
  const stateOf = (value: number): PhotoState | undefined => states[nearby.indexOf(value)];
  const aspectOf = (value: number) => {
    const state = stateOf(value);
    return state?.status === "ready" ? state.aspect : 1;
  };
  const area = (): Rect => ({
    x: 0,
    y: 0,
    width: layer.current?.clientWidth ?? 0,
    height: layer.current?.clientHeight ?? 0,
  });
  const fitted = (value: number, offset = 0): Rect => {
    const rect = fit(aspectOf(value), area());
    return { ...rect, x: rect.x + offset };
  };
  const applyZoom = (value: Zoom) => {
    const rect = fitted(index);
    const scale = Math.max(1, Math.min(4, value.scale));
    zoom.current = {
      scale,
      x: clamp(value.x, (rect.width * (scale - 1)) / 2),
      y: clamp(value.y, (rect.height * (scale - 1)) / 2),
    };
    if (main.current)
      main.current.style.transform =
        scale === 1 ? "" : `translate(${zoom.current.x}px, ${zoom.current.y}px) scale(${scale})`;
  };
  const place = () => {
    if (main.current) Object.assign(main.current.style, box(fitted(index)));
    applyZoom(zoom.current);
  };
  const distance = () => (layer.current?.clientWidth ?? 0) + 12;
  const showNeighbor = (direction: 1 | -1, offset: number) => {
    const element = other.current;
    const target = index + direction;
    if (!element) return;
    if (target < 0 || target >= count) {
      element.style.visibility = "hidden";
      return;
    }
    if (neighbor !== target) flushSync(() => setNeighbor(target));
    element.style.visibility = "visible";
    Object.assign(element.style, box(fitted(target, direction * distance() + offset)));
  };
  const move = async (direction: 1 | -1, offset = 0, commit = true) => {
    if (busy.current) return;
    const target = index + direction;
    const possible = target >= 0 && target < count;
    const go = possible && commit;
    applyZoom(unzoomed);
    if (reducedMotion()) {
      if (go) select(target);
      else place();
      return;
    }
    busy.current = true;
    const span = distance();
    showNeighbor(direction, offset);
    await Promise.all([
      animate(
        main.current,
        [box(fitted(index, offset)), box(fitted(index, go ? -span * direction : 0))],
        245,
      ),
      possible
        ? animate(
            other.current,
            [box(fitted(target, direction * span + offset)), box(fitted(target, go ? 0 : direction * span))],
            245,
          )
        : undefined,
    ]);
    if (!alive.current) return;
    if (go) flushSync(() => select(target));
    if (other.current) other.current.style.visibility = "hidden";
    busy.current = false;
    motion.current.place();
  };
  const wheel = (event: WheelEvent) => {
    if (!event.ctrlKey && !event.metaKey) return;
    event.preventDefault();
    if (busy.current) return;
    const current = zoom.current;
    applyZoom({ ...current, scale: current.scale * Math.exp(-event.deltaY * 0.01) });
  };
  const motion = useRef({ place, move, wheel });
  motion.current = { place, move, wheel };
  useImperativeHandle(ref, () => ({ move: (direction) => void move(direction) }));
  useEffect(() => sheet.focus(), [sheet]);
  useLayoutEffect(() => {
    if (!busy.current && !drag.current && !pinch.current) motion.current.place();
  });
  useLayoutEffect(() => {
    const element = layer.current;
    const resize = new ResizeObserver(() => setResized((value) => value + 1));
    const wheel = (event: WheelEvent) => motion.current.wheel(event);
    if (element) {
      resize.observe(element);
      element.addEventListener("wheel", wheel, { passive: false });
    }
    return () => {
      alive.current = false;
      resize.disconnect();
      element?.removeEventListener("wheel", wheel);
    };
  }, []);
  const startPinch = () => {
    const [first, second] = [...pointers.current.values()];
    if (!first || !second) return;
    drag.current = undefined;
    pinch.current = {
      distance: Math.hypot(first.x - second.x, first.y - second.y),
      zoom: zoom.current,
      x: (first.x + second.x) / 2,
      y: (first.y + second.y) / 2,
    };
  };
  const pointerDown = (event: PointerEvent<HTMLElement>) => {
    if (busy.current || event.button !== 0 || (event.target as Element).closest("button")) return;
    if (drag.current?.axis === "x" || drag.current?.axis === "y") return;
    pointers.current.set(event.pointerId, { x: event.clientX, y: event.clientY });
    event.currentTarget.setPointerCapture(event.pointerId);
    if (pointers.current.size === 2) return startPinch();
    if (pointers.current.size > 2) return;
    drag.current = {
      id: event.pointerId,
      x: event.clientX,
      y: event.clientY,
      t: event.timeStamp,
      zoom: zoom.current,
    };
  };
  const pointerMove = (event: PointerEvent<HTMLElement>) => {
    if (!pointers.current.has(event.pointerId)) return;
    pointers.current.set(event.pointerId, { x: event.clientX, y: event.clientY });
    const gesture = pinch.current;
    if (gesture) {
      const [first, second] = [...pointers.current.values()];
      if (!first || !second || !gesture.distance) return;
      const scale =
        (gesture.zoom.scale * Math.hypot(first.x - second.x, first.y - second.y)) / gesture.distance;
      applyZoom({
        scale,
        x: gesture.zoom.x + (first.x + second.x) / 2 - gesture.x,
        y: gesture.zoom.y + (first.y + second.y) / 2 - gesture.y,
      });
      return;
    }
    const current = drag.current;
    if (current?.id !== event.pointerId) return;
    const dx = event.clientX - current.x;
    const dy = event.clientY - current.y;
    if (!current.axis) {
      if (Math.max(Math.abs(dx), Math.abs(dy)) < 6) return;
      current.axis = current.zoom.scale > 1 ? "pan" : Math.abs(dx) > Math.abs(dy) ? "x" : "y";
    }
    if (current.axis === "pan")
      applyZoom({ scale: current.zoom.scale, x: current.zoom.x + dx, y: current.zoom.y + dy });
    else if (current.axis === "x") {
      const direction = dx > 0 ? -1 : 1;
      const target = index + direction;
      const offset = target < 0 || target >= count ? dx * 0.2 : dx;
      if (main.current) Object.assign(main.current.style, box(fitted(index, offset)));
      showNeighbor(direction, offset);
    } else sheet.pull(dy);
  };
  const pointerUp = (event: PointerEvent<HTMLElement>) => {
    if (!pointers.current.delete(event.pointerId)) return;
    if (pinch.current) {
      if (pointers.current.size < 2) {
        pinch.current = undefined;
        if (zoom.current.scale < 1.05) applyZoom(unzoomed);
        const [remaining] = [...pointers.current];
        if (remaining && zoom.current.scale > 1)
          drag.current = {
            id: remaining[0],
            x: remaining[1].x,
            y: remaining[1].y,
            t: event.timeStamp,
            axis: "pan",
            zoom: zoom.current,
          };
      }
      return;
    }
    const gesture = drag.current;
    if (gesture?.id !== event.pointerId) return;
    drag.current = undefined;
    if (!gesture.axis || gesture.axis === "pan") return;
    const dx = event.clientX - gesture.x;
    const dy = event.clientY - gesture.y;
    const ended = event.type === "pointerup";
    if (gesture.axis === "x") {
      const direction = dx > 0 ? -1 : 1;
      const target = index + direction;
      void move(direction, target < 0 || target >= count ? dx * 0.2 : dx, ended && Math.abs(dx) > 36);
      return;
    }
    sheet.release(ended ? dy : 0, dy / Math.max(1, event.timeStamp - gesture.t));
  };
  const photo = photos[index];
  const source = sources[index];
  const neighborPhoto = neighbor === undefined ? undefined : photos[neighbor];
  return (
    <section
      className="photo-surface"
      aria-roledescription="image viewer"
      aria-label={photo ? `${photoName(photo)}, ${index + 1} of ${count}` : undefined}
      onPointerDown={pointerDown}
      onPointerMove={pointerMove}
      onPointerUp={pointerUp}
      onPointerCancel={pointerUp}
      onDoubleClick={(event) => {
        const origin = layer.current?.getBoundingClientRect();
        if (busy.current || !origin || (event.target as Element).closest("button")) return;
        if (zoom.current.scale > 1) return applyZoom(unzoomed);
        const rect = fitted(index);
        applyZoom({
          scale: 2.5,
          x: -(event.clientX - origin.left - rect.x - rect.width / 2) * 1.5,
          y: -(event.clientY - origin.top - rect.y - rect.height / 2) * 1.5,
        });
      }}
    >
      <SheetHeader
        title={
          count > 1 ? (
            <PhotoPager index={index} count={count} unit="image" move={(direction) => void move(direction)} />
          ) : (
            <h2>Image</h2>
          )
        }
        close={sheet.dismiss}
      >
        {count > 1 && (
          <IconButton label="All images" onClick={showAll}>
            <Grid2x2 size={19} />
          </IconButton>
        )}
        {photo && (
          <IconButton label="Download" onClick={() => run(() => downloadFile(hostId, photo.media.path, cwd))}>
            <Download size={19} />
          </IconButton>
        )}
      </SheetHeader>
      <div ref={layer} className="photo-viewer">
        <div ref={other} className="photo-viewer-photo" style={{ visibility: "hidden" }} aria-hidden="true">
          {neighborPhoto && neighbor !== undefined && (
            <ViewerImage photo={neighborPhoto} state={stateOf(neighbor)} />
          )}
        </div>
        <div ref={main} className="photo-viewer-photo">
          {photo && (
            <ViewerImage
              photo={photo}
              state={stateOf(index)}
              retry={() => source && images.retry(source)}
              download={() => run(() => downloadFile(hostId, photo.media.path, cwd))}
            />
          )}
        </div>
      </div>
    </section>
  );
}

function ViewerImage({
  photo,
  state,
  retry,
  download,
}: {
  photo: PhotoOccurrence;
  state: PhotoState | undefined;
  retry?(): void;
  download?(): void;
}) {
  if (state?.status === "ready") return <img src={state.url} alt={photoName(photo)} draggable={false} />;
  if (state?.status === "failed")
    return (
      <div className="photo-viewer-failure" role="status">
        <ImageOff size={22} aria-hidden="true" />
        <span>{state.error}</span>
        {retry && (
          <button type="button" onClick={retry}>
            Retry
          </button>
        )}
        {download && (
          <button type="button" onClick={download}>
            Download
          </button>
        )}
      </div>
    );
  return (
    <span className="photo-placeholder" role="status" aria-label="Loading image">
      <span />
    </span>
  );
}
