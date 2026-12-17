import { Fragment, useEffect, useRef, useState } from "react";
import { providerNames } from "../../protocol/agent-provider";
import { array, identifier, object, string } from "../../protocol/boundary";
import type { SwitchHeader } from "../../protocol/conversation-switching";
import {
  type AutomationChat,
  adoptableFor,
  automationChat,
  followChatRequest,
} from "../../workspace/linked-automations";
import {
  automationValue,
  boolean,
  date,
  failure,
  MutationStatus,
  optionalNumber,
  optionalText,
  type PanelProps,
  ReadStatus,
  revision,
  ServiceRejection,
  unique,
  useMutation,
  useRead,
} from "../remote-operations";
import {
  ActionFields,
  type AutomationExecution,
  ConditionFields,
  TriggerFields,
} from "./automation-editor-fields";

const record = (value: unknown) =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
export function setDefinitionField(
  definition: Record<string, unknown>,
  path: string[],
  value: unknown,
): Record<string, unknown> {
  const key = path[0];
  if (!key) return definition;
  const next = { ...definition };
  if (path.length > 1) next[key] = setDefinitionField(record(definition[key]), path.slice(1), value);
  else if (value === undefined) delete next[key];
  else next[key] = value;
  return next;
}
export const hostDefault = (definition: Record<string, unknown>) =>
  record(record(definition.run).agent).account === undefined
    ? definition
    : setDefinitionField(definition, ["run", "agent", "account"], undefined);
