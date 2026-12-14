import { ChevronDown, ChevronLeft, ChevronRight, Download, Grid2x2, ImageOff, X } from "lucide-react";
import {
  type KeyboardEvent,
  type PointerEvent,
  type Ref,
  useCallback,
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

type Viewing = Readonly<{ index: number; origin: "strip" | "overview" }>;
type ViewerHandle = { dismiss(grid: boolean): void; move(direction: 1 | -1): void };
type OverviewHandle = { dismiss(): void };
type Frame = Record<string, string>;

const easing = "cubic-bezier(.22,.74,.18,1)";
const tileRadius = 12;
const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;
const clamp = (value: number, limit: number) => Math.max(-limit, Math.min(limit, value));

function box(rect: Rect, radius = 0): Frame {
  return {
    left: `${rect.x}px`,
    top: `${rect.y}px`,
    width: `${rect.width}px`,
    height: `${rect.height}px`,
    borderRadius: `${radius}px`,
  };
}

async function animate(element: HTMLElement | null, frames: Frame[], duration: number, curve = easing) {
  if (!element) return;
  await element.animate(frames, { duration, easing: curve }).finished.catch(() => undefined);
  Object.assign(element.style, frames.at(-1));
}

function bounds(element: Element): Rect {
  const rect = element.getBoundingClientRect();
  return { x: rect.left, y: rect.top, width: rect.width, height: rect.height };
}

function landing(element: HTMLElement | undefined): Rect | undefined {
  if (!element?.isConnected) return undefined;
  const rect = bounds(element);
  const onScreen =
    rect.width > 0 &&
    rect.y + rect.height > 0 &&
    rect.y < innerHeight &&
    rect.x + rect.width > 0 &&
    rect.x < innerWidth;
  return onScreen ? rect : undefined;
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
  const viewer = useRef<ViewerHandle>(null);
  const overview = useRef<OverviewHandle>(null);
  const mounted = useRef(true);
  const returnFocus = useRef<HTMLElement | undefined>(undefined);
  const [page, setPage] = useState(start.kind === "overview" ? start.page : undefined);
  const [viewing, setViewing] = useState<Viewing | undefined>(
    start.kind === "viewer" ? { index: start.index, origin: "strip" } : undefined,
  );
  const current = useRef({ page, viewing });
  current.current = { page, viewing };
  const count = group.photos.length;
  const sources = useMemo(
    () => group.photos.map((photo) => photoSourceOf(photo, hostId, cwd)),
    [group, hostId, cwd],
  );
  useEffect(() => {
    const element = dialog.current;
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : undefined;
    element?.showModal();
    return () => {
      mounted.current = false;
      element?.close();
      const target = returnFocus.current ?? opener;
      if (target?.isConnected) target.focus({ preventScroll: true });
    };
  }, []);
  const stripElement = useCallback(
    (index: number) => {
      const strip = [...document.querySelectorAll<HTMLElement>("[data-photo-group]")].find(
        (element) => element.dataset.photoGroup === group.id,
      );
      return (
        strip?.querySelector<HTMLElement>(`[data-photo-index="${index}"]`) ??
        strip?.querySelector<HTMLElement>("[data-photo-overflow]") ??
        undefined
      );
    },
    [group.id],
  );
  const overviewElement = useCallback(
    (index: number) =>
      dialog.current?.querySelector<HTMLElement>(`[data-overview-index="${index}"]`) ?? undefined,
    [],
  );
  const origin = useCallback(
    (view: Viewing) => (view.origin === "strip" ? stripElement(view.index) : overviewElement(view.index)),
    [stripElement, overviewElement],
  );
  useLayoutEffect(() => {
    if (!viewing || (viewing.origin === "overview" && page !== overviewPage(viewing.index))) return;
    const element = origin(viewing);
    element?.setAttribute("data-viewing", "");
    return () => element?.removeAttribute("data-viewing");
  }, [viewing, page, origin]);
  const land = (index: number, grid: boolean) => {
    if (!grid && current.current.viewing?.origin === "strip") return stripElement(index);
    flushSync(() => {
      setPage(overviewPage(index));
      setViewing({ index, origin: "overview" });
    });
    return overviewElement(index);
  };
  const finish = () => {
    const { page, viewing } = current.current;
    if (page === undefined) {
      if (viewing) returnFocus.current = stripElement(viewing.index);
      return close();
    }
    flushSync(() => setViewing(undefined));
    if (viewing) overviewElement(viewing.index)?.focus({ preventScroll: true });
  };
  const keys = (event: KeyboardEvent) => {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    const direction = event.key === "ArrowRight" ? 1 : -1;
    event.preventDefault();
    if (viewing) viewer.current?.move(direction);
    else if (page !== undefined)
      setPage(Math.max(0, Math.min(overviewPageCount(count) - 1, page + direction)));
  };
  return createPortal(
    <dialog
      ref={dialog}
      className="photo-gallery"
      aria-label={`${count} images`}
      onCancel={(event) => {
        event.preventDefault();
        if (current.current.viewing) viewer.current?.dismiss(false);
        else overview.current?.dismiss();
      }}
      onClose={() => {
        if (mounted.current) close();
      }}
      onKeyDown={keys}
    >
      {page !== undefined && (
        <PhotoOverview
          ref={overview}
          images={images}
          photos={group.photos}
          sources={sources}
          page={page}
          setPage={setPage}
          animateIn={start.kind === "overview"}
          covered={viewing !== undefined}
          open={(index) => setViewing({ index, origin: "overview" })}
          closed={close}
        />
      )}
      {viewing && (
        <PhotoViewer
          ref={viewer}
          images={images}
          photos={group.photos}
          sources={sources}
          index={viewing.index}
          select={(index) => setViewing((value) => value && { ...value, index })}
          from={() => origin(viewing)}
          land={land}
          finish={finish}
          hostId={hostId}
          cwd={cwd}
        />
      )}
    </dialog>,
    document.body,
  );
}

function PhotoOverview({
  ref,
  images,
  photos,
  sources,
  page,
  setPage,
  animateIn,
  covered,
  open,
  closed,
}: {
  ref: Ref<OverviewHandle>;
  images: PhotoImages;
  photos: readonly PhotoOccurrence[];
  sources: readonly PhotoSource[];
  page: number;
  setPage(page: number): void;
  animateIn: boolean;
  covered: boolean;
  open(index: number): void;
  closed(): void;
}) {
  const sheet = useRef<HTMLElement>(null);
  const area = useRef<HTMLDivElement>(null);
  const scrim = useRef<HTMLButtonElement>(null);
  const busy = useRef(false);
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
  useEffect(() => {
    const element = sheet.current;
    if (!animateIn || !element) return;
    const motion = reducedMotion()
      ? element.animate([{ opacity: 0 }, { opacity: 1 }], 180)
      : element.animate([{ transform: "translateY(100%)" }, { transform: "translateY(0)" }], {
          duration: 300,
          easing,
        });
    const shade = scrim.current?.animate([{ opacity: 0 }, { opacity: 1 }], 240);
    return () => {
      motion.cancel();
      shade?.cancel();
    };
  }, [animateIn]);
  const dismiss = async () => {
    if (busy.current) return;
    busy.current = true;
    const element = sheet.current;
    await Promise.all([
      animate(
        element,
        reducedMotion()
          ? [{ opacity: "1" }, { opacity: "0" }]
          : [{ transform: element?.style.transform || "translateY(0)" }, { transform: "translateY(100%)" }],
        reducedMotion() ? 180 : 260,
      ),
      animate(scrim.current, [{ opacity: "1" }, { opacity: "0" }], 240),
    ]);
    closed();
  };
  const dismissRef = useRef(dismiss);
  dismissRef.current = dismiss;
  useImperativeHandle(ref, () => ({ dismiss: () => void dismissRef.current() }), []);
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
  const release = async (event: PointerEvent<HTMLElement>) => {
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
    const speed = dy / Math.max(1, event.timeStamp - gesture.t);
    if (ended && (dy > 80 || (dy > 20 && speed > 0.5))) return dismiss();
    busy.current = true;
    await animate(
      sheet.current,
      [{ transform: sheet.current?.style.transform || "translateY(0)" }, { transform: "translateY(0)" }],
      180,
    );
    busy.current = false;
  };
  return (
    <>
      <button
        ref={scrim}
        type="button"
        className="photo-scrim"
        tabIndex={-1}
        aria-label="Close images"
        onClick={() => void dismiss()}
      />
      <section
        ref={sheet}
        className="photo-overview"
        aria-label={`${photos.length} images`}
        inert={covered}
        onPointerDown={(event) => {
          if (
            busy.current ||
            !event.isPrimary ||
            event.button !== 0 ||
            (event.target as Element).closest(".icon-button")
          )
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
          if (gesture.axis === "y" && sheet.current)
            sheet.current.style.transform = `translateY(${Math.max(0, dy)}px)`;
          else if (gesture.axis === "x" && area.current) {
            const edge = (dx > 0 && page === 0) || (dx < 0 && page === pages - 1);
            area.current.style.transform = `translateX(${edge ? dx * 0.2 : dx}px)`;
          }
        }}
        onPointerUp={(event) => void release(event)}
        onPointerCancel={(event) => void release(event)}
        onClickCapture={(event) => {
          if (!dragged.current) return;
          dragged.current = false;
          event.preventDefault();
          event.stopPropagation();
        }}
      >
        <div className="photo-overview-header">
          <span className="photo-overview-grabber" aria-hidden="true" />
          <h2>{photos.length} images</h2>
          <IconButton label="Close" className="photo-overview-close" onClick={() => void dismiss()}>
            <X size={19} />
          </IconButton>
        </div>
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
                  data-overview-index={start + offset}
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
        {pages > 1 && (
          <div className="photo-overview-pager">
            <IconButton label="Previous page" disabled={page === 0} onClick={() => turn(-1)}>
              <ChevronLeft size={20} />
            </IconButton>
            <span>
              {page + 1} / {pages}
            </span>
            <IconButton label="Next page" disabled={page === pages - 1} onClick={() => turn(1)}>
              <ChevronRight size={20} />
            </IconButton>
          </div>
        )}
      </section>
    </>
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
  index,
  select,
  from,
  land,
  finish,
  hostId,
  cwd,
}: {
  ref: Ref<ViewerHandle>;
  images: PhotoImages;
  photos: readonly PhotoOccurrence[];
  sources: readonly PhotoSource[];
  index: number;
  select(index: number): void;
  from(): HTMLElement | undefined;
  land(index: number, grid: boolean): HTMLElement | undefined;
  finish(): void;
  hostId: string;
  cwd: string;
}) {
  const run = useRun();
  const layer = useRef<HTMLElement>(null);
  const shade = useRef<HTMLDivElement>(null);
  const main = useRef<HTMLDivElement>(null);
  const other = useRef<HTMLDivElement>(null);
  const controls = useRef<HTMLDivElement>(null);
  const alive = useRef(true);
  const busy = useRef(true);
  const opening = useRef(true);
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
  const area = (): Rect => {
    const element = layer.current;
    return {
      x: 0,
      y: 0,
      width: element?.clientWidth ?? innerWidth,
      height: (element?.clientHeight ?? innerHeight) - (controls.current?.offsetHeight ?? 0),
    };
  };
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
  const capture = () => {
    const element = main.current;
    if (!element) return undefined;
    const rect = bounds(element);
    const radius = element.style.borderRadius;
    applyZoom(unzoomed);
    Object.assign(element.style, box(rect), { borderRadius: radius });
    return { ...box(rect), borderRadius: radius || "0px" };
  };
  const pull = (y: number, x: number) => {
    const progress = Math.max(0, Math.min(1, y / ((layer.current?.clientHeight ?? innerHeight) * 0.42)));
    const scale = 1 - progress * 0.42;
    const rect = fitted(index);
    if (main.current)
      Object.assign(
        main.current.style,
        box(
          {
            x: rect.x + (rect.width * (1 - scale)) / 2 + x,
            y: rect.y + (rect.height * (1 - scale)) / 2 + y * 0.65,
            width: rect.width * scale,
            height: rect.height * scale,
          },
          progress * 20,
        ),
      );
    if (controls.current) controls.current.style.opacity = String(Math.max(0, 1 - progress * 4));
    if (shade.current) shade.current.style.opacity = String(1 - progress * 0.94);
  };
  const distance = () => (layer.current?.clientWidth ?? innerWidth) + 12;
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
  const settle = async () => {
    busy.current = true;
    const start = capture();
    await Promise.all([
      start ? animate(main.current, [start, box(fitted(index))], 205) : undefined,
      animate(shade.current, [{ opacity: shade.current?.style.opacity || "1" }, { opacity: "1" }], 160),
      animate(controls.current, [{ opacity: controls.current?.style.opacity || "1" }, { opacity: "1" }], 160),
    ]);
    busy.current = false;
  };
  const dismiss = async (grid: boolean) => {
    if (opening.current) {
      opening.current = false;
      for (const animation of layer.current?.getAnimations({ subtree: true }) ?? []) animation.finish();
    } else if (busy.current) return;
    busy.current = true;
    const start = capture();
    const target = land(index, grid);
    const end = landing(target);
    if (!end || !start || reducedMotion())
      await animate(layer.current, [{ opacity: "1" }, { opacity: "0" }], 200);
    else
      await Promise.all([
        animate(main.current, [start, box(end, tileRadius)], 360, "cubic-bezier(.27,.75,.22,1)"),
        animate(shade.current, [{ opacity: shade.current?.style.opacity || "1" }, { opacity: "0" }], 245),
        animate(
          controls.current,
          [{ opacity: controls.current?.style.opacity || "1" }, { opacity: "0" }],
          150,
        ),
      ]);
    if (!alive.current) return;
    finish();
    if (end && target && !reducedMotion())
      target.animate(
        [
          { boxShadow: "0 0 0 0 transparent" },
          { boxShadow: "0 0 0 2px var(--accent)", offset: 0.19 },
          { boxShadow: "0 0 0 3px transparent" },
        ],
        760,
      );
  };
  const open = async () => {
    const element = main.current;
    const end = fitted(index);
    if (element) Object.assign(element.style, box(end));
    const start = landing(from());
    if (!start || reducedMotion()) await animate(layer.current, [{ opacity: "0" }, { opacity: "1" }], 200);
    else
      await Promise.all([
        animate(element, [box(start, tileRadius), box(end)], 345),
        animate(shade.current, [{ opacity: "0" }, { opacity: "1" }], 330),
        animate(controls.current, [{ opacity: "0" }, { opacity: "1" }], 380),
      ]);
    if (!alive.current || !opening.current) return;
    opening.current = false;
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
  const motion = useRef({ open, place, dismiss, move, wheel });
  motion.current = { open, place, dismiss, move, wheel };
  useImperativeHandle(
    ref,
    () => ({
      dismiss: (grid) => void motion.current.dismiss(grid),
      move: (direction) => void motion.current.move(direction),
    }),
    [],
  );
  useLayoutEffect(() => {
    if (!busy.current && !drag.current && !pinch.current) motion.current.place();
  });
  useLayoutEffect(() => {
    void motion.current.open();
    const element = layer.current;
    element?.focus({ preventScroll: true });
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
    } else pull(Math.max(0, dy), dx * 0.42);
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
    const speed = dy / Math.max(1, event.timeStamp - gesture.t);
    if (ended && (dy > 63 || (dy > 18 && speed > 0.48))) void dismiss(false);
    else void settle();
  };
  const photo = photos[index];
  const source = sources[index];
  const neighborPhoto = neighbor === undefined ? undefined : photos[neighbor];
  return (
    <section
      ref={layer}
      tabIndex={-1}
      className="photo-viewer"
      aria-roledescription="image viewer"
      aria-label={photo ? `${photoName(photo)}, ${index + 1} of ${count}` : undefined}
      onPointerDown={pointerDown}
      onPointerMove={pointerMove}
      onPointerUp={pointerUp}
      onPointerCancel={pointerUp}
      onDoubleClick={(event) => {
        if (busy.current || (event.target as Element).closest("button")) return;
        if (zoom.current.scale > 1) return applyZoom(unzoomed);
        const rect = fitted(index);
        applyZoom({
          scale: 2.5,
          x: -(event.clientX - rect.x - rect.width / 2) * 1.5,
          y: -(event.clientY - rect.y - rect.height / 2) * 1.5,
        });
      }}
    >
      <div ref={shade} className="photo-viewer-shade" />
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
      <div ref={controls} className="photo-viewer-controls">
        {count > 1 && (
          <IconButton label="Show all images" onClick={() => void dismiss(true)}>
            <Grid2x2 size={20} />
          </IconButton>
        )}
        {count > 1 && (
          <IconButton label="Previous image" disabled={index === 0} onClick={() => void move(-1)}>
            <ChevronLeft size={22} />
          </IconButton>
        )}
        {count > 1 && (
          <span className="photo-viewer-count">
            {index + 1} / {count}
          </span>
        )}
        {count > 1 && (
          <IconButton label="Next image" disabled={index === count - 1} onClick={() => void move(1)}>
            <ChevronRight size={22} />
          </IconButton>
        )}
        {photo && (
          <IconButton label="Download" onClick={() => run(() => downloadFile(hostId, photo.media.path, cwd))}>
            <Download size={20} />
          </IconButton>
        )}
        <IconButton label="Close" onClick={() => void dismiss(false)}>
          <ChevronDown size={22} />
        </IconButton>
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
