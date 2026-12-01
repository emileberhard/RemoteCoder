import { useEffect, useRef } from "react";
import { webBuild } from "../../../gateway";
import { browserVisuals } from "../../../platform/visuals";
import { type Address, addressKey, type VisualPublication } from "../../../protocol/boundary";
import { useWorkspace } from "../../workspace-context";

export function PublishedVisual({ visual, address }: { visual: VisualPublication; address: Address }) {
  const workspace = useWorkspace();
  const root = useRef<HTMLDivElement>(null);
  const latestAddress = useRef(address);
  latestAddress.current = address;
  const conversation = addressKey(address);
  useEffect(() => {
    if (!root.current || !conversation) return;
    const address = latestAddress.current;
    let frames: ReturnType<typeof browserVisuals.mount> | undefined;
    const page = workspace.openVisualPage({ address, title: visual.title, digest: visual.digest }, (json) =>
      frames?.deliverState(json),
    );
    frames = browserVisuals.mount(
      root.current,
      `/api/hosts/${encodeURIComponent(address.hostId)}/visuals/${visual.digest}${webBuild ? `?v=${encodeURIComponent(webBuild)}` : ""}`,
      visual.title,
      page,
    );
    return () => {
      frames?.dispose();
      page.dispose();
    };
  }, [visual.digest, visual.title, conversation, workspace]);
  return (
    <div className="agent-row">
      <div className="html-visual" ref={root} />
    </div>
  );
}
