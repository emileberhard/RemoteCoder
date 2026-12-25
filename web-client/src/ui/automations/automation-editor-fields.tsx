import { useEffect, useRef, useState } from "react";
import { providerNames } from "../../protocol/agent-provider";
import type { SwitchHeader } from "../../protocol/conversation-switching";
import type { ModelChoice } from "../../workspace/host-services";
import type { AutomationChat } from "../../workspace/linked-automations";

type Definition = Record<string, unknown>;
type Change = (definition: Definition) => void;
export type AutomationExecution = Readonly<{
  hostnames: readonly string[];
  available(name: string): boolean;
  models(name: string, provider: string): readonly ModelChoice[];
  conversation(name: string, threadId: string): (() => void) | undefined;
  resolveChat(name: string, threadId: string): Promise<SwitchHeader>;
  cachedChat(name: string, threadId: string): SwitchHeader | undefined;
  record(rules: readonly { id: string; chat?: AutomationChat }[]): void;
}>;

export const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
const text = (value: unknown) =>
  typeof value === "string" ? value : typeof value === "number" ? String(value) : "";
const triggerKinds = ["at", "every", "cron", "event", "imessage"] as const;
const triggerTitles: Record<(typeof triggerKinds)[number], string> = {
  at: "Once",
  every: "Interval",
  cron: "Cron",
  event: "Event",
  imessage: "Messages",
};
const triggerLabels: Record<(typeof triggerKinds)[number], string> = {
  at: "Date and time",
  every: "Interval (for example 30m)",
  cron: "Five-field cron expression",
  event: "Event type",
  imessage: "Messages conversation ID or name",
};
const timezone = () => Intl.DateTimeFormat().resolvedOptions().timeZone;
export const triggerList = (definition: Definition) =>
  (Array.isArray(definition.when) ? definition.when : definition.when == null ? [] : [definition.when]).map(
    record,
  );
export function triggerKind(trigger: Record<string, unknown>) {
  return triggerKinds.find((kind) => trigger[kind] != null) ?? "every";
}
export function withTriggerKind(trigger: Record<string, unknown>, kind: (typeof triggerKinds)[number]) {
  const next = { ...trigger };
  for (const key of triggerKinds) delete next[key];
  if (kind !== "event") delete next.source;
  if (kind !== "event" && kind !== "imessage") delete next.match;
  next[kind] = kind === "every" ? "1h" : "";
  return next;
}
export function chooseAction(
  definition: Definition,
  kind: "agent" | "command",
  hostname: string,
): Definition {
  const run = { ...record(definition.run) };
  if (kind === "command") {
    delete run.agent;
    run.command = [""];
  } else {
    delete run.command;
    delete run.finding_exit_codes;
    run.agent = {
      provider: "codex",
      prompt: "",
      gateway_host: hostname,
      session: "fresh",
      access: "full-access",
      if_active: "queue",
    };
  }
  return { ...definition, run };
}
const set = (definition: Definition, key: string, value: unknown) => {
  const next = { ...definition };
  if (value === undefined) delete next[key];
  else next[key] = value;
  return next;
};

export function chooseChat(agent: Definition, threadId: string): Definition {
  const { follow_chat: _reference, model: _model, effort: _effort, session_id: _thread, ...rest } = agent;
  return threadId ? { ...rest, session_id: threadId } : rest;
}

function StringList({
  values,
  change,
  first,
  rest,
  noun,
}: {
  values: readonly unknown[];
  change(values: string[]): void;
  first: string;
  rest: string;
  noun: string;
}) {
  const strings = values.map(text);
  return (
    <div className="automation-list">
      {strings.map((value, index) => (
        <input
          key={index}
          aria-label={index === 0 ? first : `${rest} ${index}`}
          placeholder={index === 0 ? first : `${rest} ${index}`}
          value={value}
          maxLength={4096}
          onChange={(event) =>
            change(strings.map((entry, at) => (at === index ? event.target.value : entry)))
          }
        />
      ))}
      <div className="panel-actions">
        <button type="button" disabled={strings.length >= 64} onClick={() => change([...strings, ""])}>
          Add {noun}
        </button>
        {strings.length > 0 && (
          <button type="button" onClick={() => change(strings.slice(0, -1))}>
            Remove last {noun}
          </button>
        )}
      </div>
    </div>
  );
}

