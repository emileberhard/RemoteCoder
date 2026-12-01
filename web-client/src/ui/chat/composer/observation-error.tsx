import { AlertCircle } from "lucide-react";
import { useState } from "react";
import { Dialog } from "../../design-system/dialog";
import { IconButton } from "../../design-system/icon-button";

export function ObservationErrorControl({ message, retry }: { message: string; retry(): void }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <IconButton label="Live updates error" className="observation-error" onClick={() => setOpen(true)}>
        <AlertCircle size={18} />
      </IconButton>
      {open && (
        <Dialog title="Live updates error" close={() => setOpen(false)}>
          <p className="dialog-message observation-error-message">{message}</p>
          <div className="dialog-actions">
            <button type="button" className="secondary" onClick={() => setOpen(false)}>
              Close
            </button>
            <button
              type="button"
              className="secondary"
              onClick={() => void navigator.clipboard?.writeText(message)}
            >
              Copy full error
            </button>
            <button
              type="button"
              className="primary"
              onClick={() => {
                setOpen(false);
                retry();
              }}
            >
              Retry
            </button>
          </div>
        </Dialog>
      )}
    </>
  );
}