type AutomationDefaults = { hostname: string; homeDirectory: string };
export function newAutomation(defaults: AutomationDefaults): Record<string, unknown> {
  return {
    id: "",
    enabled: false,
    cwd: defaults.homeDirectory,
    timeout: 7200,
    when: { every: "1h", timezone: "Europe/Stockholm" },
    run: {
      agent: {
        provider: "codex",
        prompt: "",
        gateway_host: defaults.hostname,
        session: "fresh",
        access: "full-access",
        if_active: "queue",
      },
    },
  };
}
const activeRun = (state: string) => ["queued", "running", "uncertain"].includes(state);
function usePolling(active: boolean, loading: boolean, refresh: () => void, interval: number) {
  useEffect(() => {
    if (!active || loading) return;
    const tick = () => document.visibilityState === "visible" && refresh();
    const timer = setTimeout(tick, interval);
    document.addEventListener("visibilitychange", tick);
    return () => {
      clearTimeout(timer);
      document.removeEventListener("visibilitychange", tick);
    };
  }, [active, loading, refresh, interval]);
}
function parseRun(value: unknown) {
  const run = object(value);
  return {
    id: identifier(run.id),
    state: string(run.state),
    revision: optionalNumber(run.revision),
    created: optionalNumber(run.created),
    started: optionalNumber(run.started),
    finished: optionalNumber(run.finished),
    error: optionalText(run.error),
  };
}
type RunSummary = ReturnType<typeof parseRun>;
export function mergeRuns<T extends { id: string }>(current: T[], earlier: T[]) {
  const seen = new Set<string>();
  return [...current, ...earlier].filter((run) => !seen.has(run.id) && seen.add(run.id)).slice(0, 500);
}
const revisionText = (revision: number) => (revision === 0 ? "One-time invocation" : `Revision ${revision}`);
export function parseAutomationDetail(value: unknown) {
  const detail = automationValue(value);
  const id = identifier(detail.id);
  const definition = object(detail.definition);
  if (definition.id !== id) throw new Error("The automation definition identity does not match its response");
  return {
    id,
    revision: revision(detail.revision),
    definition,
    archived: detail.archived === true || detail.archived === 1,
    managed: detail.managed === true,
    enabled: definition.enabled === true,
    expired: detail.expired === true,
    completed: detail.completed === true || detail.completed === 1,
    runs: detail.runs == null ? undefined : array(detail.runs, 50).map(parseRun),
  };
}
type Draft = { definition: Record<string, unknown>; revision: number };
const drafts = new Map<string, Draft>();
function retainDraft(key: string, draft: Draft) {
  if (!drafts.has(key) && drafts.size >= 8)
    throw new Error("Eight automation drafts are already open. Save or discard one before editing another.");
  if (new TextEncoder().encode(JSON.stringify(draft.definition)).byteLength > 128 * 1024)
    throw new Error("This automation draft exceeds the browser editor limit");
  drafts.set(key, draft);
}
export function AutomationsPanel({
  transport,
  defaults,
  execution,
}: PanelProps & { defaults: AutomationDefaults; execution: AutomationExecution }) {
  const [filter, setFilter] = useState("active");
  const [search, setSearch] = useState("");
  const [query, setQuery] = useState("");
  const [offset, setOffset] = useState(0);
  const [selected, setSelected] = useState<string>();
  const [creating, setCreating] = useState(false);
  const [adoptionError, setAdoptionError] = useState<string>();
  const [pendingAdoption, setPendingAdoption] = useState<ChatAdoption>();
  const adoption = useMutation(transport, "automations:follow-chat");
  async function prepareAdoption(item: InventoryItem, chat: AutomationChat) {
    setAdoptionError(undefined);
    try {
      const header = await execution.resolveChat(chat.gatewayHost, chat.threadId);
      const others = adoptableFor(inventory.value?.items ?? [], chat).filter((other) => other.id !== item.id);
      setPendingAdoption({ item, chat, header, others });
    } catch (error) {
      setAdoptionError(failure(error));
    }
  }
  async function adopt(pending: ChatAdoption, rules: readonly InventoryItem[]) {
    setPendingAdoption(undefined);
    try {
      await adoption.run(
        "automations/set",
        followChatRequest(pending.header, pending.chat.gatewayHost, rules, crypto.randomUUID()),
      );
      execution.followed(rules.map((rule) => rule.id));
      inventory.refresh();
    } catch (error) {
      setAdoptionError(failure(error));
    }
  }
  const inventory = useRead(
    `${transport.hostId}:automations:${filter}:${query}:${offset}`,
    async (signal) => {
      const status = automationValue(await transport.request("automations/status", {}, { signal }));
      const capabilities = object(status.capabilities);
      if (capabilities.api_version !== 1 || capabilities.history_version !== 1)
        throw new Error("This gateway does not support automation management yet");
      const page = automationValue(
        await transport.request(
          "automations/list",
          {
            ...(filter !== "all" ? { state: filter } : {}),
            includeArchived: ["all", "archived"].includes(filter),
            ...(query ? { search: query } : {}),
            limit: 50,
            offset,
          },
          { signal },
        ),
      );
      return {
        items: unique(
          array(page.items, 50).map((value) => {
            const item = object(value);
            return {
              id: identifier(item.id),
              revision: revision(item.revision),
              name: optionalText(item.name),
              enabled: boolean(item.enabled),
              archived: item.archived === true || item.archived === 1,
              completed: item.completed === true,
              expired: item.expired === true,
              nextDue: optionalNumber(item.next_due),
              when: item.when,
              chat: automationChat(item.chat),
            };
          }),
          (item) => item.id,
        ),
      };
    },
  );
  const available = Boolean(inventory.value && !inventory.loading && !inventory.error);
  const record = useRef(execution.record);
  record.current = execution.record;
  useEffect(() => {
    if (inventory.value) record.current(inventory.value.items);
  }, [inventory.value]);
  return (
    <>
      <div className="panel-toolbar">
        <p className="panel-muted">Scheduled work · {transport.hostName}</p>
        <div className="panel-actions">
          <button
            type="button"
            onClick={() => {
              setSelected(undefined);
              setCreating(true);
            }}
            disabled={!available}
          >
            New automation
          </button>
          <button type="button" onClick={inventory.refresh} disabled={inventory.loading}>
            Refresh
          </button>
        </div>
      </div>
      <form
        className="panel-toolbar"
        onSubmit={(event) => {
          event.preventDefault();
          setOffset(0);
          setQuery(search);
        }}
      >
        <select
          aria-label="Automation state"
          value={filter}
          onChange={(event) => {
            setFilter(event.target.value);
            setOffset(0);
          }}
        >
          <option value="active">Active</option>
          <option value="paused">Paused</option>
          <option value="archived">Archived</option>
          <option value="all">All</option>
        </select>
        <input
          aria-label="Search automations"
          placeholder="Search automations"
          value={search}
          onChange={(event) => setSearch(event.target.value)}
          maxLength={256}
        />
        <button type="submit">Search</button>
      </form>
      <ReadStatus {...inventory} />
      {inventory.value?.items.length === 0 && <p className="panel-muted">No automations match this view.</p>}
      {adoptionError && (
        <p className="panel-error" role="alert">
          {adoptionError}
        </p>
      )}
      <div className="panel-list">
        {inventory.value?.items.map((item) => (
          <Fragment key={item.id}>
            <button
              type="button"
              className={`panel-row ${selected === item.id ? "selected" : ""}`}
              onClick={() => {
                setCreating(false);
                setSelected(item.id);
              }}
            >
              <strong>{item.name || item.id}</strong>
              <span>
                {item.archived
                  ? "Archived"
                  : item.expired
                    ? "Expired"
                    : item.completed
                      ? "Completed"
                      : item.enabled
                        ? "Active"
                        : "Paused"}{" "}
                · Revision {item.revision}
              </span>
              {item.chat &&
                (item.chat.overridesChat ? (
                  <span className="panel-error">Overrides the chat’s model</span>
                ) : item.chat.followsChat ? (
                  <span>Follows the chat’s model</span>
                ) : (
                  <span>Attached to a chat</span>
                ))}
              {item.nextDue != null && <span>Next: {date(item.nextDue)}</span>}
            </button>
            {item.chat && !item.chat.followsChat && (
              <button
                type="button"
                disabled={!available || adoption.pending !== undefined}
                onClick={() => item.chat && void prepareAdoption(item, item.chat)}
              >
                Follow the chat’s model
              </button>
            )}
            {pendingAdoption?.item.id === item.id && (
              <AdoptionConfirmation
                pending={pendingAdoption}
                adopt={(rules) => void adopt(pendingAdoption, rules)}
                cancel={() => setPendingAdoption(undefined)}
              />
            )}
          </Fragment>
        ))}
      </div>
      <div className="panel-actions">
        <button
          type="button"
          disabled={!offset || inventory.loading}
          onClick={() => setOffset(Math.max(0, offset - 50))}
        >
          Previous
        </button>
        <span className="panel-muted">
          Rows {offset + 1}–{offset + (inventory.value?.items.length ?? 0)}
        </span>
        <button
          type="button"
          disabled={inventory.loading || inventory.value?.items.length !== 50 || offset >= 450}
          onClick={() => setOffset(offset + 50)}
        >
          Next
        </button>
      </div>
      {creating && (
        <AutomationEditor
          execution={execution}
          key={`${transport.hostId}:new`}
          transport={transport}
          initial={{ definition: newAutomation(defaults), revision: 0 }}
          scope="new"
          close={() => setCreating(false)}
          saved={inventory.refresh}
        />
      )}
      {selected && (
        <AutomationDetail
          key={`${transport.hostId}:${selected}`}
          transport={transport}
          id={selected}
          available={available}
          saved={inventory.refresh}
          execution={execution}
        />
      )}
    </>
  );
}
type InventoryItem = Readonly<{ id: string; revision: number; name?: string; chat?: AutomationChat }>;
type ChatAdoption = Readonly<{
  item: InventoryItem;
  chat: AutomationChat;
  header: SwitchHeader;
  others: readonly InventoryItem[];
}>;
const ruleLabel = (rule: InventoryItem) => rule.name || rule.id;
function AdoptionConfirmation({
  pending,
  adopt,
  cancel,
}: {
  pending: ChatAdoption;
  adopt(rules: readonly InventoryItem[]): void;
  cancel(): void;
}) {
  const { item, chat, header, others } = pending;
  return (
    <div className="panel-notice">
      <p>
        <strong>
          Run {ruleLabel(item)} on {providerNames[header.selection.provider]} · {header.selection.model}?
        </strong>
      </p>
      <p>
        {chat.overridesChat
          ? "Its own model choice is replaced, and later chat changes apply to it."
          : "Later chat changes apply to it."}
        {others.length > 0 &&
          ` ${new Intl.ListFormat(undefined).format(others.map(ruleLabel))} can follow this chat too.`}
      </p>
      <div className="panel-actions">
        <button type="button" className="primary" onClick={() => adopt([item])}>
          Follow the chat’s model
        </button>
        {others.length > 0 && (
          <button type="button" onClick={() => adopt([item, ...others])}>
            Make all {others.length + 1} follow
          </button>
        )}
        <button type="button" onClick={cancel}>
          Cancel
        </button>
      </div>
    </div>
  );
}
function AutomationDetail({
  transport,
  id,
  available,
  saved,
  execution,
}: PanelProps & { id: string; available: boolean; saved(): void; execution: AutomationExecution }) {
  const detail = useRead(`${transport.hostId}:automation:${id}`, async (signal) =>
    parseAutomationDetail(
      await transport.request("automations/show", { id, limit: 50, offset: 0 }, { signal }),
    ),
  );
  const [editing, setEditing] = useState(false);
  const [historyVisible, setHistoryVisible] = useState(false);
  const [runId, setRunId] = useState<string>();
  const [confirmArchive, setConfirmArchive] = useState(false);
  const [error, setError] = useState<string>();
  const [eventType, setEventType] = useState("");
  const [eventSource, setEventSource] = useState("");
  const [eventData, setEventData] = useState("{}");
  const mutation = useMutation(transport, `automation:${id}`);
  const [earlier, setEarlier] = useState<{ runs: RunSummary[]; more: boolean; loading: boolean }>({
    runs: [],
    more: true,
    loading: false,
  });
  const runs = detail.value?.runs && mergeRuns(detail.value.runs, earlier.runs);
  const moreRuns = (detail.value?.runs?.length === 50 && earlier.more && (runs?.length ?? 0) < 500) || false;
  usePolling(runs?.some((run) => activeRun(run.state)) ?? false, detail.loading, detail.refresh, 5000);
  async function loadEarlierRuns() {
    setEarlier((previous) => ({ ...previous, loading: true }));
    try {
      const page = parseAutomationDetail(
        await transport.request("automations/show", { id, limit: 50, offset: runs?.length ?? 0 }),
      ).runs;
      setEarlier((previous) => ({
        runs: mergeRuns(previous.runs, page ?? []),
        more: page?.length === 50,
        loading: false,
      }));
    } catch (error) {
      setError(failure(error));
      setEarlier((previous) => ({ ...previous, loading: false }));
    }
  }
  const triggers = detail.value
    ? (Array.isArray(detail.value.definition.when)
        ? detail.value.definition.when
        : [detail.value.definition.when]
      ).map(record)
    : [];
  const needsEvent =
    triggers.length > 0 &&
    triggers.every((trigger) => typeof trigger.event === "string" || trigger.imessage != null);
  function refreshed() {
    detail.refresh();
    saved();
  }
  async function mutate(method: string, params: Record<string, unknown>) {
    try {
      const requestId = crypto.randomUUID();
      const event =
        method === "automations/run" && needsEvent
          ? {
              data: {
                specversion: "1.0",
                id: requestId,
                type: identifier(eventType),
                source: identifier(eventSource),
                data: object(JSON.parse(eventData)),
              },
            }
          : {};
      const result = await mutation.run(method, { id, requestId, ...event, ...params });
      const admitted = record(result).run_id;
      if (typeof admitted === "string") setRunId(admitted);
      setError(undefined);
      setConfirmArchive(false);
      refreshed();
    } catch (error) {
      setError(failure(error));
      detail.refresh();
    }
  }
  const writable =
    available &&
    detail.value &&
    !detail.error &&
    !detail.loading &&
    !detail.value.managed &&
    !id.startsWith("source/") &&
    !mutation.pending;
  return (
    <section className="panel-card">
      <div className="panel-toolbar">
        <h3>{id}</h3>
        <button type="button" onClick={detail.refresh}>
          Refresh detail
        </button>
      </div>
      <ReadStatus {...detail} />
      {detail.value && (
        <>
          <p className="panel-muted">
            {detail.value.archived
              ? "Archived"
              : detail.value.expired
                ? "Expired"
                : detail.value.completed
                  ? "Completed"
                  : detail.value.enabled
                    ? "Active"
                    : "Paused"}{" "}
            · Revision {detail.value.revision}
            {detail.value.managed ? " · Managed by its owning service" : ""}
          </p>
          <div className="panel-actions">
            <button
              type="button"
              onClick={() => setEditing(true)}
              disabled={!writable || detail.value.archived}
            >
              Edit
            </button>
            {!detail.value.archived && (
              <button
                type="button"
                disabled={!writable}
                onClick={() =>
                  void mutate("automations/set", {
                    data: hostDefault({ ...detail.value?.definition, enabled: !detail.value?.enabled }),
                    replaceDefinition: true,
                    expectedRevision: detail.value?.revision,
                  })
                }
              >
                {detail.value.enabled ? "Pause" : "Resume"}
              </button>
            )}
            <button
              type="button"
              disabled={
                !writable ||
                detail.value.archived ||
                (needsEvent && (!eventType.trim() || !eventSource.trim()))
              }
              onClick={() => void mutate("automations/run", {})}
            >
              Run now
            </button>
            <button type="button" onClick={() => setHistoryVisible(!historyVisible)}>
              {historyVisible ? "Hide history" : "Revision history"}
            </button>
            {!detail.value.archived && (
              <button type="button" onClick={() => setConfirmArchive(true)} disabled={!writable}>
                Archive…
              </button>
            )}
          </div>
          {needsEvent && (
            <details>
              <summary>Event for this run</summary>
              <div className="panel-form">
                <label>
                  Event type
                  <input
                    value={eventType}
                    onChange={(event) => setEventType(event.target.value)}
                    maxLength={256}
                  />
                </label>
                <label>
                  Event source
                  <input
                    value={eventSource}
                    onChange={(event) => setEventSource(event.target.value)}
                    maxLength={2048}
                  />
                </label>
                <label>
                  Event data JSON
                  <textarea
                    value={eventData}
                    onChange={(event) => setEventData(event.target.value)}
                    maxLength={32768}
                    rows={4}
                  />
                </label>
              </div>
            </details>
          )}
          {confirmArchive && (
            <div className="panel-notice">
              <p>Archive this automation? Its revision and run history will remain available.</p>
              <div className="panel-actions">
                <button
                  type="button"
                  onClick={() =>
                    void mutate("automations/archive", { expectedRevision: detail.value?.revision })
                  }
                  disabled={!writable}
                >
                  Archive automation
                </button>
                <button type="button" onClick={() => setConfirmArchive(false)}>
                  Keep automation
                </button>
              </div>
            </div>
          )}
          {!editing && (
            <details>
              <summary>Saved definition</summary>
              <pre>{JSON.stringify(detail.value.definition, null, 2)}</pre>
            </details>
          )}
          {editing && (
            <AutomationEditor
              execution={execution}
              transport={transport}
              initial={{ definition: detail.value.definition, revision: detail.value.revision }}
              scope={id}
              close={() => setEditing(false)}
              saved={refreshed}
            />
          )}
          {runs === undefined ? (
            <p className="panel-muted">Run history is unavailable.</p>
          ) : (
            <div className="panel-list">
              {runs.map((run) => (
                <button
                  key={run.id}
                  type="button"
                  className={`panel-row ${runId === run.id ? "selected" : ""}`}
                  onClick={() => setRunId(run.id)}
                >
                  <strong>{capitalized(run.state)}</strong>
                  <span>
                    {run.revision !== undefined && `${revisionText(run.revision)} · `}
                    {run.finished != null
                      ? `Finished ${date(run.finished)}`
                      : run.started != null
                        ? `Started ${date(run.started)}`
                        : `Admitted ${date(run.created)}`}
                  </span>
                  {run.error && <span>{run.error}</span>}
                </button>
              ))}
              {runs.length === 0 && <p className="panel-muted">No recorded runs</p>}
              {moreRuns && (
                <button type="button" disabled={earlier.loading} onClick={() => void loadEarlierRuns()}>
                  Load earlier runs
                </button>
              )}
            </div>
          )}
          {historyVisible && (
            <AutomationHistory
              execution={execution}
              transport={transport}
              id={id}
              current={{ definition: detail.value.definition, revision: detail.value.revision }}
              writable={Boolean(writable)}
              saved={refreshed}
            />
          )}
        </>
      )}
      {error && <p className="panel-error">{error}</p>}
      <MutationStatus
        mutation={mutation}
        retry={() => {
          void mutation
            .retry()
            .then(refreshed)
            .catch((error) => setError(failure(error)));
        }}
      />
      {runId && <AutomationRun key={runId} transport={transport} id={runId} execution={execution} />}
    </section>
  );
}
function AutomationEditor({
  transport,
  initial,
  scope,
  restoreRevision,
  execution,
  close,
  saved,
}: {
  transport: PanelProps["transport"];
  initial: Draft;
  scope: string;
  restoreRevision?: number;
  execution: AutomationExecution;
  close(): void;
  saved(): void;
}) {
  const key = JSON.stringify([transport.hostId, scope]);
  const [draft, setDraft] = useState(
    () => drafts.get(key) ?? { ...initial, definition: structuredClone(initial.definition) },
  );
  const [error, setError] = useState<string>();
  const [advanced, setAdvanced] = useState<string>();
  const mutation = useMutation(
    transport,
    `automation:${restoreRevision === undefined ? scope : String(initial.definition.id)}`,
  );
  function change(definition: Record<string, unknown>) {
    try {
      const next = { ...draft, definition };
      retainDraft(key, next);
      setDraft(next);
      setError(undefined);
    } catch (error) {
      setError(failure(error));
    }
  }
  const definition = draft.definition;
  const id = typeof definition.id === "string" ? definition.id : "";
  const [reason, setReason] = useState("");
  const [conflict, setConflict] = useState<Draft>();
  function field(path: string[], value: unknown) {
    change(setDefinitionField(definition, path, value));
  }
  async function save() {
    try {
      if (advanced !== undefined) throw new Error("Apply or cancel the definition editor before saving");
      const id = identifier(definition.id);
      await mutation.run(restoreRevision === undefined ? "automations/set" : "automations/restore", {
        id,
        data: hostDefault(definition),
        replaceDefinition: true,
        requestId: crypto.randomUUID(),
        expectedRevision: draft.revision,
        ...(restoreRevision === undefined ? {} : { targetRevision: restoreRevision }),
        ...(reason.trim() ? { reason: reason.trim() } : {}),
      });
      drafts.delete(key);
      saved();
      close();
    } catch (error) {
      setError(failure(error));
      if (error instanceof ServiceRejection && error.code === "conflict")
        try {
          const current = parseAutomationDetail(
            await transport.request("automations/show", {
              id: identifier(definition.id),
              limit: 1,
              offset: 0,
            }),
          );
          setConflict({ definition: current.definition, revision: current.revision });
        } catch (reason) {
          setError(`${failure(error)}\nCould not load current revision: ${failure(reason)}`);
        }
    }
  }
  return (
    <form
      className="panel-form panel-card"
      onSubmit={(event) => {
        event.preventDefault();
        void save();
      }}
    >
      <h3>
        {restoreRevision !== undefined
          ? "Restore preview"
          : draft.revision === 0
            ? "New automation"
            : "Edit automation"}
      </h3>
      <fieldset disabled={Boolean(mutation.pending)} className="panel-fields">
        <label>
          Identifier
          <input
            value={typeof definition.id === "string" ? definition.id : ""}
            onChange={(event) => field(["id"], event.target.value)}
            disabled={draft.revision !== 0}
            required
            maxLength={256}
          />
        </label>
        <label>
          Name
          <input
            value={typeof definition.name === "string" ? definition.name : ""}
            onChange={(event) => field(["name"], event.target.value)}
            maxLength={256}
          />
        </label>
        <label className="panel-checkbox">
          <input
            type="checkbox"
            checked={definition.enabled === true}
            onChange={(event) => field(["enabled"], event.target.checked)}
          />
          Enabled
        </label>
        <label>
          Working directory
          <input
            value={typeof definition.cwd === "string" ? definition.cwd : ""}
            onChange={(event) => field(["cwd"], event.target.value)}
            required
            maxLength={4096}
          />
        </label>
        <label>
          Timeout (seconds)
          <input
            type="number"
            min={1}
            value={typeof definition.timeout === "number" ? definition.timeout : ""}
            onChange={(event) => field(["timeout"], Number(event.target.value))}
          />
        </label>
        {id.startsWith("source/") ? (
          <p className="panel-muted">
            This definition configures an event source. Its configuration is available in the full definition.
          </p>
        ) : (
          <>
            <TriggerFields definition={definition} change={change} />
            <ActionFields definition={definition} change={change} execution={execution} />
            <ConditionFields definition={definition} change={change} />
          </>
        )}
        <details>
          <summary>Full definition</summary>
          <p className="panel-muted">
            Includes command actions, additional triggers, access, session, and model settings. The service
            validates the complete definition.
          </p>
          {advanced === undefined ? (
            <button type="button" onClick={() => setAdvanced(JSON.stringify(definition, null, 2))}>
              Edit definition
            </button>
          ) : (
            <>
              <textarea
                aria-label="Automation definition JSON"
                value={advanced}
                onChange={(event) => setAdvanced(event.target.value)}
                rows={16}
                maxLength={131072}
              />
              <div className="panel-actions">
                <button
                  type="button"
                  onClick={() => {
                    try {
                      const next = object(JSON.parse(advanced));
                      if (draft.revision && next.id !== definition.id)
                        throw new Error("An existing automation's identifier cannot change");
                      retainDraft(key, { ...draft, definition: next });
                      setDraft({ ...draft, definition: next });
                      setAdvanced(undefined);
                      setError(undefined);
                    } catch (error) {
                      setError(failure(error));
                    }
                  }}
                >
                  Apply definition
                </button>
                <button type="button" onClick={() => setAdvanced(undefined)}>
                  Cancel definition edit
                </button>
              </div>
            </>
          )}
        </details>
        <label>
          Reason (optional)
          <textarea
            value={reason}
            rows={2}
            maxLength={2000}
            onChange={(event) => setReason(event.target.value)}
          />
        </label>
        {conflict && (
          <div className="panel-notice">
            <p>
              Revision {conflict.revision} is current. Your draft is kept. Review differences before choosing
              how to continue.
            </p>
            <RevisionChanges comparison={compareAutomations(conflict.definition, definition)} />
            <div className="panel-actions">
              <button
                type="button"
                onClick={() => {
                  setDraft({ ...conflict, definition: structuredClone(conflict.definition) });
                  drafts.delete(key);
                  setConflict(undefined);
                  setError(undefined);
                }}
              >
                Load current revision
              </button>
              <button
                type="button"
                onClick={() => {
                  const next = { ...draft, revision: conflict.revision };
                  retainDraft(key, next);
                  setDraft(next);
                  setConflict(undefined);
                  setError(undefined);
                }}
              >
                Keep draft against revision {conflict.revision}
              </button>
            </div>
            <p className="panel-muted">
              Keeping the draft allows an explicit save that replaces the current definition with your draft.
            </p>
          </div>
        )}
        <div className="panel-actions">
          <button type="submit" disabled={advanced !== undefined || conflict !== undefined}>
            {restoreRevision !== undefined ? "Restore as new revision" : "Save automation"}
          </button>
          <button type="button" onClick={close} disabled={advanced !== undefined}>
            Keep draft
          </button>
          <button
            type="button"
            onClick={() => {
              drafts.delete(key);
              close();
            }}
          >
            Discard draft
          </button>
        </div>
      </fieldset>
      {error && (
        <p className="panel-error" role="alert">
          {error}
        </p>
      )}
      <MutationStatus
        mutation={mutation}
        retry={() => {
          void mutation
            .retry()
            .then(() => {
              drafts.delete(key);
              saved();
              close();
            })
            .catch((error) => setError(failure(error)));
        }}
      />
    </form>
  );
}
function AutomationHistory({
  transport,
  id,
  current,
  writable,
  saved,
  execution,
}: {
  transport: PanelProps["transport"];
  id: string;
  current: Draft;
  writable: boolean;
  execution: AutomationExecution;
  saved(): void;
}) {
  const [offset, setOffset] = useState(0);
  const [selected, setSelected] = useState<Revision>();
  const history = useRead(`${transport.hostId}:${id}:history:${offset}`, async (signal) => {
    const page = automationValue(
      await transport.request("automations/history", { id, limit: 50, offset }, { signal }),
    );
    return {
      baseline: optionalNumber(page.baseline_revision),
      items: array(page.items, 50).map((value): Revision => {
        const item = object(value);
        return {
          revision: revision(item.revision),
          archived: boolean(item.archived),
          change: string(item.change_kind),
          recordedAt: item.recorded_at,
          actor: item.actor,
          reason: optionalText(item.reason),
          schema: optionalNumber(item.schema_version),
          restoredFrom: optionalNumber(item.restored_from_revision),
        };
      }),
    };
  });
  return (
    <section className="panel-card">
      <h3>Revision history</h3>
      <ReadStatus {...history} />
      {history.value?.baseline !== undefined && (
        <p className="panel-muted">
          Saved definition history begins at revision {history.value.baseline}. Older runs can still carry
          their own snapshots.
        </p>
      )}
      <div className="panel-list">
        {history.value?.items.map((item) => (
          <button
            type="button"
            key={item.revision}
            className={`panel-row ${selected?.revision === item.revision ? "selected" : ""}`}
            onClick={() => setSelected(item)}
          >
            <strong>
              Revision {item.revision} · {capitalized(item.change)}
              {item.archived ? " · Archived" : ""}
            </strong>
            <span>
              {actorTitle(item.actor)} ·{" "}
              {typeof item.recordedAt === "number"
                ? date(item.recordedAt)
                : typeof item.recordedAt === "string"
                  ? item.recordedAt
                  : "Time unknown"}
            </span>
            {item.reason && <span>{item.reason}</span>}
          </button>
        ))}
      </div>
      <div className="panel-actions">
        <button
          type="button"
          onClick={() => setOffset(Math.max(0, offset - 50))}
          disabled={!offset || history.loading}
        >
          Previous
        </button>
        <button
          type="button"
          onClick={() => setOffset(offset + 50)}
          disabled={history.loading || history.value?.items.length !== 50 || offset >= 450}
        >
          Next
        </button>
      </div>
      {selected !== undefined && (
        <RevisionDetail
          execution={execution}
          key={selected.revision}
          transport={transport}
          id={id}
          metadata={selected}
          current={current}
          writable={writable}
          saved={saved}
        />
      )}
    </section>
  );
}
type Revision = {
  revision: number;
  archived: boolean;
  change: string;
  recordedAt: unknown;
  actor: unknown;
  reason?: string;
  schema?: number;
  restoredFrom?: number;
};
const actorTitle = (actor: unknown) =>
  typeof actor === "string"
    ? actor
    : typeof record(actor).surface === "string"
      ? String(record(actor).surface)
      : "Unknown";