function MatchConditions({
  values,
  change,
}: {
  values: Record<string, unknown>;
  change(values: Record<string, unknown>): void;
}) {
  const [path, setPath] = useState("/data/");
  const [error, setError] = useState<string>();
  const kind = (value: unknown) =>
    value === null || value === undefined
      ? "null"
      : typeof value === "object"
        ? "structured"
        : (typeof value as "string" | "number" | "boolean");
  return (
    <details>
      <summary>Match conditions</summary>
      {Object.keys(values)
        .sort()
        .map((key) => {
          const value = values[key];
          const type = kind(value);
          return (
            <div key={key} className="automation-match">
              <strong>{key}</strong>
              <select
                aria-label={`Value type for ${key}`}
                value={type}
                onChange={(event) =>
                  change({
                    ...values,
                    [key]: { string: "", number: 0, boolean: false, null: null }[event.target.value] ?? value,
                  })
                }
              >
                <option value="string">Text</option>
                <option value="number">Number</option>
                <option value="boolean">Boolean</option>
                <option value="null">Null</option>
                {type === "structured" && <option value="structured">Structured (saved)</option>}
              </select>
              {type === "string" && (
                <input
                  aria-label={`Value for ${key}`}
                  value={text(value)}
                  onChange={(event) => change({ ...values, [key]: event.target.value })}
                />
              )}
              {type === "number" && (
                <input
                  type="number"
                  aria-label={`Value for ${key}`}
                  value={text(value)}
                  onChange={(event) => change({ ...values, [key]: Number(event.target.value) })}
                />
              )}
              {type === "boolean" && (
                <label className="panel-checkbox">
                  <input
                    type="checkbox"
                    checked={value === true}
                    onChange={(event) => change({ ...values, [key]: event.target.checked })}
                  />
                  Value
                </label>
              )}
              {type === "structured" && (
                <p className="panel-muted">Edit this structured value in the full definition.</p>
              )}
              <button
                type="button"
                onClick={() => {
                  const next = { ...values };
                  delete next[key];
                  change(next);
                }}
              >
                Remove condition
              </button>
            </div>
          );
        })}
      <div className="panel-actions">
        <input
          aria-label="New JSON Pointer path"
          value={path}
          maxLength={512}
          onChange={(event) => setPath(event.target.value)}
        />
        <button
          type="button"
          disabled={Object.keys(values).length >= 50}
          onClick={() => {
            if (!path.startsWith("/") || path.length < 2 || path in values) {
              setError("Use a unique JSON Pointer path starting with / (for example /data/conversation_id).");
              return;
            }
            change({ ...values, [path]: "" });
            setPath("/data/");
            setError(undefined);
          }}
        >
          Add condition
        </button>
      </div>
      {error && <p className="panel-muted">{error}</p>}
    </details>
  );
}

