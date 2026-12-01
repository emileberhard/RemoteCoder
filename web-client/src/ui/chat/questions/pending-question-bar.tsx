import { ChevronRight, MessageCircleQuestion } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { addressKey } from "../../../protocol/boundary";
import type { Conversation } from "../../../workspace/conversation-session";
import { Dialog } from "../../design-system/dialog";
import { useRun, useWorkspace } from "../../workspace-context";
import { QuestionCard } from "./question-card";
import { questionDeliveries } from "./question-flow";

export function usePendingQuestions(conversation?: Conversation) {
  const [sheet, setSheet] = useState<{ key: string; itemId: string }>();
  const questions = conversation?.questions;
  const pending =
    questions?.status === "ready" && questions.value.coverage === "ready"
      ? questions.value.records.filter((record) => questions.value.pendingItemIds?.includes(record.itemId))
      : [];
  const key = conversation && addressKey(conversation.address);
  const reveal = () => {
    const first = pending[0];
    if (!first || !key) return;
    const card = document.querySelector(`[data-question-item="${CSS.escape(first.itemId)}"]`);
    if (card) card.scrollIntoView({ block: "center", behavior: "smooth" });
    else setSheet({ key, itemId: first.itemId });
  };
  const presented =
    sheet && conversation && sheet.key === key ? (
      <PendingQuestionSheet
        conversation={conversation}
        itemId={sheet.itemId}
        close={() => setSheet(undefined)}
      />
    ) : null;
  return { pending, reveal, presented };
}

export function PendingQuestionBar({ conversation }: { conversation?: Conversation }) {
  const { pending, reveal, presented } = usePendingQuestions(conversation);
  return (
    <>
      {pending.length > 0 && (
        <button type="button" className="pending-question-bar" onClick={reveal}>
          <MessageCircleQuestion size={15} />
          {pending.length === 1 ? "The agent has a question for you" : `${pending.length} questions for you`}
          <ChevronRight size={15} />
        </button>
      )}
      {presented}
    </>
  );
}

function PendingQuestionSheet({
  conversation,
  itemId,
  close,
}: {
  conversation: Conversation;
  itemId: string;
  close(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const questions = conversation.questions;
  const record =
    questions.status === "ready"
      ? questions.value.records.find((value) => value.itemId === itemId)
      : undefined;
  const ready = questions.status === "ready" && questions.value.coverage === "ready";
  const pending =
    ready &&
    questions.value.pendingItemIds?.includes(itemId) === true &&
    record?.questions.some((slot) => slot.resolution === "pending") === true;
  const resolved =
    (ready && questions.value.pendingItemIds?.includes(itemId) === false) ||
    (record !== undefined && !record.questions.some((slot) => slot.resolution === "pending"));
  const wasActionable = useRef(false);
  const latest = useRef(conversation);
  latest.current = conversation;
  useEffect(() => {
    if (wasActionable.current && resolved) close();
    if (pending) wasActionable.current = true;
  }, [pending, resolved, close]);
  useEffect(() => {
    if (itemId) run(() => workspace.refreshQuestions(latest.current));
  }, [itemId, run, workspace]);
  return (
    <Dialog title="Question" close={close}>
      {record ? (
        <QuestionCard
          record={record}
          ready={ready}
          deliveries={questionDeliveries(conversation.rows, record.itemId)}
        />
      ) : (
        <div className="question-sheet-unavailable">
          <MessageCircleQuestion size={28} />
          <h3>Question unavailable</h3>
          <p>Refresh this conversation to check its current status.</p>
        </div>
      )}
    </Dialog>
  );
}
