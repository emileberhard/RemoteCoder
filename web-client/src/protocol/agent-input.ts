import { array, identifier, object, string } from "./boundary";

type Result =
  | { state: "available"; text: string; truncated: boolean }
  | { state: "expired" }
  | { state: "unavailable"; reason: string };
export type AgentInput = { sender: { hostId: string; threadId: string } } & (
  | { kind: "message" | "notice"; body: string }
  | {
      kind: "completion";
      outcome: "completed" | "failed" | "stopped";
      reason?: string;
      effects?: "notStarted" | "mayHaveRun";
      result: Result;
    }
);
export type ProjectedInput =
  | { kind: "agent"; agent: AgentInput }
  | {
      kind: "automation";
      runs: { name: string; runId: string; summary: string; task: string; event: string }[];
    }
  | { kind: "xml"; root: string; preview: string; fields: { label: string; text: string }[] };

export function projectedInput(value: unknown) {
  const projection = object(value);
  switch (projection.kind) {
    case "agent":
      agentInput(projection.agent);
      break;
    case "automation": {
      const runs = array(projection.runs, 32);
      if (!runs.length) throw new Error("Missing automation runs");
      for (const value of runs) {
        const run = object(value);
        for (const key of ["name", "runId", "summary", "task", "event"]) string(run[key]);
      }
      break;
    }
    case "xml": {
      string(projection.root);
      string(projection.preview);
      const fields = array(projection.fields, 24);
      if (!fields.length) throw new Error("Missing XML fields");
      for (const field of fields) {
        string(object(field).label);
        string(object(field).text);
      }
      break;
    }
    default:
      throw new Error("Unknown input presentation");
  }
}

function agentInput(value: unknown) {
  const input = object(value);
  const sender = object(input.sender);
  identifier(sender.hostId);
  identifier(sender.threadId);
  if (input.kind === "message" || input.kind === "notice") string(input.body);
  else if (input.kind === "completion") {
    if (input.outcome === "failed") string(input.reason);
    else if (input.outcome === "stopped") {
      if (input.effects !== "mayHaveRun" && input.effects !== "notStarted")
        throw new Error("Missing stop effects");
    } else if (input.outcome !== "completed") throw new Error("Unknown agent outcome");
    const result = object(input.result);
    if (result.state === "available") {
      string(result.text);
      if (typeof result.truncated !== "boolean") throw new Error("Missing agent result preview status");
    } else if (result.state === "unavailable") string(result.reason);
    else if (result.state !== "expired") throw new Error("Unknown agent result state");
  } else throw new Error("Unknown agent input");
}

export function agentText(input: AgentInput) {
  if (input.kind !== "completion") return input.body;
  switch (input.result.state) {
    case "available":
      return input.result.text;
    case "unavailable":
      return input.result.reason;
    case "expired":
      return "Result expired";
  }
}