type FieldChange = { path: string; before: string; after: string };
const pretty = (value: unknown) => (value === undefined ? "Absent" : JSON.stringify(value, null, 2));
function fieldChanges(
  before: Record<string, unknown>,
  after: Record<string, unknown>,
  prefix: string,
): FieldChange[] {
  return [...new Set([...Object.keys(before), ...Object.keys(after)])].sort().flatMap((key) => {
    const path = prefix ? `${prefix}.${key}` : key;
    const left = before[key];
    const right = after[key];
    const nested = (value: unknown) => value !== null && typeof value === "object" && !Array.isArray(value);
    if (nested(left) && nested(right)) return fieldChanges(record(left), record(right), path);
    return JSON.stringify(left) === JSON.stringify(right)
      ? []
      : [{ path, before: pretty(left), after: pretty(right) }];
  });
}
const withoutPrompt = (definition: Record<string, unknown>) =>
  setDefinitionField(definition, ["run", "agent", "prompt"], undefined);
export function compareAutomations(before: Record<string, unknown>, after: Record<string, unknown>) {
  const prompt = (definition: Record<string, unknown>) => {
    const value = record(record(definition.run).agent).prompt;
    return typeof value === "string" ? value : "";
  };
  const oldLines = prompt(before).split("\n");
  const newLines = prompt(after).split("\n");
  const promptChanges: FieldChange[] = [];
  for (let index = 0; index < Math.min(Math.max(oldLines.length, newLines.length), 2000); index++) {
    const left = oldLines[index] ?? "";
    const right = newLines[index] ?? "";
    if (left !== right) promptChanges.push({ path: `Line ${index + 1}`, before: left, after: right });
  }
  return {
    fields: fieldChanges(
      Object.keys(record(record(before.run).agent)).length ? withoutPrompt(before) : before,
      Object.keys(record(record(after.run).agent)).length ? withoutPrompt(after) : after,
      "",
    ),
    promptChanged: prompt(before) !== prompt(after),
    promptChanges,
  };
}
function RevisionChanges({ comparison }: { comparison: ReturnType<typeof compareAutomations> }) {
  return (
    <>
      {comparison.fields.map((change) => (
        <div key={change.path} className="revision-change">
          <strong>{change.path}</strong>
          <pre className="revision-before">Before: {change.before}</pre>
          <pre>After: {change.after}</pre>
        </div>
      ))}
      {comparison.promptChanged && (
        <details>
          <summary>Prompt changes (by line)</summary>
          {comparison.promptChanges.map((change) => (
            <div key={change.path} className="revision-change">
              <strong>{change.path}</strong>
              <pre className="revision-before">− {change.before}</pre>
              <pre>+ {change.after}</pre>
            </div>
          ))}
          <p className="panel-muted">
            Line comparison shows the first 2,000 lines. Complete prompt text is in the saved definition.
          </p>
        </details>
      )}
      {comparison.fields.length === 0 && !comparison.promptChanged && (
        <p className="panel-muted">No definition changes</p>
      )}
    </>
  );
}
function RevisionDetail({
  transport,
  id,
  metadata,
  current,
  writable,
  saved,
  execution,
}: {
  transport: PanelProps["transport"];
  id: string;
  metadata: Revision;
  current: Draft;
  writable: boolean;
  execution: AutomationExecution;
  saved(): void;
}) {
  const snapshot = useRead(`${transport.hostId}:${id}:revision:${metadata.revision}`, async (signal) =>
    parseAutomationDetail(
      await transport.request("automations/show", { id, targetRevision: metadata.revision }, { signal }),
    ),
  );
  const [restoring, setRestoring] = useState(false);
  const comparison = snapshot.value && compareAutomations(snapshot.value.definition, current.definition);
  return (
    <div className="panel-card">
      <h3>Revision {metadata.revision}</h3>
      <p className="panel-muted">
        {capitalized(metadata.change)} · Source: {actorTitle(metadata.actor)}
        {metadata.schema !== undefined && ` · Schema ${metadata.schema}`}
      </p>
      {metadata.reason && <p>{metadata.reason}</p>}
      {metadata.restoredFrom !== undefined && (
        <p className="panel-muted">Restored from revision {metadata.restoredFrom}</p>
      )}
      <details>
        <summary>Attribution</summary>
        <pre>{pretty(metadata.actor ?? null)}</pre>
      </details>
      <ReadStatus {...snapshot} />
      {comparison && snapshot.value && (
        <>
          <h4>Changes from this revision to current</h4>
          <RevisionChanges comparison={comparison} />
          <details>
            <summary>Complete saved definition</summary>
            <pre>{JSON.stringify(snapshot.value.definition, null, 2)}</pre>
          </details>
          {restoring ? (
            <AutomationEditor
              execution={execution}
              transport={transport}
              initial={{
                definition: { ...snapshot.value.definition, enabled: false },
                revision: current.revision,
              }}
              scope={`${id}:restore:${metadata.revision}`}
              restoreRevision={metadata.revision}
              close={() => setRestoring(false)}
              saved={saved}
            />
          ) : (
            <button type="button" disabled={!writable} onClick={() => setRestoring(true)}>
              Preview restore
            </button>
          )}
          <p className="panel-muted">
            Restoring creates a new revision. The preview starts paused. It restores configuration and prompt
            text; job code, files and conversation context keep their current state.
          </p>
        </>
      )}
    </div>
  );
}
const capitalized = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);
function AutomationRun({
  transport,
  id,
  execution,
}: {
  transport: PanelProps["transport"];
  id: string;
  execution: AutomationExecution;
}) {
  const [offset, setOffset] = useState<number>();
  const [error, setError] = useState<string>();
  const run = useRead(`${transport.hostId}:run:${id}:${offset}`, async (signal) => {
    const value = automationValue(
      await transport.request(
        "automations/show",
        { id: `run/${id}`, ...(offset !== undefined ? { outputOffset: offset } : {}), outputLimit: 32768 },
        { signal },
      ),
    );
    if (identifier(value.id) !== id) throw new Error("The run response belongs to another run");
    const receipt = record(value.receipt);
    return {
      ...parseRun(value),
      output: optionalText(value.output),
      coverage: value.output_coverage,
      executionHost: typeof receipt.gateway_host === "string" ? receipt.gateway_host : undefined,
      threadId: typeof receipt.thread_id === "string" && receipt.thread_id ? receipt.thread_id : undefined,
    };
  });
  const active = run.value !== undefined && activeRun(run.value.state);
  usePolling(active, run.loading, run.refresh, 3000);
  const open =
    run.value?.threadId && run.value.executionHost
      ? execution.conversation(run.value.executionHost, run.value.threadId)
      : undefined;
  const mutation = useMutation(transport, `run:${id}`);
  const coverage = record(run.value?.coverage);
  const nextOffset = coverage.next_offset;
  return (
    <section className="panel-card">
      <div className="panel-toolbar">
        <h3>Run {id}</h3>
        <button type="button" onClick={run.refresh}>
          Refresh run
        </button>
      </div>
      <ReadStatus {...run} />
      {run.value && (
        <>
          <p>
            {capitalized(run.value.state)}
            {run.value.revision !== undefined && ` · ${revisionText(run.value.revision)}`}
          </p>
          <p className="panel-muted">
            {[
              run.value.created != null && `Admitted ${date(run.value.created)}`,
              run.value.started != null && `Started ${date(run.value.started)}`,
              run.value.finished != null && `Finished ${date(run.value.finished)}`,
            ]
              .filter(Boolean)
              .join(" · ")}
          </p>
          {run.value.state === "uncertain" && (
            <p className="panel-notice">
              Execution acknowledgement is uncertain. Inspect the recorded conversation and receipt before
              deciding what to do next.
            </p>
          )}
          {open ? (
            <div className="panel-actions">
              <button type="button" onClick={open}>
                Open conversation
              </button>
            </div>
          ) : (
            run.value.threadId && (
              <p className="panel-muted">
                The exact execution host is unavailable. Add that host to open this conversation.
              </p>
            )
          )}
          {run.value.output !== undefined ? (
            <pre>{run.value.output}</pre>
          ) : (
            <p className="panel-muted">Output is unavailable.</p>
          )}
          {run.value.error && <p className="panel-error">{run.value.error}</p>}
          <div className="panel-actions">
            <button type="button" onClick={() => setOffset(0)}>
              Beginning
            </button>
            <button type="button" onClick={() => setOffset(undefined)}>
              Latest
            </button>
            {typeof nextOffset === "number" && Number.isSafeInteger(nextOffset) && nextOffset >= 0 && (
              <button type="button" onClick={() => setOffset(nextOffset)}>
                Next output page
              </button>
            )}
            {active && (
              <button
                type="button"
                disabled={Boolean(mutation.pending)}
                onClick={() => {
                  void mutation
                    .run("automations/run", { runId: id, cancel: true, requestId: crypto.randomUUID() })
                    .then(run.refresh)
                    .catch((error) => setError(failure(error)));
                }}
              >
                Cancel run
              </button>
            )}
          </div>
          {run.value.coverage == null && <p className="panel-muted">Output coverage is unknown.</p>}
        </>
      )}
      {error && <p className="panel-error">{error}</p>}
      <MutationStatus
        mutation={mutation}
        retry={() => {
          void mutation
            .retry()
            .then(run.refresh)
            .catch((error) => setError(failure(error)));
        }}
      />
    </section>
  );
}
