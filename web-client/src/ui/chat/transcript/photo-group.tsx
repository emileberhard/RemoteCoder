import { ChevronRight, Eye, ImageOff } from "lucide-react";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { type PhotoImages, type PhotoSource, type PhotoState, photoKey, photoSource } from "./photo-images";
import { overviewPage, stripLayout } from "./photo-layout";
import type { PhotoGroup, PhotoOccurrence } from "./timeline-segments";

export type GalleryStart =
  | Readonly<{ kind: "viewer"; index: number }>
  | Readonly<{ kind: "overview"; page: number }>;

const loading: PhotoState = { status: "loading" };

export const photoName = (photo: PhotoOccurrence) => photo.media.name ?? "Image";
export const photoSourceOf = (photo: PhotoOccurrence, hostId: string, cwd: string): PhotoSource => ({
  hostId,
  cwd,
  path: photo.media.path,
  mimeType: photo.media.mimeType,
});

export function usePhotos(
  images: PhotoImages,
  sources: readonly PhotoSource[],
  admitted: boolean,
  priority = false,
) {
  const held = useRef(new Map<string, () => void>());
  const signature = sources.map(photoKey).join("\n");
  const [, setRevision] = useState(0);
  useEffect(() => {
    const leases = held.current;
    const changed = () => setRevision((revision) => revision + 1);
    const wanted = new Set(admitted && signature ? signature.split("\n") : []);
    for (const key of wanted)
      if (!leases.has(key)) leases.set(key, images.acquire(photoSource(key), changed, priority));
    for (const [key, release] of leases)
      if (!wanted.has(key)) {
        release();
        leases.delete(key);
      }
    changed();
  }, [images, signature, admitted, priority]);
  useEffect(() => {
    const leases = held.current;
    return () => {
      for (const release of leases.values()) release();
      leases.clear();
    };
  }, []);
  return sources.map((source) => (admitted ? images.state(source) : loading));
}

export function PhotoThumbnail({ state }: { state: PhotoState | undefined }) {
  if (state?.status === "ready") return <img src={state.url} alt="" decoding="async" draggable={false} />;
  if (state?.status === "failed") return <ImageOff size={18} aria-hidden="true" />;
  return <span className="photo-placeholder" aria-hidden="true" />;
}

export function PhotoStrip({
  images,
  group,
  hostId,
  cwd,
  open,
}: {
  images: PhotoImages;
  group: PhotoGroup;
  hostId: string;
  cwd: string;
  open(start: GalleryStart): void;
}) {
  const root = useRef<HTMLDivElement>(null);
  const [width, setWidth] = useState(Number.POSITIVE_INFINITY);
  const [visible, setVisible] = useState(false);
  useLayoutEffect(() => {
    const element = root.current;
    if (!element) return;
    setWidth(element.clientWidth);
    const resize = new ResizeObserver(([entry]) => {
      if (entry) setWidth(entry.contentRect.width);
    });
    const intersection = new IntersectionObserver(([entry]) => setVisible(entry?.isIntersecting === true), {
      rootMargin: "400px",
    });
    resize.observe(element);
    intersection.observe(element);
    return () => {
      resize.disconnect();
      intersection.disconnect();
    };
  }, []);
  const count = group.photos.length;
  const layout = stripLayout(count, width);
  const tiles = group.photos.slice(0, layout.remaining ? layout.shown + 1 : layout.shown);
  const states = usePhotos(
    images,
    tiles.map((photo) => photoSourceOf(photo, hostId, cwd)),
    visible,
  );
  const single = group.photos.length === 1 ? group.photos[0] : undefined;
  return (
    <div ref={root} className="photo-strip">
      <div className="photo-group" data-photo-group={group.id}>
        <div className="photo-group-frame">
          <div
            className="photo-group-tiles"
            style={{ gridTemplateColumns: `repeat(${layout.columns}, 56px)` }}
          >
            {tiles.map((photo, index) =>
              index < layout.shown ? (
                <button
                  key={photo.id}
                  type="button"
                  className="photo-tile"
                  data-photo-index={index}
                  aria-label={
                    states[index]?.status === "failed" ? `${photoName(photo)}, unavailable` : photoName(photo)
                  }
                  onClick={() => open({ kind: "viewer", index })}
                >
                  <PhotoThumbnail state={states[index]} />
                </button>
              ) : (
                <button
                  key="overflow"
                  type="button"
                  className="photo-tile overflow"
                  data-photo-overflow=""
                  aria-label={`${layout.remaining} more images`}
                  onClick={() => open({ kind: "overview", page: overviewPage(index) })}
                >
                  <PhotoThumbnail state={states[index]} />
                  <span>+{layout.remaining}</span>
                </button>
              ),
            )}
          </div>
        </div>
        <button
          type="button"
          className="photo-group-open"
          aria-label={single ? `Open ${photoName(single)}` : `Show all ${count} images`}
          onClick={() => open(single ? { kind: "viewer", index: 0 } : { kind: "overview", page: 0 })}
        >
          <Eye size={20} />
          {!single && <ChevronRight size={14} strokeWidth={2.6} />}
        </button>
      </div>
    </div>
  );
}