export function TriggerFields({ definition, change }: { definition: Definition; change: Change }) {
  const triggers = triggerList(definition);
  const write = (next: Record<string, unknown>[]) =>
    change({ ...definition, when: next.length === 1 && !Array.isArray(definition.when) ? next[0] : next });
  const update = (index: number, trigger: Record<string, unknown>) =>
    write(triggers.map((entry, at) => (at === index ? trigger : entry)));
  return (
    <>
      {triggers.map((trigger, index) => {
        const kind = triggerKind(trigger);
        const numeric = kind === "imessage" && typeof trigger.imessage === "number";
        return (
          <fieldset key={index} className="panel-fields automation-group">
            <legend>Trigger {index + 1}</legend>
            <label>
              Type
              <select
                value={kind}
                onChange={(event) =>
                  update(index, withTriggerKind(trigger, event.target.value as (typeof triggerKinds)[number]))
                }
              >
                {triggerKinds.map((entry) => (
                  <option key={entry} value={entry}>
                    {triggerTitles[entry]}
                  </option>
                ))}
              </select>
            </label>
            {kind === "imessage" && (
              <label>
                Conversation reference
                <select
                  value={numeric ? "number" : "name"}
                  onChange={(event) =>
                    update(index, {
                      ...trigger,
                      imessage:
                        event.target.value === "number"
                          ? Number.parseInt(text(trigger.imessage), 10) || 0
                          : text(trigger.imessage),
                    })
                  }
                >
                  <option value="name">Conversation ID or name</option>
                  <option value="number">Local numeric chat ID</option>
                </select>
              </label>
            )}
            <label>
              {numeric ? "Chat ID" : triggerLabels[kind]}
              <input
                type={numeric ? "number" : "text"}
                value={text(trigger[kind])}
                required
                maxLength={1024}
                onChange={(event) =>
                  update(index, {
                    ...trigger,
                    [kind]: numeric ? Number.parseInt(event.target.value, 10) || 0 : event.target.value,
                  })
                }
              />
            </label>
            <label>
              Timezone
              <input
                value={text(trigger.timezone)}
                maxLength={128}
                onChange={(event) => update(index, { ...trigger, timezone: event.target.value })}
              />
            </label>
            {kind === "event" && (
              <label>
                Source (optional)
                <input
                  value={text(trigger.source)}
                  maxLength={2048}
                  onChange={(event) => update(index, set(trigger, "source", event.target.value || undefined))}
                />
              </label>
            )}
            {(kind === "event" || kind === "imessage") && (
              <MatchConditions
                values={record(trigger.match)}
                change={(match) => update(index, { ...trigger, match })}
              />
            )}
            {kind === "at" && (
              <p className="panel-muted">
                Use an ISO date with an explicit offset when a clock change makes local time ambiguous.
              </p>
            )}
            {triggers.length > 1 && (
              <button type="button" onClick={() => write(triggers.filter((_, at) => at !== index))}>
                Remove trigger
              </button>
            )}
          </fieldset>
        );
      })}
      <button
        type="button"
        disabled={triggers.length >= 20}
        onClick={() => write([...triggers, { every: "1h", timezone: timezone() }])}
      >
        Add trigger
      </button>
    </>
  );
}

function FollowedChatModel({
  execution,
  host,
  threadId,
}: {
  execution: AutomationExecution;
  host: string;
  threadId: string;
}) {
  const [read, setRead] = useState<{ key: string; header?: SwitchHeader; failed: boolean }>();
  const key = `${host}\u0000${threadId}`;
  const reader = useRef(execution);
  reader.current = execution;
  useEffect(() => {
    let current = true;
    if (!threadId) {
      setRead({ key, failed: true });
      return;
    }
    reader.current.resolveChat(host, threadId).then(
      (header) => current && setRead({ key, header, failed: false }),
      () => current && setRead({ key, failed: true }),
    );
    return () => {
      current = false;
    };
  }, [key, host, threadId]);
  const settled = read?.key === key ? read : undefined;
  const shown = settled?.header ?? (threadId ? execution.cachedChat(host, threadId) : undefined);
  const open = threadId ? execution.conversation(host, threadId) : undefined;
  return (
    <>
      <label>
        Model
        <output>
          {shown
            ? `${providerNames[shown.selection.provider]} · ${shown.selection.model}${settled?.failed ? " (last known)" : ""}`
            : settled?.failed
              ? "Follows the chat · unavailable"
              : "Follows the chat"}
        </output>
      </label>
      {open && (
        <button type="button" onClick={open}>
          Open chat
        </button>
      )}
    </>
  );
}

