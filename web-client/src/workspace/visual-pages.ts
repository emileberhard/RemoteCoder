import { conversationAddress, type ExecutionTarget, sameBinding } from "../execution-context";
import { RpcError } from "../gateway";
import { LiveCommand } from "../platform/live-command";
import type { VisualCommand } from "../platform/visual-requests";
import { type Address, addressKey, object, string } from "../protocol/boundary";
import type { HostState } from "./host-services";
import { encodeInlinePrompt } from "./inline-pasted-text";
import { encodeVisualContext, pinContexts, type VisualFacts, type VisualPin } from "./visual-context";

export type VisualIdentity = Readonly<{ address: Address; title: string; digest: string; viewing: boolean }>;
export type VisualCommandResult = Readonly<{ exitCode: number; stdout: string; stderr: string }>;
export type VisualPage = Readonly<{
  send(text: string): Promise<void>;
  load(): Promise<string | null>;
  save(json: string): Promise<void>;
  run(command: VisualCommand): Promise<VisualCommandResult>;
  start(command: VisualCommand): LiveCommand;
  reportError(message: string): void;
  fix(): Promise<void>;
  dispose(): void;
}>;
export type VisualPageOwner = Readonly<{
  host(address: Address): HostState;
  supportsState(hostId: string): Promise<boolean | undefined>;
  cwd(address: Address): string | undefined;
  acceptsSend(address: Address): boolean;
  send(text: string): Promise<unknown>;
}>;

type StateDelivery = (json: string | null) => void;
type Known = Readonly<{ revision: number; json: string | null; path: string }>;
type Entry = {
  readonly address: Address;
  readonly title: string;
  readonly listeners: Map<object, StateDelivery>;
  readonly errorListeners: Set<(errors: readonly string[]) => void>;
  known?: Known;
  stale: boolean;
  announced: number;
  generation: number;
  reading?: Promise<Known>;
  refreshing: boolean;
  writes: Promise<unknown>;
  saving: number;
  errors: string[];
};

const cacheLimit = 64;
const pendingSaveLimit = 64;
const maximumErrors = 5;
const maximumTimeout = 120_000;
const outputBytesCap = 1024 * 1024;
const unavailable = "Saved visual state is unavailable.";

export class VisualPages {
  private readonly entries = new Map<string, Entry>();

  constructor(private readonly owner: VisualPageOwner) {}

  open(visual: VisualIdentity, deliver: StateDelivery): VisualPage {
    const entry = this.entry(visual.address, visual.title);
    const token = {};
    entry.listeners.set(token, deliver);
    return {
      send: (text) => this.send(visual, entry, text, false),
      fix: () => this.send(visual, entry, `Fix the error in “${visual.title}”.`, true),
      load: () => this.load(entry),
      save: (json) => this.save(entry, json, token),
      run: (command) => this.run(visual.address, command),
      start: ({ argv, cwd, timeoutMs }) =>
        new LiveCommand(visual.address.hostId, {
          command: argv,
          cwd: this.directory(visual.address, cwd),
          timeoutMs,
        }),
      reportError: (message) => {
        if (entry.errors.length >= maximumErrors || entry.errors.includes(message)) return;
        entry.errors = [...entry.errors, message];
        this.announceErrors(entry);
      },
      dispose: () => {
        entry.listeners.delete(token);
        this.trim();
      },
    };
  }

  watchErrors(address: Address, title: string, listener: (errors: readonly string[]) => void): () => void {
    const entry = this.entry(address, title);
    entry.errorListeners.add(listener);
    listener(entry.errors);
    return () => {
      entry.errorListeners.delete(listener);
      this.trim();
    };
  }

  facts(address: Address, title: string): VisualFacts {
    const entry = this.entries.get(key(address, title));
    if (!entry) return { errors: [] };
    const state = this.current(entry);
    return {
      errors: entry.errors,
      ...(state && state.json !== null ? { state: { revision: state.revision, path: state.path } } : {}),
    };
  }

  pinContexts(address: Address, pins: readonly VisualPin[]): string {
    return pinContexts(pins, (title) => this.facts(address, title));
  }

