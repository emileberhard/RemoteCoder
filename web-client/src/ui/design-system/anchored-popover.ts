import { type RefObject, useEffect, useId, useRef } from "react";

type AnchoredPopoverOptions = {
  placement?: "auto" | "above";
  anchor?: RefObject<HTMLElement | null>;
  onToggle?: (open: boolean) => void;
};

export function useAnchoredPopover(align: "start" | "center" | "end", options?: AnchoredPopoverOptions) {
  const id = useId();
  const trigger = useRef<HTMLButtonElement>(null);
  const surface = useRef<HTMLDivElement>(null);
  const placement = options?.placement ?? "auto";
  const anchorRef = options?.anchor;
  const onToggleRef = useRef(options?.onToggle);
  onToggleRef.current = options?.onToggle;
  useEffect(() => {
    const popover = surface.current;
    if (!popover) return;
    let observer: ResizeObserver | undefined;
    const position = () => {
      const anchor = anchorRef?.current ?? trigger.current;
      if (!anchor || !popover.matches(":popover-open")) return;
      const bounds = anchor.getBoundingClientRect();
      if (placement === "above")
        popover.style.maxHeight = `${Math.min(260, Math.max(120, Math.floor(bounds.top - 16)))}px`;
      const width = popover.offsetWidth;
      const left =
        align === "end"
          ? bounds.right - width
          : align === "center"
            ? bounds.left + bounds.width / 2 - width / 2
            : bounds.left;
      const height = popover.offsetHeight;
      const below = bounds.bottom + 6;
      const top =
        placement === "above"
          ? Math.max(8, bounds.top - 8 - height)
          : below + height <= innerHeight - 8
            ? below
            : Math.max(8, bounds.top - 6 - height);
      popover.style.left = `${Math.max(8, Math.min(left, innerWidth - width - 8))}px`;
      popover.style.top = `${top}px`;
    };
    const cleanupWatch = () => {
      observer?.disconnect();
      observer = undefined;
      window.removeEventListener("resize", position);
    };
    const toggled = (event: Event) => {
      const open = (event as ToggleEvent).newState === "open";
      onToggleRef.current?.(open);
      if (!open) {
        cleanupWatch();
        return;
      }
      position();
      if (placement === "above") {
        observer = new ResizeObserver(position);
        observer.observe(popover);
        window.addEventListener("resize", position);
      }
    };
    popover.addEventListener("toggle", toggled);
    return () => {
      popover.removeEventListener("toggle", toggled);
      cleanupWatch();
    };
  }, [align, placement, anchorRef]);
  return { id, trigger, surface };
}
