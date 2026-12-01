import { AlignLeft } from "lucide-react";
import { useMemo, useState } from "react";
import { pastedTextTitle } from "../../../workspace/inline-pasted-text";
import { firstLine, lineCountLabel, userMessageText } from "../../../workspace/user-message-text";
import { pinCount, useOpenVisual } from "../visual/visual-viewer";
import { HostAttachment } from "./host-attachment";
import { PastedTextViewer } from "./pasted-text-viewer";

export function UserText({ text, hostId, cwd }: { text: string; hostId: string; cwd: string }) {
  const message = useMemo(() => userMessageText(text), [text]);
  const [viewing, setViewing] = useState<string>();
  const openVisual = useOpenVisual();
  return (
    <div>
      {message.questionReplies ? (
        message.questionReplies.map((reply, index) => (
          <div className="question-reply" key={index}>
            <span>Answered: {reply.question}</span>
            <p>{reply.answer}</p>
          </div>
        ))
      ) : message.inline ? (
        <p>
          {message.inline.map((run, index) =>
            run.type === "text" ? (
              run.text
            ) : (
              <button
                type="button"
                className="inline-paste"
                key={`paste:${index}`}
                aria-label={`Pasted text, ${pastedTextTitle(run.entry.text)}`}
                onClick={() => setViewing(run.entry.text)}
              >
                <AlignLeft size={13} />
                <span>{pastedTextTitle(run.entry.text)}</span>
              </button>
            ),
          )}
        </p>
      ) : (
        message.body && <p>{message.body}</p>
      )}
      {message.visualContexts.map((visual, index) => {
        const label = visual.pins.length ? `${visual.title} · ${pinCount(visual.pins.length)}` : visual.title;
        return openVisual ? (
          <button
            type="button"
            className="attachment-link"
            key={index}
            onClick={() => openVisual(visual.title, visual.version)}
          >
            {label}
          </button>
        ) : (
          <span className="attachment-link" key={index}>
            {label}
          </span>
        );
      })}
      {!message.inline &&
        message.pasted.map((entry) => (
          <button
            type="button"
            className="attachment-link pasted-attachment"
            key={entry.id}
            onClick={() => setViewing(entry.text)}
          >
            <AlignLeft size={15} />
            <span>{firstLine(entry.text)}</span>
            <span className="attachment-detail">{lineCountLabel(entry.text)}</span>
          </button>
        ))}
      {message.filePaths.map((path) => (
        <HostAttachment key={path} path={path} hostId={hostId} cwd={cwd} />
      ))}
      {viewing !== undefined && <PastedTextViewer text={viewing} close={() => setViewing(undefined)} />}
    </div>
  );
}