  sentPins(address: Address, pins: readonly VisualPin[]) {
    for (const title of new Set(pins.map((pin) => pin.title))) {
      const entry = this.entries.get(key(address, title));
      if (!entry?.errors.length) continue;
      entry.errors = [];
      this.announceErrors(entry);
    }
  }

  changed(target: ExecutionTarget, params: Record<string, unknown>) {
    const revision = params.revision;
    if (typeof params.threadId !== "string" || typeof params.title !== "string") return;
    if (typeof revision !== "number" || !Number.isSafeInteger(revision) || revision <= 0) return;
    const entry = this.entries.get(key(conversationAddress(target, params.threadId), params.title));
    if (!entry || (!entry.stale && (entry.known?.revision ?? -1) >= revision)) return;
    entry.announced = Math.max(entry.announced, revision);
    if (entry.listeners.size && !entry.saving) void this.refresh(entry);
  }

  disconnected(hostId: string) {
    for (const entry of this.entries.values())
      if (entry.address.hostId === hostId) {
        entry.generation++;
        entry.stale = true;
        entry.reading = undefined;
      }
  }

  reconnected(target: ExecutionTarget) {
    for (const entry of this.entries.values())
      if (entry.stale && entry.listeners.size && sameBinding(entry.address, target)) void this.refresh(entry);
  }

  private entry(address: Address, title: string): Entry {
    const id = key(address, title);
    const existing = this.entries.get(id);
    if (existing) {
      this.entries.delete(id);
      this.entries.set(id, existing);
      return existing;
    }
    const entry: Entry = {
      address,
      title,
      listeners: new Map(),
      errorListeners: new Set(),
      stale: false,
      announced: 0,
      generation: 0,
      refreshing: false,
      writes: Promise.resolve(),
      saving: 0,
      errors: [],
    };
    this.entries.set(id, entry);
    this.trim();
    return entry;
  }

  private trim() {
    for (const [id, entry] of this.entries) {
      if (this.entries.size <= cacheLimit) return;
      if (!entry.listeners.size && !entry.errorListeners.size && !entry.saving) this.entries.delete(id);
    }
  }

  private async requireState(address: Address) {
    if ((await this.owner.supportsState(address.hostId)) !== true) throw new Error(unavailable);
  }

  private current(entry: Entry) {
    return entry.known && !entry.stale && entry.known.revision >= entry.announced ? entry.known : undefined;
  }

  private async load(entry: Entry) {
    await this.requireState(entry.address);
    return (this.current(entry) ?? (await this.read(entry))).json;
  }

  private read(entry: Entry): Promise<Known> {
    if (entry.reading) return entry.reading;
    const generation = entry.generation;
    const reading = (async () => {
      const host = this.owner.host(entry.address);
      let value: Known;
      try {
        value = known(
          await host.rpc.call(
            "visual/state/read",
            { threadId: entry.address.threadId, title: entry.title },
            { signal: host.controller.signal },
          ),
          entry.title,
        );
      } catch {
        throw new Error(unavailable);
      }
      if (generation !== entry.generation) throw new Error(unavailable);
      this.store(entry, value);
      return entry.known ?? value;
    })().finally(() => {
      if (entry.reading === reading) entry.reading = undefined;
    });
    entry.reading = reading;
    return reading;
  }

  private store(entry: Entry, value: Known) {
    if (entry.stale || !entry.known || value.revision > entry.known.revision) entry.known = value;
    entry.stale = false;
  }

  private async refresh(entry: Entry) {
    if (entry.refreshing) return;
    entry.refreshing = true;
    const previous = entry.stale ? undefined : entry.known?.revision;
    try {
      const value = await this.read(entry);
      if (value.revision !== previous) this.deliver(entry, value.json);
    } catch {
      return;
    } finally {
      entry.refreshing = false;
    }
    if (entry.announced > (entry.known?.revision ?? -1) && entry.listeners.size && !entry.saving)
      void this.refresh(entry);
  }

  private deliver(entry: Entry, json: string | null, excluding?: object) {
    for (const [token, deliver] of entry.listeners) if (token !== excluding) deliver(json);
  }

