import { AlertCircle, X } from "lucide-react";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { api } from "../gateway";
import { browserDiagrams } from "../platform/diagrams";
import { hasDroppedFiles } from "../platform/dropped-files";
import { browserVisuals } from "../platform/visuals";
import { addressKey } from "../protocol/boundary";
import { acceptsDirectInput } from "../workspace/conversation-header";
import { chatNavigationTarget } from "../workspace/conversation-sidebar-navigation";
import { isHostUnavailable } from "../workspace/host-presentation";
import { SubagentControls } from "./agents/subagent-controls";
import { ChangesReview } from "./chat/changes/changes-review";
import { isChatNavigationKey, useCommandShortcuts } from "./chat/chat-commands";
import { ChatHeader } from "./chat/chat-header";
import { type ChatWindow, useChatWindowActions } from "./chat/chat-window-actions";
import { CommandPalette } from "./chat/command-palette";
import { CompletionBanner } from "./chat/completion-banner";
import { Composer, type ComposerHandle } from "./chat/composer/composer";
import { EmptyConversation } from "./chat/empty-conversation";
import { HostAvailabilityLines } from "./chat/host-availability-lines";
import { Inspector } from "./chat/inspector";
import { MediaProvider, VoiceCallBar, VoiceCallProvider, VoicePanel } from "./chat/media";
import { ConversationStatusPills, type StatusPillsHandle } from "./chat/transcript/status-pills";
import { Transcript, type TranscriptHandle } from "./chat/transcript/transcript";
import { type ChatRename, ChatRenameDialog } from "./conversations/chat-rename-dialog";
import { HistorySidebar } from "./conversations/history-sidebar";
import { DeploymentUpdate } from "./deployment-update";
import { DiagramThemeContext, useDarkAppearance, visualTheme } from "./design-system/appearance";
import { IconButton } from "./design-system/icon-button";
import { DirectoryPicker } from "./directory-picker/directory-picker";
import { WorkspaceEntry } from "./selection-restore";
import { SettingsDialog, type SettingsTab } from "./settings/settings-dialog";
import { UnlockScreen } from "./unlock-screen";
import { useRun, useSnapshot, useWorkspace } from "./workspace-context";

const compactQuery = "(max-width: 760px)";

import type { ReplyReview } from "../workspace/reply-edits";

type Modal =
  | { kind: "settings"; tab: SettingsTab }
  | { kind: "rename"; rename: ChatRename }
  | { kind: "changes"; reply?: ReplyReview; address?: string }
  | { kind: "directory" | "palette" };

