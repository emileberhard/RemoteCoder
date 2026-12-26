import { X } from "lucide-react";
import { type ReactNode, useLayoutEffect, useRef } from "react";
import { createPortal } from "react-dom";
import { IconButton } from "./icon-button";

export function Dialog({
  title,
  heading,
  close,
  children,
  wide = false,
  footerActions,
}: {
  title: string;
  heading?: ReactNode;
  close(): void;
  children: ReactNode;
  wide?: boolean;
  footerActions?: ReactNode;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useLayoutEffect(() => {
    const dialog = ref.current;
    dialog?.showModal();
    return () => dialog?.close();
  }, []);
  const dismiss = (
    <IconButton label="Close" onClick={close}>
      <X size={19} />
    </IconButton>
  );
  return createPortal(
    <dialog ref={ref} aria-label={title} className={`dialog ${wide ? "wide" : ""}`} onCancel={close}>
      {!footerActions && (
        <div className="dialog-header">
          {heading ?? <h2>{title}</h2>}
          {dismiss}
        </div>
      )}
      {children}
      {footerActions && (
        <footer className="dialog-footer">
          {dismiss}
          {footerActions}
        </footer>
      )}
    </dialog>,
    document.body,
  );
}
