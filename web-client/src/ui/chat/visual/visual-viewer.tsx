import { Crosshair, Download, Maximize2, Wrench, X } from "lucide-react";
import { createContext, useContext, useEffect, useRef, useState } from "react";
import { webBuild } from "../../../gateway";
import { browserVisuals, type VisualPointState, type VisualScroll } from "../../../platform/visuals";
import { type Address, addressKey } from "../../../protocol/boundary";
import { pinnedVisual, unpinnedVisual, type VisualPin } from "../../../workspace/visual-context";
import type { VisualIdentity } from "../../../workspace/visual-pages";
import type { Workspace } from "../../../workspace/workspace";
import { Dialog } from "../../design-system/dialog";
import { saveURL } from "../../files/download";
import { useRun, useSnapshot, useWorkspace } from "../../workspace-context";
import type { VisualCatalogEntry } from "./visual-list";

export type VisualSelection = "latest" | string;
export type OpenVisual = (title: string, selection?: VisualSelection) => void;

export const VisualViewerContext = createContext<OpenVisual | undefined>(undefined);
export const useOpenVisual = () => useContext(VisualViewerContext);

export const visualURL = (hostId: string, digest: string) =>
  `/api/hosts/${encodeURIComponent(hostId)}/visuals/${digest}${webBuild ? `?v=${encodeURIComponent(webBuild)}` : ""}`;

export function exportVisual(hostId: string, title: string, digest: string) {
  const url = new URL(browserVisuals.exportURL(visualURL(hostId, digest)), location.href);
  url.searchParams.set("filename", title);
  saveURL(url.href, `${title}.html`);
}

function useVisualErrors(address: Address, title: string) {
  const workspace = useWorkspace();
  const [errors, setErrors] = useState<readonly string[]>([]);
  const [supported, setSupported] = useState(false);
  const hostId = address.hostId;
  const conversation = addressKey(address);
  const latestAddress = useRef(address);
  latestAddress.current = address;
  useEffect(() => {
    if (!conversation) return;
    return workspace.watchVisualErrors(latestAddress.current, title, setErrors);
  }, [workspace, conversation, title]);
  useEffect(() => {
    let current = true;
    workspace.storesVisualState(hostId).then((value) => current && setSupported(value === true));
    return () => {
      current = false;
    };
  }, [workspace, hostId]);
  return { supported, errors: supported ? errors : [] };
}

export async function askToFix(workspace: Workspace, visual: VisualIdentity) {
  const page = workspace.openVisualPage(visual, () => undefined);
  try {
    await page.fix();
  } finally {
    page.dispose();
  }
}

