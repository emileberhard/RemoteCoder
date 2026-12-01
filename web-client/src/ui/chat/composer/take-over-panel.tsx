import { Ellipsis, Hand, Lock, LockOpen } from "lucide-react";
import { useState } from "react";
import type { ConversationActivityState } from "../../../workspace/conversation-activity";
import { Dialog } from "../../design-system/dialog";

export function TakeOverPanel({
  activity,
  takingOver,
  takeOver,
}: {
  activity: ConversationActivityState | undefined;
  takingOver: boolean;
  takeOver(): void;
}) {
  const [confirming, setConfirming] = useState(false);
  const running = activity === "working" || activity === "waiting";
  const title = takingOver
    ? "Taking over…"
    : activity === "working"
      ? "Working in another client"
      : activity === "waiting"
        ? "Needs input in another client"
        : "Open in another client";
  return (
    <>
      <button
        type="button"
        className="take-over-panel"
        aria-label={title}
        title="Take over this conversation here"
        disabled={takingOver}
        onClick={() => setConfirming(true)}
      >
        <span className={`take-over-status ${activity === "working" && !takingOver ? "working" : ""}`}>
          {activity === "waiting" ? <Hand size={20} /> : <Ellipsis size={22} />}
        </span>
        <span className="take-over-title">{title}</span>
        <span className="take-over-lock">{takingOver ? <LockOpen size={19} /> : <Lock size={19} />}</span>
      </button>
      {confirming && (
        <Dialog title="Take over this conversation?" close={() => setConfirming(false)}>
          <p className="dialog-message">
            {running
              ? "Its current turn in the other client will stop."
              : "It will be closed in the other client."}
          </p>
          <div className="dialog-actions">
            <button type="button" className="secondary" onClick={() => setConfirming(false)}>
              Cancel
            </button>
            <button
              type="button"
              className="primary destructive"
              onClick={() => {
                setConfirming(false);
                takeOver();
              }}
            >
              Take Over
            </button>
          </div>
        </Dialog>
      )}
    </>
  );
}
