import {
  type PointerEvent,
  type ReactNode,
  type RefObject,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";

const holdDelay = 500;
const holdSlop = 8;

type Presentation<Subject> = Readonly<{ subject: Subject; x: number; y: number }>;
type Press<Subject> = {
  pointerId: number;
  x: number;
  y: number;
  timer?: ReturnType<typeof setTimeout>;
  pending?: Presentation<Subject>;
  slide?: AbortController;
  hovered?: HTMLElement;
  moved?: boolean;
  down: boolean;
  held: boolean;
};

function stopTracking(current: Press<unknown>) {
  clearTimeout(current.timer);
  current.slide?.abort();
  current.hovered?.removeAttribute("data-sliding");
  current.down = false;
}

export function useContextMenu<Subject>(touch: "release" | "slide" = "release") {
  const surface = useRef<HTMLDivElement>(null);
  const [presentation, setPresentation] = useState<Presentation<Subject>>();
  const press = useRef<Press<Subject>>(undefined);
  useLayoutEffect(() => {
    const popover = surface.current;
    if (!presentation || !popover) return;
    if (!popover.matches(":popover-open")) popover.showPopover();
    const { offsetWidth: width, offsetHeight: height } = popover;
    const x = press.current?.slide ? presentation.x - width / 2 : presentation.x;
    popover.style.left = `${Math.max(8, Math.min(x, innerWidth - width - 8))}px`;
    popover.style.top = `${Math.max(8, Math.min(presentation.y, innerHeight - height - 8))}px`;
  }, [presentation]);
  useEffect(() => {
    const popover = surface.current;
    if (!popover) return;
    const toggled = (event: Event) => {
      if ((event as ToggleEvent).newState === "closed") setPresentation(undefined);
    };
    popover.addEventListener("toggle", toggled);
    return () => {
      popover.removeEventListener("toggle", toggled);
      if (press.current) stopTracking(press.current);
    };
  }, []);
  const actionAt = (event: PointerEvent) => {
    const item = document
      .elementFromPoint(event.clientX, event.clientY)
      ?.closest<HTMLElement>('[role="menuitem"]:enabled');
    return item && surface.current?.contains(item) ? item : undefined;
  };
  const release = (event: PointerEvent) => {
    const current = press.current;
    if (!current?.down || current.pointerId !== event.pointerId) return;
    stopTracking(current);
    if (current.slide && current.held) {
      if (event.type === "pointercancel") surface.current?.hidePopover();
      else {
        event.currentTarget.addEventListener(
          "touchend",
          (end) => {
            end.preventDefault();
            if (press.current === current) press.current = undefined;
          },
          { once: true, passive: false },
        );
        if (!current.moved) return;
        const item = actionAt(event);
        if (item) item.click();
        else surface.current?.hidePopover();
      }
      return;
    }
    const pending = current.pending;
    current.pending = undefined;
    if (pending) setTimeout(() => setPresentation(pending));
  };
  const triggerProps = (subject: Subject) => ({
    onContextMenu(event: { preventDefault(): void; clientX: number; clientY: number }) {
      event.preventDefault();
      const presentation = { subject, x: event.clientX, y: event.clientY };
      const current = press.current;
      if (current?.slide && (current.down || current.held)) return;
      if (current?.down) {
        clearTimeout(current.timer);
        current.held = true;
        current.pending = presentation;
      } else setPresentation(presentation);
    },
    onPointerDown(event: PointerEvent) {
      const { clientX: x, clientY: y } = event;
      if (!event.isPrimary) return;
      if (press.current) stopTracking(press.current);
      const current: Press<Subject> = { pointerId: event.pointerId, x, y, down: true, held: false };
      if (touch === "slide" && event.pointerType === "touch") {
        current.slide = new AbortController();
        event.currentTarget.addEventListener(
          "touchmove",
          (move) => {
            if (current.held) move.preventDefault();
          },
          { passive: false, signal: current.slide.signal },
        );
      }
      if (event.pointerType === "touch")
        current.timer = setTimeout(
          () => {
            current.held = true;
            if (current.slide) setPresentation({ subject, x, y });
            else current.pending = { subject, x, y };
          },
          current.slide ? 280 : holdDelay,
        );
      press.current = current;
    },
    onPointerMove(event: PointerEvent) {
      const current = press.current;
      if (!current?.down || current.pointerId !== event.pointerId) return;
      if (Math.hypot(event.clientX - current.x, event.clientY - current.y) > holdSlop) current.moved = true;
      if (!current.moved) return;
      if (!current.held) clearTimeout(current.timer);
      else if (current.slide) {
        const next = actionAt(event);
        if (next === current.hovered) return;
        current.hovered?.removeAttribute("data-sliding");
        current.hovered = next;
        next?.setAttribute("data-sliding", "");
      }
    },
    onPointerUp: release,
    onPointerCancel: release,
  });
  const consumeHold = () => {
    const held = press.current?.held === true;
    press.current = undefined;
    return held;
  };
  return { surface, subject: presentation?.subject, triggerProps, consumeHold };
}

export function ContextMenu({
  surface,
  children,
}: {
  surface: RefObject<HTMLDivElement | null>;
  children: ReactNode;
}) {
  return (
    <div ref={surface} popover="auto" role="menu" className="menu-surface">
      {children}
    </div>
  );
}