export function ActionFields({
  definition,
  change,
  execution,
}: {
  definition: Definition;
  change: Change;
  execution: AutomationExecution;
}) {
  const run = record(definition.run);
  const agent = run.agent == null ? undefined : record(run.agent);
  const agentField = (key: string, value: unknown) =>
    change({ ...definition, run: { ...run, agent: set(agent ?? {}, key, value) } });
  const host = text(agent?.gateway_host);
  const followsChat = text(agent?.session_id) !== "";
  const provider = text(agent?.provider) || "codex";
  const models = execution.models(host, provider);
  const model = models.find((entry) => entry.id === agent?.model);
  const hosts = [...new Set([...execution.hostnames, "auto", host].filter(Boolean))].sort();
  const efforts = model?.efforts ?? [];
  const select = (label: string, key: string, options: readonly (readonly [string, string])[]) => (
    <label>
      {label}
      <select value={text(agent?.[key])} onChange={(event) => agentField(key, event.target.value)}>
        {options.map(([value, title]) => (
          <option key={value} value={value}>
            {title}
          </option>
        ))}
        {!options.some(([value]) => value === text(agent?.[key])) && (
          <option value={text(agent?.[key])}>{text(agent?.[key]) || "Not set"}</option>
        )}
      </select>
    </label>
  );
  return (
    <fieldset className="panel-fields automation-group">
      <legend>Action</legend>
      <label>
        Run
        <select
          value={agent ? "agent" : "command"}
          onChange={(event) =>
            change(
              chooseAction(
                definition,
                event.target.value as "agent" | "command",
                execution.hostnames[0] ?? "auto",
              ),
            )
          }
        >
          <option value="agent">Agent</option>
          <option value="command">Command</option>
        </select>
      </label>
      {agent ? (
        <>
          {!followsChat && (
            <label>
              Provider
              <select
                value={provider}
                onChange={(event) =>
                  change({
                    ...definition,
                    run: {
                      ...run,
                      agent: set({ ...agent, provider: event.target.value }, "account", undefined),
                    },
                  })
                }
              >
                <option value="codex">Codex</option>
                <option value="claude">Claude</option>
                {execution.models(host, "antigravity").length > 0 ? (
                  <option value="antigravity">Gemini</option>
                ) : provider === "antigravity" ? (
                  <option value="antigravity">Gemini (saved, unavailable)</option>
                ) : (
                  !["codex", "claude"].includes(provider) && <option value={provider}>{provider}</option>
                )}
              </select>
            </label>
          )}
          <label>
            Execution host
            <select value={host} onChange={(event) => agentField("gateway_host", event.target.value)}>
              {hosts.map((name) => (
                <option key={name} value={name}>
                  {name === "auto"
                    ? "Automatic"
                    : execution.available(name)
                      ? name
                      : `${name} (saved, unavailable)`}
                </option>
              ))}
            </select>
          </label>
          {followsChat ? (
            <FollowedChatModel execution={execution} host={host} threadId={text(agent.session_id)} />
          ) : (
            <>
              <label>
                Model
                <select
                  value={text(agent.model)}
                  onChange={(event) => agentField("model", event.target.value || undefined)}
                >
                  <option value="">Service default</option>
                  {models.map((entry) => (
                    <option key={entry.id} value={entry.id}>
                      {entry.modelProvider ? `${entry.name} · ${entry.modelProvider}` : entry.name}
                    </option>
                  ))}
                  {text(agent.model) && !model && (
                    <option value={text(agent.model)}>{`${text(agent.model)} (saved, unavailable)`}</option>
                  )}
                </select>
              </label>
              <label>
                Reasoning effort
                <select
                  value={text(agent.effort)}
                  onChange={(event) => agentField("effort", event.target.value || undefined)}
                >
                  <option value="">Service default</option>
                  {efforts.map((effort) => (
                    <option key={effort} value={effort}>
                      {effort.charAt(0).toUpperCase() + effort.slice(1)}
                    </option>
                  ))}
                  {text(agent.effort) && !efforts.includes(text(agent.effort)) && (
                    <option value={text(agent.effort)}>{`${text(agent.effort)} (saved)`}</option>
                  )}
                </select>
              </label>
            </>
          )}
          <label>
            Prompt
            <textarea
              value={text(agent.prompt)}
              rows={8}
              required
              maxLength={131072}
              onChange={(event) => agentField("prompt", event.target.value)}
            />
          </label>
          {select("Session", "session", [
            ["fresh", "Fresh"],
            ["persistent", "Persistent"],
          ])}
          <label>
            Existing thread ID (optional)
            <input
              value={text(agent.session_id)}
              maxLength={512}
              onChange={(event) =>
                change({ ...definition, run: { ...run, agent: chooseChat(agent, event.target.value) } })
              }
            />
          </label>
          {select("Access", "access", [
            ["full-access", "Full access"],
            ["read-only", "Read only"],
          ])}
          {select("When busy", "if_active", [
            ["queue", "Queue"],
            ["skip", "Skip"],
            ["steer", "Steer"],
          ])}
        </>
      ) : (
        <>
          <StringList
            values={Array.isArray(run.command) ? run.command : []}
            change={(command) => change({ ...definition, run: { ...run, command } })}
            first="Executable"
            rest="Argument"
            noun="argument"
          />
          <p className="panel-muted">
            Each field is one argument; shell syntax requires an explicit shell executable.
          </p>
        </>
      )}
    </fieldset>
  );
}