export function ChatRoot() {
  const workspace = useWorkspace();
  const run = useRun();
  const snapshot = useSnapshot();
  const [session, setSession] = useState<"loading" | "login" | "ready">("loading");
  const [loginError, setLoginError] = useState("");
  const [drawer, setDrawer] = useState(false);
  const [sidebarHidden, setSidebarHidden] = useState(false);
  const [compact, setCompact] = useState(() => matchMedia(compactQuery).matches);
  const [modal, setModal] = useState<Modal>();
  const close = useCallback(() => setModal(undefined), []);
  const [inspector, setInspector] = useState(false);
  const [focusKey, setFocusKey] = useState<string>();
  const [entry] = useState(
    () =>
      new WorkspaceEntry(workspace, window, (key) => {
        setDrawer(false);
        setModal(undefined);
        setFocusKey(key);
      }),
  );
  useLayoutEffect(() => {
    const capture = () => run(() => entry.capture());
    window.addEventListener("hashchange", capture);
    capture();
    return () => window.removeEventListener("hashchange", capture);
  }, [entry, run]);
  const theme = useSyncExternalStore(workspace.subscribe, () => workspace.selectedThemeID);
  const dark = useDarkAppearance();
  useEffect(() => {
    const query = matchMedia(compactQuery);
    const update = () => setCompact(query.matches);
    query.addEventListener("change", update);
    return () => query.removeEventListener("change", update);
  }, []);
  useEffect(() => {
    entry.saveSelection(snapshot);
  }, [snapshot, entry]);
  useLayoutEffect(() => {
    document.documentElement.dataset.theme = theme;
    browserVisuals.setTheme(visualTheme(dark));
  }, [theme, dark]);
  useEffect(() => {
    api<{ authenticated: boolean; loginRequired: boolean }>("/api/session")
      .then(async (result) => {
        if (!result.authenticated && result.loginRequired) {
          setSession("login");
          return;
        }
        if (!result.authenticated) await api("/api/session", { method: "POST", body: "{}" });
        setSession("ready");
        await entry.enterWorkspace();
      })
      .catch((error) => {
        setLoginError(error.message);
        setSession("login");
      });
    return () => {
      workspace.dispose();
      browserDiagrams.dispose();
    };
  }, [workspace, entry]);
  const conversation = workspace.selectedConversation;
  const currentAddress = conversation && addressKey(conversation.address);
  const reviewReply = useCallback(
    (reply: ReplyReview) => {
      if (currentAddress) setModal({ kind: "changes", reply, address: currentAddress });
    },
    [currentAddress],
  );
  useEffect(() => {
    if (modal?.kind === "changes" && modal.address && modal.address !== currentAddress) close();
  }, [currentAddress, modal, close]);
  const host = workspace.selectedHost;
  const composer = useRef<ComposerHandle>(null);
  useLayoutEffect(() => {
    if (!focusKey) return;
    if (focusKey === workspace.draftKey) composer.current?.focus();
    setFocusKey(undefined);
  }, [focusKey, workspace]);
  const transcript = useRef<TranscriptHandle>(null);
  const statusPills = useRef<StatusPillsHandle>(null);
  const reveal = snapshot.reveal;
  const revealsSelected =
    reveal !== undefined &&
    snapshot.selected !== undefined &&
    addressKey(reveal.address) === addressKey(snapshot.selected);
  useEffect(() => {
    if (!reveal) return;
    if (!revealsSelected) return workspace.clearReveal(reveal.id);
    const frame = requestAnimationFrame(() => {
      if (transcript.current?.revealItem(reveal.rowId) !== false) workspace.clearReveal(reveal.id);
    });
    return () => cancelAnimationFrame(frame);
  });
  const sidebarOpen = compact ? drawer : !sidebarHidden;
  useEffect(() => {
    const listener = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !document.querySelector("dialog[open], :popover-open")) setDrawer(false);
      if (
        session !== "ready" ||
        !isChatNavigationKey(event) ||
        modal ||
        (sidebarOpen && snapshot.search.active) ||
        document.querySelector("dialog[open], :popover-open")
      )
        return;
      event.preventDefault();
      const target = chatNavigationTarget(event.key, snapshot.selected, snapshot.sidebar.sections);
      if (target) {
        setDrawer(false);
        run(() => workspace.selectConversation(target));
      }
    };
    window.addEventListener("keydown", listener);
    return () => window.removeEventListener("keydown", listener);
  }, [
    modal,
    run,
    session,
    sidebarOpen,
    snapshot.search.active,
    snapshot.selected,
    snapshot.sidebar.sections,
    workspace,
  ]);
  const chatWindow = useMemo<ChatWindow>(
    () => ({
      sidebarOpen,
      inspectorOpen: inspector,
      composer,
      transcript,
      toggleSidebar: () => (compact ? setDrawer((value) => !value) : setSidebarHidden((value) => !value)),
      toggleInspector: () => setInspector((value) => !value),
      changesOpen: modal?.kind === "changes",
      statusPills,
      openChanges: () => setModal({ kind: "changes" }),
      toggleChanges: () =>
        setModal((current) => (current?.kind === "changes" ? undefined : { kind: "changes" })),
      chooseFolder: () => setModal({ kind: "directory" }),
      openSettings: () => setModal({ kind: "settings", tab: "chat" }),
      togglePalette: () =>
        setModal((current) => (current?.kind === "palette" ? undefined : { kind: "palette" })),
      renameChat: (rename) => setModal({ kind: "rename", rename }),
      focusSearch: () => {
        if (compact) setDrawer(true);
        else setSidebarHidden(false);
        requestAnimationFrame(() => {
          const field = document.getElementById("conversation-search");
          if (field instanceof HTMLInputElement) field.select();
        });
      },
    }),
    [compact, sidebarOpen, inspector, modal?.kind],
  );
  const actions = useChatWindowActions(chatWindow);
  const transcriptCovered = modal !== undefined || (compact && drawer);
  const seenKey = conversation?.status === "ready" ? addressKey(conversation.address) : undefined;
  const completedAt = conversation?.header.lastTurnCompletedAt;
  useEffect(() => {
    if (!seenKey || transcriptCovered || completedAt == null) return;
    const publish = () => {
      if (document.visibilityState === "visible") run(() => workspace.publishSeenCompletion());
    };
    publish();
    document.addEventListener("visibilitychange", publish);
    return () => document.removeEventListener("visibilitychange", publish);
  }, [workspace, run, seenKey, completedAt, transcriptCovered]);
  useCommandShortcuts(actions, snapshot.shortcutOverrides);
  if (session !== "ready")
    return (
      <UnlockScreen
        loading={session === "loading"}
        error={loginError}
        unlock={async (key) => {
          try {
            await api("/api/session", { method: "POST", body: JSON.stringify({ key }) });
            setSession("ready");
            await entry.enterWorkspace();
          } catch (error) {
            setLoginError(error instanceof Error ? error.message : "Unlock failed");
          }
        }}
      />
    );

  return (
    <MediaProvider
      hostId={snapshot.selectedHostId}
      scope={JSON.stringify([workspace.draftKey, workspace.selectedHost?.target.enrollment?.generation])}
    >
      <VoiceCallProvider>
        <div
          className={`app ${drawer ? "sidebar-open" : ""} ${!compact && sidebarHidden ? "sidebar-collapsed" : ""} ${inspector ? "inspector-open" : ""}`}
        >
          {drawer && (
            <button
              type="button"
              className="sidebar-scrim"
              aria-label="Close conversation drawer"
              onClick={() => setDrawer(false)}
            />
          )}
          <HistorySidebar
            hidden={compact ? !drawer : sidebarHidden}
            onNavigate={() => setDrawer(false)}
            openSettings={(tab) => setModal({ kind: "settings", tab })}
            renameChat={chatWindow.renameChat}
          />
          <main
            className="main"
            onDragOver={(event) => {
              if (!hasDroppedFiles(event.dataTransfer)) return;
              event.preventDefault();
              composer.current?.dropTarget(true);
            }}
            onDragLeave={(event) => {
              if (!event.currentTarget.contains(event.relatedTarget as Node | null))
                composer.current?.dropTarget(false);
            }}
            onDrop={(event) => {
              if (!hasDroppedFiles(event.dataTransfer)) return;
              event.preventDefault();
              composer.current?.drop(event.dataTransfer);
            }}
          >
            <ChatHeader host={host} compact={compact} actions={actions} />
            <DeploymentUpdate />
            {snapshot.alert && (
              <CompletionBanner
                key={snapshot.alert.id}
                alert={snapshot.alert}
                onOpen={() => setDrawer(false)}
              />
            )}
            {(snapshot.error || (host && isHostUnavailable(host))) && (
              <div className="banners">
                {snapshot.error && (
                  <div className="error-banner" role="alert">
                    <AlertCircle size={17} />
                    <span>{snapshot.error}</span>
                    <IconButton label="Dismiss error" onClick={() => workspace.clearError()}>
                      <X size={16} />
                    </IconButton>
                  </div>
                )}
                {host && <HostAvailabilityLines hosts={[host]} />}
              </div>
            )}
            {conversation ? (
              <DiagramThemeContext.Provider value={dark}>
                <Transcript ref={transcript} conversation={conversation} reviewReply={reviewReply} />
              </DiagramThemeContext.Provider>
            ) : (
              <EmptyConversation
                hasHost={Boolean(host)}
                setUpHost={() => setModal({ kind: "settings", tab: "hosts" })}
              />
            )}
            {conversation?.status === "ready" && (
              <ConversationStatusPills
                ref={statusPills}
                key={addressKey(conversation.address)}
                conversation={conversation}
                visible={!transcriptCovered}
                onReviewChanges={chatWindow.openChanges}
                onOpenVisual={(title) => transcript.current?.openVisual(title)}
              />
            )}
            <VoiceCallBar />
            {conversation && !acceptsDirectInput(conversation.header) ? (
              <SubagentControls conversation={conversation} />
            ) : (
              <Composer ref={composer} conversation={conversation} />
            )}
          </main>
          {inspector && <Inspector conversation={conversation} close={() => setInspector(false)} />}
          {modal?.kind === "settings" && <SettingsDialog initialTab={modal.tab} close={close} />}
          {modal?.kind === "palette" && <CommandPalette actions={actions} close={close} />}
          {modal?.kind === "directory" && <DirectoryPicker close={close} />}
          {modal?.kind === "changes" &&
            conversation &&
            (!modal.address || modal.address === addressKey(conversation.address)) && (
              <ChangesReview
                reply={modal.reply}
                key={JSON.stringify([addressKey(conversation.address), modal.reply?.turnId])}
                conversation={conversation}
                close={close}
              />
            )}
          {modal?.kind === "rename" && <ChatRenameDialog rename={modal.rename} close={close} />}
          <VoicePanel />
        </div>
      </VoiceCallProvider>
    </MediaProvider>
  );
}
