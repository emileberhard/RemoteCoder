import type { Item } from "../../../protocol/boundary";

export type TimelineDetail = Readonly<{ label: string; value: string }>;
export type TimelineEvent = Readonly<{
  title: string;
  subtitle?: string;
  failed: boolean;
  running: boolean;
  agentThreadId?: string;
  details: readonly TimelineDetail[];
}>;

const agentActivityTitles: Record<string, string> = {
  started: "Started agent",
  interacted: "Messaged agent",
  interrupted: "Interrupted agent",
  completed: "Agent finished",
};
const collabTitles: Record<string, string> = {
  spawnAgent: "Spawned agent",
  sendInput: "Messaged agent",
  sendMessage: "Messaged agent",
  followupTask: "Gave agent a follow-up",
  resumeAgent: "Resumed agent",
  interruptAgent: "Interrupted agent",
  closeAgent: "Closed agent",
  listAgents: "Listed agents",
};

export function clamp(value: string, limit: number) {
  const characters = [...value];
  return characters.length > limit ? `${characters.slice(0, limit).join("")}…` : value;
}

const basename = (path: string) => path.split("/").filter(Boolean).at(-1) ?? path;

export function editTitle(item: Extract<Item, { type: "fileChange" }>) {
  const file = item.changes.length === 1 ? item.changes[0] : undefined;
  const name = file ? basename(file.path) : item.changes.length ? `${item.changes.length} files` : "files";
  if (item.status === "failed") return `Couldn’t edit ${name}`;
  if (item.status === "declined") return `Edit declined · ${name}`;
  const active = item.status === "inProgress";
  if (file?.kind?.type === "add") return (active ? "Creating " : "Created ") + name;
  if (file?.kind?.type === "delete") return (active ? "Deleting " : "Deleted ") + name;
  return (active ? "Editing " : "Edited ") + name;
}
export function timelineEvent(item: Item): TimelineEvent | undefined {
  switch (item.type) {
    case "hookPrompt": {
      const text = item.fragments
        .map((fragment) => fragment.text)
        .join("\n\n")
        .trim();
      if (!text) return;
      return event("Hook prompt", clamp(text, 140), false, false, [{ label: "prompt", value: text }]);
    }
    case "commandExecution": {
      const running = item.status === "inProgress";
      const command = item.command.trim() || "command";
      return event(
        "Ran command",
        !running && item.exitCode != null
          ? `${clamp(command, 120)} (exit ${item.exitCode})`
          : clamp(command, 120),
        !running && (item.status !== "completed" || (item.exitCode != null && item.exitCode !== 0)),
        running,
      );
    }
    case "fileChange":
      return event(
        editTitle(item),
        item.changes.length === 1
          ? item.changes[0]?.path
          : item.changes.length
            ? clamp(item.changes.map((change) => basename(change.path)).join(", "), 200)
            : undefined,
        item.status === "failed" || item.status === "declined",
        item.status === "inProgress",
      );
    case "mcpToolCall":
      return event(
        "Tool call",
        `${item.server}: ${item.tool}`,
        item.status === "failed" || item.error != null,
        item.status === "inProgress",
      );
    case "dynamicToolCall":
      return event(
        "Tool call",
        item.namespace ? `${item.namespace}: ${item.tool}` : item.tool,
        item.status === "failed" || item.success === false,
        item.status === "inProgress",
      );
    case "subAgentActivity":
      return {
        ...event(agentActivityTitles[item.kind] ?? "Agent", basename(item.agentPath), false, false),
        agentThreadId: item.agentThreadId,
      };
    case "collabAgentToolCall": {
      const running = item.status === "inProgress";
      const failed = item.status === "failed";
      const title =
        item.tool === "wait"
          ? running
            ? "Waiting for agents"
            : "Waited for agents"
          : collabTitles[item.tool];
      const receivers = item.receiverThreadIds;
      const only = receivers.length === 1 ? receivers[0] : undefined;
      return {
        ...event(
          failed ? `${title ?? item.tool} failed` : (title ?? item.tool),
          item.prompt
            ? clamp(item.prompt, 2400)
            : receivers.length > 1
              ? `${receivers.length} agents`
              : undefined,
          failed,
          running,
        ),
        ...(only ? { agentThreadId: only } : {}),
      };
    }
    case "webSearch": {
      const action = item.action as (Record<string, unknown> & { type?: string }) | null;
      const failed = action?.status === "failed";
      const details: TimelineDetail[] = [];
      if (action) details.push({ label: "action", value: searchAction(action) });
      if (typeof action?.output === "string") details.push({ label: "output", value: action.output });
      return event(
        failed ? "Web search failed" : "Web search",
        clamp(item.query, 140),
        failed,
        false,
        details,
      );
    }
    case "enteredReviewMode":
    case "exitedReviewMode":
      return event(
        item.type === "enteredReviewMode" ? "Entered review mode" : "Exited review mode",
        clamp(item.review, 140),
        false,
        false,
        [{ label: "review", value: item.review }],
      );
    default:
      return;
  }
}

function event(
  title: string,
  subtitle: string | undefined,
  failed: boolean,
  running: boolean,
  details: readonly TimelineDetail[] = [],
): TimelineEvent {
  return { title, ...(subtitle ? { subtitle } : {}), failed, running, details };
}

function searchAction(action: Record<string, unknown>) {
  const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
  switch (action.type) {
    case "search": {
      const queries = Array.isArray(action.queries) ? action.queries.filter((query) => text(query)) : [];
      return `Searched ${queries.length ? queries.join(", ") : (text(action.query) ?? "the web")}`;
    }
    case "openPage":
      return `Opened ${text(action.url) ?? "a page"}`;
    case "findInPage":
      return `Found “${text(action.pattern) ?? ""}” in ${text(action.url) ?? "a page"}`;
    default:
      return "Other";
  }
}

export function formatDuration(milliseconds: number) {
  if (milliseconds < 1000) return `${Math.round(milliseconds)} ms`;
  const seconds = Math.round(milliseconds / 1000);
  const minutes = Math.floor(seconds / 60);
  return minutes ? `${minutes}m ${seconds % 60}s` : `${seconds}s`;
}