export function ConditionFields({ definition, change }: { definition: Definition; change: Change }) {
  const filter = definition.filter == null ? undefined : record(definition.filter);
  const run = record(definition.run);
  const codes = Array.isArray(run.finding_exit_codes) ? run.finding_exit_codes : [];
  return (
    <details className="automation-group">
      <summary>Precondition, tags and limits</summary>
      <label className="panel-checkbox">
        <input
          type="checkbox"
          checked={filter !== undefined}
          onChange={(event) =>
            change(
              set(definition, "filter", event.target.checked ? { command: [""], timeout: 30 } : undefined),
            )
          }
        />
        Run a precondition command
      </label>
      {filter && (
        <>
          <StringList
            values={Array.isArray(filter.command) ? filter.command : []}
            change={(command) => change({ ...definition, filter: { ...filter, command } })}
            first="Executable"
            rest="Argument"
            noun="argument"
          />
          <label>
            Precondition timeout (seconds)
            <input
              type="number"
              min={1}
              value={text(filter.timeout)}
              onChange={(event) =>
                change({ ...definition, filter: { ...filter, timeout: Number(event.target.value) } })
              }
            />
          </label>
        </>
      )}
      <h4>Tags</h4>
      <StringList
        values={Array.isArray(definition.tags) ? definition.tags : []}
        change={(tags) => change(set(definition, "tags", tags.length ? tags : undefined))}
        first="Tag"
        rest="Tag"
        noun="tag"
      />
      {run.agent == null && (
        <>
          <h4>Finding exit codes</h4>
          {codes.map((code, index) => (
            <input
              key={index}
              type="number"
              aria-label={`Exit code ${index + 1}`}
              value={text(code)}
              onChange={(event) =>
                change({
                  ...definition,
                  run: {
                    ...run,
                    finding_exit_codes: codes.map((entry, at) =>
                      at === index ? Number(event.target.value) : entry,
                    ),
                  },
                })
              }
            />
          ))}
          <div className="panel-actions">
            <button
              type="button"
              onClick={() => change({ ...definition, run: { ...run, finding_exit_codes: [...codes, 1] } })}
            >
              Add finding exit code
            </button>
            {codes.length > 0 && (
              <button
                type="button"
                onClick={() =>
                  change({ ...definition, run: { ...run, finding_exit_codes: codes.slice(0, -1) } })
                }
              >
                Remove last exit code
              </button>
            )}
          </div>
        </>
      )}
      <label>
        Expires at (ISO date with offset)
        <input
          value={text(definition.expires_at)}
          maxLength={64}
          onChange={(event) => change(set(definition, "expires_at", event.target.value || undefined))}
        />
      </label>
      <p className="panel-muted">
        A schedule resumes with the next due wake-up; missed intervals are not replayed without limit.
      </p>
    </details>
  );
}
