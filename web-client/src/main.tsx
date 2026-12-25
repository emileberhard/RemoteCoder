import { useState } from "react";
import { createRoot } from "react-dom/client";
import { MarkdownRendering } from "./rendering";
import { ChatRoot } from "./ui/chat-root";
import { BrowserSession } from "./ui/unlock-screen";
import { WorkspaceContext } from "./ui/workspace-context";
import { Workspace } from "./workspace/workspace";
import "./styles.css";

function WorkspaceWindow({ canSignOut }: { canSignOut: boolean }) {
  const [workspace] = useState(() => {
    const owner = new Workspace(undefined, localStorage);
    owner.setRenderer(new MarkdownRendering((id, result) => owner.markdownReady(id, result)));
    return owner;
  });
  return (
    <WorkspaceContext.Provider value={workspace}>
      <ChatRoot canSignOut={canSignOut} />
    </WorkspaceContext.Provider>
  );
}

const container = document.getElementById("root");
if (!container) throw new Error("RemoteCoder root element is missing");
createRoot(container).render(
  <BrowserSession>{(canSignOut) => <WorkspaceWindow canSignOut={canSignOut} />}</BrowserSession>,
);
