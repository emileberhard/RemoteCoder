import { Maximize2 } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { browserVisuals } from "../../../platform/visuals";
import { type Address, addressKey, type VisualPublication } from "../../../protocol/boundary";
import { useWorkspace } from "../../workspace-context";
import { useOpenVisual, VisualCaption, visualURL } from "../visual/visual-viewer";

export function PublishedVisual({ visual, address }: { visual: VisualPublication; address: Address }) {
  const workspace = useWorkspace();
  const open = useOpenVisual();
  const root = useRef<HTMLDivElement>(null);
  const latestAddress = useRef(address);
  latestAddress.current = address;
  const conversation = addressKey(address);
  const url = visualURL(address.hostId, visual.digest);
  const [tall, setTall] = useState(() => browserVisuals.isTall(url));
  const folded = tall && open !== undefined;
  useEffect(() => {
    if (folded || !root.current || !conversation) return;
    const address = latestAddress.current;
    let frames: ReturnType<typeof browserVisuals.mount> | undefined;
    const page = workspace.openVisualPage(
      { address, title: visual.title, digest: visual.digest, viewing: false },
      (json) => frames?.deliverState(json),
    );
    frames = browserVisuals.mount(root.current, url, visual.title, page, () => setTall(true));
    return () => {
      frames?.dispose();
      page.dispose();
    };
  }, [visual.digest, visual.title, conversation, workspace, url, folded]);
  return (
    <div className="agent-row">
      {folded ? (
        <button type="button" className="visual-open-row" onClick={() => open?.(visual.title, "latest")}>
          <span>{visual.title}</span>
          <Maximize2 size={15} aria-hidden="true" />
        </button>
      ) : (
        <>
          <VisualCaption
            address={address}
            title={visual.title}
            digest={visual.digest}
            selection="latest"
            earlier={false}
          />
          <div className="html-visual" ref={root} data-visual-title={visual.title} />
        </>
      )}
    </div>
  );
}
