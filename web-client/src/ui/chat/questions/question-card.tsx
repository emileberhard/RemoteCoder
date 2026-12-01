import { Check, ChevronLeft, ChevronRight, Circle, CircleCheck, MessageCircle } from "lucide-react";
import { useState } from "react";
import { providerNames } from "../../../protocol/agent-provider";
import type { QuestionRecord } from "../../../protocol/boundary";
import { useRun, useWorkspace } from "../../workspace-context";
import {
  answerTexts,
  currentIndex,
  deliveryDescription,
  freeText,
  isAnswered,
  preventsSend,
  type QuestionDelivery,
  questionFlow,
  selectOption,
  setFreeText,
  step,
} from "./question-flow";

const foldedOptions = 6;

export function QuestionCard({
  record,
  ready,
  deliveries: receipts,
}: {
  record: QuestionRecord;
  ready: boolean;
  deliveries: readonly QuestionDelivery[];
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const [flow, setFlow] = useState(() => questionFlow(record));
  const [anyway, setAnyway] = useState(false);
  const [allowed, setAllowed] = useState<ReadonlySet<string>>(new Set());
  const [expandedOptions, setExpandedOptions] = useState<ReadonlySet<number>>(new Set());
  const [expandedText, setExpandedText] = useState<ReadonlySet<number>>(new Set());
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const provider = workspace.selectedConversation?.header.provider;
  const deliveries = receipts.filter((delivery) =>
    delivery.indices.some((index) => record.questions[index]?.resolution !== "answered"),
  );
  const blocking = deliveries.filter((delivery) => preventsSend(delivery, allowed));
  const blocked = (index: number) => blocking.some((delivery) => delivery.indices.includes(index));
  const pending = record.questions.filter((slot) => slot.resolution === "pending");
  const indices = record.questions
    .filter((slot) =>
      anyway
        ? slot.resolution === "dismissed" || slot.resolution === "superseded"
        : slot.resolution === "pending",
    )
    .map((slot) => slot.index)
    .filter((index) => !blocked(index));
  const current = currentIndex(flow, indices);
  const position = indices.indexOf(current);
  const several = indices.length > 1;
  const last = position === indices.length - 1;
  const perform = (operation: () => Promise<unknown>) => {
    if (busy) return;
    setBusy(true);
    setError(undefined);
    operation()
      .catch((failure: unknown) => setError(failure instanceof Error ? failure.message : String(failure)))
      .finally(() => setBusy(false));
  };
  const checkStatus = () =>
    perform(async () => {
      const conversation = workspace.selectedConversation;
      if (conversation) await workspace.loadConversation(conversation.address);
      await workspace.refreshQuestions();
    });
  const sendAgain = (delivery: QuestionDelivery) => {
    if (!window.confirm("An earlier answer may still arrive. Sending again can create a duplicate.")) return;
    if (workspace.draft.uncertain === delivery.id) workspace.updateDraft({ uncertain: undefined });
    setAllowed((previous) => new Set([...previous, delivery.id]));
  };
  const send = () => {
    const answers = answerTexts(flow, record, indices);
    if (answers) perform(() => workspace.answerQuestion(record, answers));
  };
  const question = record.questions[current];
  const shown = question
    ? expandedOptions.has(current)
      ? question.options.length
      : Math.min(question.options.length, foldedOptions)
    : 0;
  const text = freeText(flow, current);
  const textOpen = !question?.options.length || expandedText.has(current) || text !== "";
  return (
    <article className="question-card" data-question-item={record.itemId} aria-busy={busy}>
      <div className="question-card-header">
        <MessageCircle size={17} />
        <span>
          {provider ? providerNames[provider] : "The agent"} {ready && pending.length ? "is asking" : "asked"}
        </span>
      </div>
      {record.questions
        .filter((slot) => slot.resolution !== "pending")
        .map((slot) => (
          <div className="question-resolved" key={slot.index}>
            <span>{slot.title}</span>
            {slot.answer ? (
              <p>
                <Check size={14} />
                {slot.answer.text}
              </p>
            ) : (
              <small>{slot.resolution === "dismissed" ? "Dismissed" : "The conversation moved on"}</small>
            )}
          </div>
        ))}
      {!ready ? (
        <>
          {pending.map((slot) => (
            <h3 key={slot.index}>{slot.title}</h3>
          ))}
          <p className="question-status">Question status needs refreshing</p>
          <button type="button" className="text-button" disabled={busy} onClick={checkStatus}>
            Refresh status
          </button>
        </>
      ) : (
        <>
          {deliveries.map((delivery) => (
            <div className="question-delivery" key={delivery.id}>
              <p className="question-status">{deliveryDescription(delivery)}</p>
              {(delivery.status === "uncertain" || delivery.status === "admitted") && (
                <div className="question-delivery-actions">
                  <button type="button" className="text-button" disabled={busy} onClick={checkStatus}>
                    Check delivery
                  </button>
                  {!allowed.has(delivery.id) && (
                    <button
                      type="button"
                      className="text-button"
                      disabled={busy}
                      onClick={() => sendAgain(delivery)}
                    >
                      Send again…
                    </button>
                  )}
                </div>
              )}
            </div>
          ))}
          {question && indices.length > 0 ? (
            <div className="question-flow">
              {several && (
                <div className="question-progress">
                  <span>
                    Question {position + 1} of {indices.length}
                  </span>
                  <div className="question-dots">
                    {indices.map((index) => (
                      <button
                        type="button"
                        key={index}
                        aria-label={`Question ${indices.indexOf(index) + 1}`}
                        aria-current={index === current ? "step" : undefined}
                        className={`${index === current ? "current" : ""} ${isAnswered(flow, index) ? "answered" : ""}`}
                        onClick={() => setFlow((previous) => ({ ...previous, current: index }))}
                      />
                    ))}
                  </div>
                </div>
              )}
              <h3>{question.title}</h3>
              <div className="question-options">
                {question.options.slice(0, shown).map((option, index) => {
                  const chosen =
                    flow.answers[current]?.kind === "option" && flow.answers[current]?.option === index;
                  return (
                    <button
                      type="button"
                      key={option}
                      className={chosen ? "chosen" : ""}
                      aria-pressed={chosen}
                      disabled={busy}
                      onClick={() => {
                        setFlow((previous) => selectOption(previous, current, index));
                        setExpandedText(
                          (previous) => new Set([...previous].filter((value) => value !== current)),
                        );
                      }}
                    >
                      <span>{option}</span>
                      {index === 0 && <span className="suggested-tag">Suggested</span>}
                      {chosen ? (
                        <CircleCheck size={17} className="option-mark" />
                      ) : (
                        <Circle size={17} className="option-mark" />
                      )}
                    </button>
                  );
                })}
              </div>
              {shown < question.options.length && (
                <button
                  type="button"
                  className="text-button"
                  onClick={() => setExpandedOptions((previous) => new Set([...previous, current]))}
                >
                  Show all {question.options.length} options
                </button>
              )}
              {textOpen ? (
                <input
                  aria-label="Your answer"
                  placeholder="Your answer"
                  disabled={busy}
                  value={text}
                  onChange={(event) =>
                    setFlow((previous) => setFreeText(previous, current, event.target.value))
                  }
                  onKeyDown={(event) => {
                    if (event.key !== "Enter") return;
                    event.preventDefault();
                    if (!last) setFlow((previous) => step(previous, indices, 1));
                  }}
                />
              ) : (
                <button
                  type="button"
                  className="question-something-else"
                  onClick={() => setExpandedText((previous) => new Set([...previous, current]))}
                >
                  Something else…
                </button>
              )}
              <div className="question-actions">
                {position > 0 && (
                  <button type="button" onClick={() => setFlow((previous) => step(previous, indices, -1))}>
                    <ChevronLeft size={15} />
                    Back
                  </button>
                )}
                {last ? (
                  <button
                    type="button"
                    className="primary"
                    disabled={busy || !answerTexts(flow, record, indices)}
                    onClick={send}
                  >
                    {busy ? "Sending…" : several ? "Send answers" : "Send answer"}
                  </button>
                ) : (
                  <button type="button" onClick={() => setFlow((previous) => step(previous, indices, 1))}>
                    Next
                    <ChevronRight size={15} />
                  </button>
                )}
              </div>
            </div>
          ) : (
            !anyway &&
            !blocking.length &&
            record.questions.some(
              (slot) => slot.resolution === "dismissed" || slot.resolution === "superseded",
            ) && (
              <button type="button" className="text-button" onClick={() => setAnyway(true)}>
                Answer anyway
              </button>
            )
          )}
          {pending.length > 0 && !blocking.length && (
            <button
              type="button"
              className="text-button question-dismiss"
              disabled={busy}
              title="Stops asking for attention without sending an answer or stopping the agent"
              onClick={() => perform(() => workspace.dismissQuestion(record))}
            >
              Dismiss question
            </button>
          )}
        </>
      )}
      {error && <p className="question-status">{error}</p>}
    </article>
  );
}
