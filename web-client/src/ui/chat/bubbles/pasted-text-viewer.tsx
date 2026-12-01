import { Dialog } from "../../design-system/dialog";
import { CopyButton } from "./copy-button";

export function PastedTextViewer({ text, close }: { text: string; close(): void }) {
  return (
    <Dialog title="Pasted Text" close={close} wide>
      <div className="pasted-text-actions">
        <CopyButton text={text} label="Copy" />
      </div>
      <pre className="pasted-text">{text}</pre>
    </Dialog>
  );
}