  private save(entry: Entry, json: string, origin: object): Promise<void> {
    if (entry.saving >= pendingSaveLimit)
      return Promise.reject(new Error("This visual has too many pending saves."));
    entry.saving++;
    const write = entry.writes
      .catch(() => undefined)
      .then(async () => {
        await this.requireState(entry.address);
        if (!this.current(entry)) await this.read(entry);
        const generation = entry.generation;
        this.deliver(entry, json, origin);
        const host = this.owner.host(entry.address);
        let value: Known;
        try {
          value = known(
            await host.rpc.call(
              "visual/state/write",
              { threadId: entry.address.threadId, title: entry.title, json },
              { signal: host.controller.signal },
            ),
            entry.title,
          );
        } catch (error) {
          if (generation === entry.generation && entry.known) this.deliver(entry, entry.known.json);
          if (error instanceof RpcError && (error.code === -32602 || error.code === -32001))
            throw new Error(error.message);
          throw new Error(unavailable);
        }
        if (generation === entry.generation) this.store(entry, value);
      })
      .finally(() => {
        entry.saving--;
        if (!entry.saving && entry.announced > (entry.known?.revision ?? -1) && entry.listeners.size)
          void this.refresh(entry);
      });
    entry.writes = write;
    return write;
  }

  private announceErrors(entry: Entry) {
    for (const listener of entry.errorListeners) listener(entry.errors);
  }

  private async send(visual: VisualIdentity, entry: Entry, text: string, fixing: boolean) {
    const supported = (await this.owner.supportsState(visual.address.hostId)) === true;
    if (supported) await entry.writes.catch(() => undefined);
    if (!this.owner.acceptsSend(visual.address)) throw new Error(unavailable);
    if (fixing && !supported) throw new Error(unavailable);
    const state = this.current(entry);
    const errors = entry.errors;
    const context = supported
      ? encodeVisualContext({
          title: visual.title,
          version: visual.digest,
          open: visual.viewing,
          sent: !fixing,
          pins: [],
          errors,
          ...(state && state.json !== null ? { state: { revision: state.revision, path: state.path } } : {}),
        })
      : undefined;
    const body = encodeInlinePrompt([{ type: "text", text }]);
    await this.owner.send(context ? `${body}\n\n${context}` : body);
    entry.errors = entry.errors.filter((error) => !errors.includes(error));
    if (errors.length) this.announceErrors(entry);
  }

  private directory(address: Address, cwd: string | undefined) {
    if (cwd?.startsWith("/")) return cwd;
    const folder = this.owner.cwd(address);
    if (!folder) throw new Error("The conversation has no working directory.");
    return cwd === undefined ? folder : resolvedPath(folder, cwd);
  }

  private async run(address: Address, command: VisualCommand): Promise<VisualCommandResult> {
    const cwd = this.directory(address, command.cwd);
    const timeoutMs = Math.min(command.timeoutMs ?? maximumTimeout, maximumTimeout);
    const host = this.owner.host(address);
    const result = object(
      await host.rpc.call(
        "command/exec",
        { command: [...command.argv], cwd, timeoutMs, outputBytesCap },
        { signal: host.controller.signal, timeout: timeoutMs + 5000 },
      ),
    );
    if (typeof result.exitCode !== "number" || !Number.isInteger(result.exitCode))
      throw new Error("The command result is malformed.");
    return { exitCode: result.exitCode, stdout: string(result.stdout), stderr: string(result.stderr) };
  }
}

function key(address: Address, title: string) {
  return JSON.stringify([addressKey(address), title]);
}

function known(value: unknown, title: string): Known {
  const record = object(value);
  const revision = record.revision;
  const json = record.json;
  if (
    record.title !== title ||
    typeof revision !== "number" ||
    !Number.isSafeInteger(revision) ||
    revision < 0 ||
    (json !== null && typeof json !== "string") ||
    (revision === 0) !== (json === null) ||
    typeof record.path !== "string"
  )
    throw new Error("The visual state record is malformed.");
  return { revision, json, path: record.path };
}

function resolvedPath(folder: string, relative: string) {
  const parts: string[] = [];
  for (const part of `${folder}/${relative}`.split("/"))
    if (part === "..") parts.pop();
    else if (part && part !== ".") parts.push(part);
  return `/${parts.join("/")}`;
}