export function VisualCaption({
  address,
  title,
  digest,
  selection,
  earlier,
}: {
  address: Address;
  title: string;
  digest: string;
  selection: VisualSelection;
  earlier: boolean;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const open = useOpenVisual();
  const { errors } = useVisualErrors(address, title);
  return (
    <div className="visual-caption">
      <button
        type="button"
        className="visual-caption-title"
        disabled={!open}
        onClick={() => open?.(title, selection)}
      >
        <span>{earlier ? `${title} · earlier version` : title}</span>
        <Maximize2 size={13} aria-hidden="true" />
      </button>
      {errors.length > 0 && !earlier && (
        <button
          type="button"
          className="visual-caption-fix"
          title={errors.join("\n")}
          onClick={() => run(() => askToFix(workspace, { address, title, digest, viewing: false }))}
        >
          <Wrench size={13} aria-hidden="true" />
          Ask to fix
        </button>
      )}
    </div>
  );
}

function versionLabel(versions: readonly string[], digest: string, complete: boolean) {
  const index = versions.indexOf(digest);
  if (complete) return `Version ${index + 1}`;
  const back = versions.length - 1 - index;
  return back ? `${back} earlier` : "Newest loaded";
}

export function VisualViewer({
  address,
  entry,
  complete,
  selection,
  select,
  close,
}: {
  address: Address;
  entry: VisualCatalogEntry;
  complete: boolean;
  selection: VisualSelection;
  select(selection: VisualSelection): void;
  close(): void;
}) {
  const workspace = useWorkspace();
  const run = useRun();
  const stage = useRef<HTMLDivElement>(null);
  const frames = useRef<ReturnType<typeof browserVisuals.present>>(undefined);
  const pointState = useRef<VisualPointState>({ point: false, pins: [] });
  const [point, setPoint] = useState(false);
  const [held, setHeld] = useState<string>();
  const scroll = useRef<VisualScroll>(undefined);
  const title = entry.title;
  const chosen = selection === "latest" ? held : selection;
  const digest = chosen && entry.versions.includes(chosen) ? chosen : entry.latestDigest;
  const { errors, supported } = useVisualErrors(address, title);
  useSnapshot();
  const allPins = workspace.draft.visualPins ?? [];
  const pins = allPins.filter((pin) => pin.title === title);
  const shownPins = pins.filter((pin) => pin.version === digest);
  const gate = useRef({ point, digest });
  gate.current = { point: point && supported, digest };
  const conversation = addressKey(address);
  const latestAddress = useRef(address);
  latestAddress.current = address;
  useEffect(() => {
    const block = stage.current;
    if (!block || !conversation) return;
    const address = latestAddress.current;
    let mounted: ReturnType<typeof browserVisuals.present> | undefined;
    const allowed = () => gate.current.point && gate.current.digest === digest;
    const page = workspace.openVisualPage({ address, title, digest, viewing: true }, (json) =>
      mounted?.deliverState(json),
    );
    const updatePins = (change: (pins: readonly VisualPin[]) => VisualPin[]) =>
      workspace.updateDraft({ visualPins: change(workspace.draft.visualPins ?? []) });
    mounted = browserVisuals.present(
      block,
      visualURL(address.hostId, digest),
      title,
      {
        ...page,
        place: ({ x, y, typing }) => {
          scroll.current = { x, y };
          setHeld(typing ? digest : undefined);
        },
        pin: (label, selector) => {
          if (!allowed()) throw new Error("Unauthorized visual message.");
          try {
            updatePins((pins) => pinnedVisual(pins, { title, version: digest, label, selector }));
          } catch (error) {
            workspace.report(error);
            throw error;
          }
        },
        unpin: (selector) => {
          if (!allowed()) throw new Error("Unauthorized visual message.");
          updatePins((pins) => unpinnedVisual(pins, title, selector));
        },
      },
      scroll.current,
    );
    mounted.point(pointState.current);
    frames.current = mounted;
    return () => {
      frames.current = undefined;
      mounted?.dispose();
      page.dispose();
      setHeld(undefined);
    };
  }, [workspace, conversation, title, digest]);
  const pointing = point && supported;
  const pointKey = JSON.stringify([pointing, shownPins.map((pin) => pin.selector)]);
  useEffect(() => {
    const [enabled, selectors] = JSON.parse(pointKey) as [boolean, string[]];
    const state: VisualPointState = {
      point: enabled,
      pins: enabled ? selectors.map((selector, index) => ({ n: index + 1, selector })) : [],
    };
    pointState.current = state;
    frames.current?.point(state);
  }, [pointKey]);
  const pinnedEarlier = pins.length > 0 && pins[0]?.version !== entry.latestDigest;
  const showsVersions = entry.versions.length > 1 || pinnedEarlier;
  return (
    <Dialog
      title={title}
      close={close}
      wide
      footerActions={
        <div className="visual-viewer-controls">
          {showsVersions && (
            <select
              aria-label="Version"
              value={selection === "latest" ? "latest" : digest}
              onChange={(event) => select(event.target.value)}
            >
              <option value="latest">Latest</option>
              {[...entry.versions].reverse().map((version) => (
                <option key={version} value={version}>
                  {versionLabel(entry.versions, version, complete)}
                  {pins[0]?.version === version ? " · pinned" : ""}
                </option>
              ))}
            </select>
          )}
          {supported && (
            <button
              type="button"
              aria-pressed={point}
              className={point ? "selected" : ""}
              onClick={() => setPoint((value) => !value)}
            >
              <Crosshair size={15} aria-hidden="true" />
              Point
            </button>
          )}
          {errors.length > 0 && (
            <button
              type="button"
              title={errors.join("\n")}
              onClick={() => run(() => askToFix(workspace, { address, title, digest, viewing: true }))}
            >
              <Wrench size={15} aria-hidden="true" />
              Ask to fix
            </button>
          )}
          <button type="button" onClick={() => exportVisual(address.hostId, title, digest)}>
            <Download size={15} aria-hidden="true" />
            Export HTML
          </button>
        </div>
      }
    >
      <div className="visual-viewer">
        <div ref={stage} className={`visual-viewer-stage ${pointing ? "pointing" : ""}`} />
        {pins.length > 0 && (
          <div className="visual-viewer-pins">
            {pins.map((pin, index) => (
              <span className="visual-pin" key={pin.selector}>
                <span className="visual-pin-number">{index + 1}</span>
                <span className="visual-pin-label">{pin.label}</span>
                <button
                  type="button"
                  aria-label={`Remove pin ${index + 1}`}
                  onClick={() =>
                    workspace.updateDraft({
                      visualPins: unpinnedVisual(workspace.draft.visualPins ?? [], title, pin.selector),
                    })
                  }
                >
                  <X size={12} />
                </button>
              </span>
            ))}
          </div>
        )}
      </div>
    </Dialog>
  );
}

export const pinCount = (count: number) => (count === 1 ? "1 pin" : `${count} pins`);

export function VisualPinChips() {
  const workspace = useWorkspace();
  const open = useOpenVisual();
  useSnapshot();
  const pins = workspace.draft.visualPins ?? [];
  const titles = [...new Set(pins.map((pin) => pin.title))];
  if (!titles.length) return null;
  return (
    <div className="visual-pin-chips">
      {titles.map((title) => {
        const own = pins.filter((pin) => pin.title === title);
        return (
          <span className="attachment-link visual-pin-chip" key={title}>
            {open ? (
              <button type="button" onClick={() => open(title, own[0]?.version)}>
                {title} · {pinCount(own.length)}
              </button>
            ) : (
              <span>
                {title} · {pinCount(own.length)}
              </span>
            )}
            <button
              type="button"
              aria-label={`Remove pins on ${title}`}
              onClick={() =>
                workspace.updateDraft({ visualPins: unpinnedVisual(workspace.draft.visualPins ?? [], title) })
              }
            >
              <X size={12} />
            </button>
          </span>
        );
      })}
    </div>
  );
}
