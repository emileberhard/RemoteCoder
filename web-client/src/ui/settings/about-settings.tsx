import { Copy, FileArchive } from "lucide-react";
import { useEffect, useState } from "react";
import { webBuild } from "../../gateway";
import type { HostState } from "../../workspace/host-services";
import { Menu, MenuItem } from "../design-system/menu";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";

const gatewayText = (state: HostState) =>
  state.version.status === "ready"
    ? [state.version.value.version, state.version.value.commit?.slice(0, 7)].filter(Boolean).join(" · ")
    : state.version.status === "failed"
      ? "Unavailable"
      : "Loading…";

function VersionRow({ title, value, copy }: { title: string; value: string; copy?: string | null }) {
  const run = useRun();
  return (
    <div className="about-row">
      <span>{title}</span>
      <small className="subtle">{value}</small>
      {copy && (
        <Menu label={`Options for ${title}`} icon={<Copy size={14} />}>
          <MenuItem icon={<Copy size={15} />} onSelect={() => run(() => navigator.clipboard.writeText(copy))}>
            Copy Commit
          </MenuItem>
        </Menu>
      )}
    </div>
  );
}

export function AboutSettings() {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts, error } = useSnapshot();
  const [bridge, setBridge] = useState<string | null>();
  useEffect(() => run(() => workspace.refreshVersions()), [workspace, run]);
  useEffect(() => {
    const controller = new AbortController();
    fetch("/api/session", { cache: "no-store", signal: controller.signal })
      .then((response) => setBridge(response.headers.get("X-RemoteCoder-Web-Build")))
      .catch(() => !controller.signal.aborted && setBridge(null));
    return () => controller.abort();
  }, []);
  const exportLogs = () => {
    const report = {
      exportedAt: new Date().toISOString(),
      userAgent: navigator.userAgent,
      webBuild: webBuild ?? null,
      bridgeBuild: bridge ?? null,
      lastError: error ?? null,
      hosts: hosts.map((state) => ({
        id: state.host.id,
        name: state.host.name,
        status: state.status,
        error: state.error ?? null,
        history: state.history,
        historyErrors: state.historyErrors,
        gateway: state.version.status === "ready" ? state.version.value : { status: state.version.status },
      })),
    };
    const url = URL.createObjectURL(
      new Blob([JSON.stringify(report, null, 2)], { type: "application/json" }),
    );
    const link = document.createElement("a");
    link.href = url;
    link.download = `remotecoder-web-${new Date().toISOString().replaceAll(":", "-")}.json`;
    link.click();
    URL.revokeObjectURL(url);
  };
  return (
    <>
      <section className="settings-section">
        <h3>Versions</h3>
        <div className="model-toggles">
          <VersionRow title="Web" value={webBuild ?? "Unknown"} copy={webBuild} />
          <VersionRow
            title="Served by Bridge"
            value={bridge === undefined ? "Loading…" : (bridge ?? "Unknown")}
            copy={bridge}
          />
          {hosts.map((state) => (
            <VersionRow
              key={state.host.id}
              title={state.host.name}
              value={gatewayText(state)}
              copy={state.version.status === "ready" ? state.version.value.commit : undefined}
            />
          ))}
        </div>
      </section>
      <section className="settings-section">
        <button type="button" className="secondary" onClick={exportLogs}>
          <FileArchive size={15} />
          Export Logs
        </button>
      </section>
    </>
  );
}
