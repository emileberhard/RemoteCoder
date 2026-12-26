import { decodeAddress, type ExecutionTarget, sameBinding } from "../execution-context";
import { providerNames, providerTraits } from "../protocol/agent-provider";
import {
  type Address,
  addressKey,
  array,
  type DictationDelivery,
  type DictationReference,
  type Entry,
  entry,
  type Frame,
  frame,
  type Item,
  identifier,
  inputParts,
  item,
  object,
  optionalString,
  type QuestionRecord,
  type Questions,
  type QueuedSubmission,
  questions,
  type Receipt,
  shellEdits,
  string,
  type TurnEdits,
  turnEdits,
} from "../protocol/boundary";
import {
  coverageHarnesses,
  type ReplayCursor,
  type SubscriptionState,
  type SwitchHeader,
  type TurnSwitch,
  turnSwitch,
} from "../protocol/conversation-switching";
import type { MarkdownBlocks } from "../rendering";
import { type ConversationTokenUsage, threadTokenUsage } from "./context-window-usage";
import {
  type ConversationHeader,
  conversationHeader,
  replaysFromGatewayHistory,
  retainHeaderKnowledge,
  withSwitchHeader,
} from "./conversation-header";
import type { HostServices, HostState, NotificationCursor } from "./host-services";
import { failure, type Load } from "./load-state";
import type { SubmissionReceipt } from "./turn-dispatcher";
export type Row = {
  steer: boolean;
  bytes: number;
  entry: Entry;
  revision: number;
  markdown?: MarkdownBlocks;
  livePrefix?: boolean;
  delivery?: "sending" | "admitted" | "uncertain" | "failed";
  error?: string;
  dictationFallbacks?: readonly DictationDelivery[];
  dictationRefs?: readonly DictationReference[];
};
export type TurnStatus = Readonly<{
  status: "completed" | "failed" | "interrupted";
  error?: string;
  observedLive: boolean;
}>;
const turnStatusLimit = 512;
const turnMetadataPages = 20;
const replayPageLimit = 1000;
const replayFrameLimit = 8192;
const replayByteLimit = 4 * 1024 * 1024;
export type RequestCard = { id: string | number; method: string; params: Record<string, unknown> };
type ConversationState = {
  resumeRequired: boolean;
  bytes: number;
  observationBuffer?: { events: Frame[]; bytes: number };
  observationReceipt?: Receipt;
  resumeCursor?: ReplayCursor;
  claudeCheckpoint?: { epoch: string; sequence: number; turnId: string };
  questionRead: number;
  queueRead: number;
  address: Address;
  header: ConversationHeader;
  rows: Row[];
  turns: ReadonlyMap<string, TurnStatus>;
  switches: ReadonlyMap<string, TurnSwitch>;
  edits: ReadonlyMap<string, TurnEdits>;
  status: "loading" | "ready" | "failed";
  error?: string;
  older: string | null;
  newer: string | null;
  historyLoading?: "older" | "newer";
  historyError?: string;
  historyReloadRequired: boolean;
  activeTurnId: string | null | undefined;
  questions: Load<Questions>;
  queue: Load<{ entries: QueuedSubmission[]; hold: string | null }>;
  usage?: ConversationTokenUsage;
  requests: RequestCard[];
  diff?: string;
  plan?: { step: string; status: string }[];
  submitting: boolean;
  observation?: string;
  observationError?: string;
  controller: AbortController;
};
export type Conversation = Readonly<ConversationState>;
export type Renderer = {
  append(id: string, delta: string, revision: number, source?: string): void;
  update(id: string, source: string, revision: number, complete: boolean): void;
  remove(id: string): void;
  dispose(): void;
};
const source = (item: Item) => (item.type === "agentMessage" || item.type === "plan" ? item.text : undefined);
const renderKey = (address: Address, id: string) => `${JSON.stringify(address)}\u0000${id}`;
const entrySize = (value: Entry) =>
  (JSON.stringify(value.item).length + (value.rcShellEdits ? JSON.stringify(value.rcShellEdits).length : 0)) *
  2;

export function userSendIds(item: Item): string[] {
  return item.type === "userMessage" && item.clientId ? [item.clientId, ...(item.mergedClientIds ?? [])] : [];
}

type HistoryPage = { ids: Set<string>; older: string | null; newer: string | null };

export class ConversationSession {
  private pages: HistoryPage[] = [];
  private rebuilding = false;
  private historyRead?: Promise<void>;
  private turnsOlder: string | null = null;
  private readonly state: ConversationState;
  private nameRevision = 0;
  constructor(
    private host: HostState,
    address: Address,
    header: ConversationHeader,
    started: boolean,
    private readonly hosts: HostServices,
    private readonly actions: {
      publish(live?: boolean): void;
      renderer(): Renderer | undefined;
      present(session: ConversationSession): boolean;
      receipts(): ReadonlyMap<string, SubmissionReceipt>;
      reconcileReceipts(conversation: ConversationState): void;
      syncClaudeSubscriptions(host: HostState): Promise<void>;
      claudeQueue(hostId: string): Promise<boolean | undefined>;
      applyActivity(host: HostState, value: unknown): void;
      receiveQuestions(host: HostState, threadId: string, inventory: Questions): void;
      replay(target: ExecutionTarget, notification: Frame): void;
      observeSettings(conversation: Conversation, settings: Record<string, unknown>): void;
    },
  ) {
    this.state = {
      resumeRequired: !started,
      bytes: 0,
      questionRead: 0,
      queueRead: 0,
      address,
      header,
      rows: [],
      turns: new Map(),
      switches: new Map(),
      edits: new Map(),
      status: started ? "ready" : "loading",
      older: null,
      newer: null,
      historyReloadRequired: false,
      activeTurnId: started ? null : undefined,
      questions: { status: "unread" },
      queue: { status: "unread" },
      requests: [],
      submitting: false,
      controller: new AbortController(),
    };
  }
  get snapshot(): Conversation {
    return this.state;
  }
  private get renderer() {
    return this.actions.renderer();
  }
  private publish(live = false) {
    this.actions.publish(live);
  }
  rebind(host: HostState, address: Address) {
    const conversation = this.state;
    if (sameBinding(conversation.address, address)) return;
    if (conversation.submitting)
      throw new Error("The previous execution binding is awaiting a submission acknowledgment");
    conversation.controller.abort();
    for (const row of conversation.rows)
      this.renderer?.remove(renderKey(conversation.address, row.entry.item.id));
    this.host = host;
    conversation.address = address;
    conversation.activeTurnId = undefined;
    conversation.requests = [];
    conversation.observation = undefined;
    conversation.observationReceipt = undefined;
  }
  disconnected(cursor: NotificationCursor | undefined) {
    const conversation = this.state;
    conversation.resumeCursor =
      cursor &&
      conversation.status === "ready" &&
      !conversation.observationBuffer &&
      !conversation.observationError &&
      conversation.observationReceipt?.connection === cursor.connection &&
      replaysFromGatewayHistory(conversation.header)
        ? { epoch: cursor.epoch, sequence: cursor.sequence }
        : undefined;
    this.state.activeTurnId = undefined;
    this.state.claudeCheckpoint = undefined;
    this.state.rows = this.state.rows.map((row) => (row.livePrefix ? { ...row, livePrefix: false } : row));
    this.state.questions = { status: "unread" };
    this.state.requests = [];
  }
  setError(error: string) {
    this.state.error = error;
  }
  applySwitchHeader(next: SwitchHeader) {
    const header = this.state.header;
    if ((header.switching?.revision ?? -1) > next.revision) return false;
    this.state.header = withSwitchHeader(header, next);
    return replaysFromGatewayHistory(header) !== replaysFromGatewayHistory(this.state.header);
  }
  updateName(name: string | null) {
    this.nameRevision++;
    this.state.header = { ...this.state.header, name };
  }
  seedPreview(preview: string) {
    if (!this.state.header.preview) this.state.header = { ...this.state.header, preview };
  }
  setSubmitting(submitting: boolean) {
    this.state.submitting = submitting;
  }
  markResumed() {
    this.state.resumeRequired = false;
  }
  admitTurn(id: string) {
    if (!this.state.turns.has(id)) this.state.activeTurnId = id;
  }
  setDelivery(id: string, steer: boolean, delivery: Row["delivery"], error?: string) {
    const index = this.state.rows.findIndex((row) => row.entry.item.id === id);
    const row = this.state.rows[index];
    if (row && (row.delivery || delivery === "sending"))
      this.state.rows[index] = { ...row, steer, delivery, error };
  }
  appendSubmission(entry: Entry, fallbacks?: readonly DictationDelivery[]) {
    this.upsert(entry, true, undefined, undefined, undefined, fallbacks);
  }
  removeSubmission(id: string) {
    const row = this.state.rows.find((row) => row.entry.item.id === id);
    if (!row?.delivery) return;
    this.state.rows = this.state.rows.filter((candidate) => candidate !== row);
    this.state.bytes -= row.bytes;
    this.renderer?.remove(renderKey(this.state.address, id));
  }
  applyActivity(active: Record<string, unknown>[], coverage: Record<string, unknown>) {
    const turn = active.find((turn) => turn.threadId === this.state.address.threadId);
    const switching = this.state.header.switching;
    const harnesses = switching?.switched ? coverageHarnesses(switching) : [this.state.header.provider];
    this.state.activeTurnId = turn
      ? identifier(turn.turnId)
      : [...harnesses].every((harness) => coverage[harness] === true)
        ? null
        : undefined;
    if (this.state.status !== "loading") this.reconcileSteers();
  }
  load() {
    return this.loadTail("latest");
  }
  private async loadTail(position: "latest" | "window") {
    const current = this.state;
    const previousPages = this.pages;
    const nameRevision = this.nameRevision;
    const host = this.host;
    const address = current.address;
    current.controller.abort();
    current.controller = new AbortController();
    current.status = "loading";
    current.historyLoading = undefined;
    current.historyError = undefined;
    this.historyRead = undefined;
    current.error = undefined;
    current.observationError = undefined;
    const controller = current.controller;
    current.observationBuffer = { events: [], bytes: 0 };
    current.resumeCursor = undefined;
    current.claudeCheckpoint = undefined;
    current.rows = current.rows.map((row) => (row.livePrefix ? { ...row, livePrefix: false } : row));
    this.publish();
    const checked = () => {
      if (controller.signal.aborted || current.controller !== controller || !this.actions.present(this))
        throw new DOMException("Canceled", "AbortError");
    };
    try {
      const claude = current.header.provider === "claude" && !current.header.switching?.switched;
      const replays = replaysFromGatewayHistory(current.header);
      const captured = replays
        ? undefined
        : await host.rpc.capture(
            "thread/subscribe",
            { threadId: address.threadId },
            { signal: controller.signal },
          );
      checked();
      const subscription = captured ? object(captured.value) : undefined;
      current.resumeRequired = subscription?.status !== "subscribed";
      if (subscription?.status === "subscribed") {
        current.observation = identifier(subscription.subscriptionId);
        const header = retainHeaderKnowledge(
          conversationHeader(subscription.thread, current.header.provider),
          current.header,
        );
        current.header =
          this.nameRevision === nameRevision ? header : { ...header, name: current.header.name };
      }
      try {
        await this.actions.syncClaudeSubscriptions(host);
      } catch (error) {
        checked();
        current.error = `Live subscription unavailable: ${failure(error)}`;
        current.observationError = current.error;
      }
      checked();
      const checkpoint = subscription?.status === "subscribed" ? object(subscription.checkpoint) : undefined;
      if (checkpoint?.historyUnavailable === true)
        current.historyError = "Stored history is unavailable. The live window is still shown.";
      const checkpointItems = checkpoint ? array(checkpoint.liveItems, 200).map(entry) : [];
      const activityRead = this.hosts.beginActivityRead(host);
      const tailTurns = this.readTurns(null, controller).catch(() => undefined);
      let [pageCapture, activityValue] = await Promise.all([
        checkpoint && captured && checkpoint.itemsBackwardsCursor == null
          ? Promise.resolve({
              response: { data: [], nextCursor: null },
              values: [],
              receipt: captured.receipt,
            })
          : this.readPage(
              "desc",
              checkpoint ? optionalString(checkpoint.itemsBackwardsCursor) : null,
              controller,
              checkpointItems,
            ),
        host.rpc.call("daemon/activeTurns", {}, { signal: controller.signal }),
      ]);
      checked();
      const turnPage = await tailTurns;
      checked();
      let claudeSnapshot: Record<string, unknown> | undefined;
      if (claude) {
        try {
          const value = object(
            await host.rpc.call(
              "claude/thread/liveCheckpoint",
              { threadId: address.threadId },
              { signal: controller.signal },
            ),
          );
          checked();
          if (value.threadId !== address.threadId) throw new Error("Claude checkpoint identity changed");
          if (value.status === "observed") {
            if (!Number.isSafeInteger(value.throughSequence) || Number(value.throughSequence) < 0)
              throw new Error("Claude checkpoint sequence is invalid");
            current.claudeCheckpoint = {
              epoch: identifier(value.epoch),
              sequence: Number(value.throughSequence),
              turnId: identifier(value.turnId),
            };
            claudeSnapshot = value;
          } else if (value.status !== "unknown") throw new Error("Claude checkpoint status is invalid");
        } catch (error) {
          checked();
          current.error = `Live prefix unavailable: ${failure(error)}`;
        }
      }
      const liveItems = claudeSnapshot ? array(claudeSnapshot.liveItems, 200).map(entry) : checkpointItems;
      if (claudeSnapshot && !this.pageFits(pageCapture.values, liveItems))
        pageCapture = await this.readPage("desc", null, controller, liveItems);
      checked();
      this.mergeEdits(liveItems.flatMap((value) => value.rcTurnEdits ?? []));
      const page = object(pageCapture.response);
      const entries = [...pageCapture.values].reverse();
      const existing = new Map(current.rows.map((row) => [row.entry.item.id, row]));
      current.rows = [];
      current.bytes = 0;
      current.newer = null;
      current.historyReloadRequired = false;
      this.pages = [
        {
          ids: new Set(entries.map((value) => value.item.id)),
          older: optionalString(page.nextCursor),
          newer: checkpoint || claudeSnapshot ? optionalString(page.backwardsCursor) : null,
        },
      ];
      if (liveItems.length)
        this.pages.push({
          ids: new Set(liveItems.map((value) => value.item.id)),
          older: checkpoint
            ? optionalString(checkpoint.itemsBackwardsCursor)
            : optionalString(page.backwardsCursor),
          newer: null,
        });
      this.rebuilding = true;
      for (const value of entries)
        this.upsert(value, value.isComplete !== false, existing.get(value.item.id), undefined, false);
      for (const value of liveItems)
        this.upsert(value, value.isComplete === true, undefined, undefined, true);
      const previousRows = [...existing.values()];
      for (const [index, row] of previousRows.entries()) {
        const input = row.entry.item;
        if (
          !row.delivery ||
          input.type !== "userMessage" ||
          current.rows.some(
            (candidate) =>
              candidate.entry.item.id === input.id ||
              (input.clientId && userSendIds(candidate.entry.item).includes(input.clientId)),
          )
        )
          continue;
        this.upsert(row.entry, true, row);
        const retained = current.rows.pop();
        if (!retained) continue;
        const before = previousRows.slice(0, index).map((value) => value.entry.item.id);
        const after = previousRows.slice(index + 1).map((value) => value.entry.item.id);
        const preceding = current.rows.findLastIndex((value) => before.includes(value.entry.item.id));
        const following = current.rows.findIndex((value) => after.includes(value.entry.item.id));
        current.rows.splice(
          preceding >= 0 ? preceding + 1 : following >= 0 ? following : current.rows.length,
          0,
          {
            ...retained,
            steer: row.steer,
            delivery: row.delivery,
            error: row.error,
          },
        );
      }
      current.older = optionalString(page.nextCursor);
      if (position === "window") {
        const first = current.rows[0]?.entry.item.id;
        const overlap = previousRows.findIndex((row) => row.entry.item.id === first);
        const pageIndex = previousPages.findIndex((page) => first && page.ids.has(first));
        const overlappingPage = previousPages[pageIndex];
        if (overlap >= 0 && overlappingPage) {
          const prefix = previousRows.slice(0, overlap);
          const identities = new Set(current.rows.map((row) => row.entry.item.id));
          current.rows = [...prefix.filter((row) => !identities.has(row.entry.item.id)), ...current.rows];
          current.bytes = current.rows.reduce((sum, row) => sum + row.bytes, 0);
          this.pages = [
            ...previousPages.slice(0, pageIndex),
            {
              ids: new Set([...overlappingPage.ids, ...identities]),
              older: overlappingPage.older,
              newer: null,
            },
          ];
          current.older = this.pages[0]?.older ?? null;
        }
      }
      this.rebuilding = false;
      this.trimRows();
      this.turnsOlder = null;
      if (turnPage) {
        this.turnsOlder = turnPage.older;
        this.mergeTurns(turnPage.turns);
      }
      const activityCurrent = host.activityRead === activityRead;
      if (activityCurrent) this.actions.applyActivity(host, activityValue);
      if (claudeSnapshot && current.claudeCheckpoint && activityCurrent) {
        this.hosts.beginActivityRead(host);
        current.activeTurnId = current.claudeCheckpoint.turnId;
      }
      this.restoreSteers(this.actions.receipts());
      this.reconcileSteers();
      const receipt = replays
        ? { connection: pageCapture.receipt.connection, sequence: 0 }
        : checkpoint && captured
          ? captured.receipt
          : pageCapture.receipt;
      const buffered = current.observationBuffer?.events ?? [];
      current.observationBuffer = undefined;
      current.observationReceipt = receipt;
      current.status = "ready";
      this.hosts.recordThread(host, current.header);
      this.actions.reconcileReceipts(current);
      for (const notification of buffered)
        if (
          notification.receipt?.connection === receipt.connection &&
          notification.receipt.sequence > receipt.sequence
        )
          this.actions.replay(host.target, notification);
      this.publish();
      await Promise.allSettled([this.refreshQuestions(), this.refreshQueue()]);
      checked();
      return true;
    } catch (error) {
      if (controller.signal.aborted) return false;
      this.rebuilding = false;
      current.observationBuffer = undefined;
      current.status = "failed";
      current.error = failure(error);
      this.publish();
      throw error;
    }
  }
  get replayCursor() {
    const conversation = this.state;
    return conversation.resumeCursor &&
      conversation.status === "ready" &&
      !conversation.observationBuffer &&
      replaysFromGatewayHistory(conversation.header)
      ? {
          threadId: conversation.address.threadId,
          epoch: conversation.resumeCursor.epoch,
          afterSequence: conversation.resumeCursor.sequence,
        }
      : undefined;
  }
  beginResume() {
    this.state.observationBuffer = { events: [], bytes: 0 };
  }
  abandonResume() {
    this.state.resumeCursor = undefined;
    this.state.observationBuffer = undefined;
    return false;
  }
  async resume(subscription: SubscriptionState, connection: number): Promise<boolean> {
    const current = this.state;
    const cursor = current.resumeCursor;
    const host = this.host;
    const controller = current.controller;
    const checked = () => {
      if (controller.signal.aborted || current.controller !== controller || !this.actions.present(this))
        throw new DOMException("Canceled", "AbortError");
    };
    if (
      !cursor ||
      !current.observationBuffer ||
      subscription.resyncRequired ||
      subscription.epoch !== cursor.epoch ||
      subscription.watermark < cursor.sequence
    )
      return this.abandonResume();
    try {
      const replayed: Frame[] = [];
      let bytes = 0;
      let position = cursor.sequence;
      while (position < subscription.watermark) {
        const page = object(
          await host.rpc.call(
            "daemon/replayNotifications",
            {
              threadId: current.address.threadId,
              epoch: cursor.epoch,
              afterSequence: position,
              limit: replayPageLimit,
            },
            { signal: controller.signal },
          ),
        );
        checked();
        if (
          page.epoch !== cursor.epoch ||
          page.gapBefore !== false ||
          array(page.skipped, replayPageLimit).length
        )
          return this.abandonResume();
        let last = position;
        for (const value of array(page.notifications, replayPageLimit)) {
          const notification = object(value);
          const sequence = notification.sequence;
          if (typeof sequence !== "number" || !Number.isSafeInteger(sequence) || sequence <= last)
            throw new Error("Replayed notifications are out of order");
          last = sequence;
          if (sequence > subscription.watermark) break;
          bytes += JSON.stringify(notification.message).length * 2;
          if (replayed.length >= replayFrameLimit || bytes > replayByteLimit) return this.abandonResume();
          replayed.push({ ...frame(notification.message), rcSequence: sequence });
        }
        const through = page.throughSequence;
        if (typeof through !== "number" || !Number.isSafeInteger(through) || through < last)
          throw new Error("Notification replay reported an invalid position");
        if (page.hasMore !== true) break;
        if (through <= position) throw new Error("Notification replay did not advance");
        position = through;
      }
      const buffered = current.observationBuffer?.events ?? [];
      current.observationBuffer = undefined;
      current.resumeCursor = undefined;
      current.observationReceipt = { connection, sequence: 0 };
      for (const notification of replayed) this.actions.replay(host.target, notification);
      current.rows = current.rows.map((row) => (row.livePrefix ? { ...row, livePrefix: false } : row));
      for (const notification of buffered)
        if (notification.rcSequence === undefined || notification.rcSequence > subscription.watermark)
          this.actions.replay(host.target, notification);
      this.actions.reconcileReceipts(current);
      this.reconcileSteers();
      this.publish();
      const activityRead = this.hosts.beginActivityRead(host);
      const activity = await host.rpc.call("daemon/activeTurns", {}, { signal: controller.signal });
      checked();
      if (host.activityRead === activityRead) this.actions.applyActivity(host, activity);
      if (current.rows.some((row) => row.entry.isComplete === false)) return false;
      this.publish();
      await Promise.allSettled([this.refreshQuestions(), this.refreshQueue()]);
      return true;
    } catch (error) {
      if (!controller.signal.aborted) current.observationBuffer = undefined;
      throw error;
    }
  }
  older() {
    return this.readHistory("older");
  }
  newer() {
    return this.readHistory("newer");
  }
  private readHistory(direction: "older" | "newer"): Promise<void> {
    if (this.historyRead) return this.historyRead;
    const conversation = this.state;
    if (conversation.status !== "ready") return Promise.resolve();
    if (direction === "older" && conversation.historyReloadRequired) return this.load().then(() => undefined);
    const cursor = conversation[direction];
    if (!cursor) return Promise.resolve();
    const controller = conversation.controller;
    conversation.historyLoading = direction;
    conversation.historyError = undefined;
    this.publish();
    const read = this.fetchHistory(direction, cursor, controller)
      .catch((error) => {
        if (conversation.controller !== controller || controller.signal.aborted) return;
        conversation.historyError = failure(error);
        throw error;
      })
      .finally(() => {
        if (this.historyRead !== read) return;
        this.historyRead = undefined;
        conversation.historyLoading = undefined;
        this.publish();
      });
    this.historyRead = read;
    return read;
  }
  private async fetchHistory(direction: "older" | "newer", cursor: string, controller: AbortController) {
    const conversation = this.state;
    const { response, values } = await this.readPage(
      direction === "older" ? "desc" : "asc",
      cursor,
      controller,
      [],
    );
    if (direction === "older") await this.coverTurns(values, controller);
    if (conversation[direction] !== cursor || conversation.controller !== controller) return;
    const next = optionalString(response.nextCursor);
    if (next === cursor) throw new Error("History cursor did not advance");
    if (!values.length) {
      conversation[direction] = next;
      const edge = direction === "older" ? this.pages[0] : this.pages.at(-1);
      if (edge) edge[direction] = next;
      if (direction === "newer" && next === null) await this.loadTail("window");
      return;
    }
    if (direction === "older") values.reverse();
    const incoming: HistoryPage = {
      ids: new Set(values.map((value) => value.item.id)),
      older: direction === "older" ? next : optionalString(response.backwardsCursor),
      newer: direction === "newer" ? next : optionalString(response.backwardsCursor),
    };
    const existingIds = new Set(conversation.rows.map((row) => row.entry.item.id));
    const freshIds = values.filter((value) => !existingIds.has(value.item.id));
    if (!freshIds.length) {
      for (const value of values) this.upsert(value, value.isComplete !== false);
      conversation[direction] = next;
      const edge = direction === "older" ? this.pages[0] : this.pages.at(-1);
      if (edge) edge[direction] = next;
      this.actions.reconcileReceipts(conversation);
      if (direction === "newer" && next === null) await this.loadTail("window");
      return;
    }
    if (direction === "older" && this.pages.at(-1)?.newer === null) {
      const tail = this.pages.at(-1);
      if (tail)
        tail.ids = new Set(
          conversation.rows
            .map((row) => row.entry.item.id)
            .filter((id) => !this.pages.slice(0, -1).some((page) => page.ids.has(id))),
        );
    }
    const previous = conversation.rows;
    this.rebuilding = true;
    if (direction === "older") {
      conversation.rows = [];
      conversation.bytes = 0;
    }
    for (const value of values)
      this.upsert(
        value,
        value.isComplete !== false,
        previous.find((row) => row.entry.item.id === value.item.id),
      );
    if (direction === "older") {
      const delivered = new Set(values.flatMap((value) => userSendIds(value.item)));
      for (const row of previous) {
        const { item } = row.entry;
        if (
          incoming.ids.has(item.id) ||
          (item.type === "userMessage" && item.clientId && delivered.has(item.clientId))
        )
          continue;
        conversation.rows.push(row);
      }
      conversation.bytes = conversation.rows.reduce((sum, row) => sum + row.bytes, 0);
      this.pages.unshift(incoming);
    } else this.pages.push(incoming);
    this.rebuilding = false;
    conversation[direction] = next;
    this.trimRows(direction);
    this.actions.reconcileReceipts(conversation);
    this.publish();
    if (direction === "newer" && next === null) await this.loadTail("window");
  }
  private async readPage(
    direction: "asc" | "desc",
    cursor: string | null,
    controller: AbortController,
    retained: Entry[],
  ) {
    let limit = 60;
    while (true) {
      controller.signal.throwIfAborted();
      const captured = await this.host.rpc.capture(
        "thread/items/list",
        {
          threadId: this.state.address.threadId,
          sortDirection: direction,
          limit,
          ...(cursor ? { cursor } : {}),
        },
        { signal: controller.signal },
      );
      controller.signal.throwIfAborted();
      if (this.state.controller !== controller || !this.actions.present(this))
        throw new DOMException("Canceled", "AbortError");
      const response = object(captured.value);
      const values = array(response.data, 100).map(entry);
      this.mergeEdits(values.flatMap((value) => value.rcTurnEdits ?? []));
      if (this.pageFits(values, retained)) return { response, values, receipt: captured.receipt };
      if (limit === 1) throw new Error("This history item exceeds the transcript capacity.");
      limit = Math.max(1, Math.floor(limit / 2));
    }
  }
  private pageFits(values: Entry[], retained: Entry[]) {
    const bytes = new Map(values.map((value) => [value.item.id, entrySize(value)]));
    for (const value of retained) bytes.set(value.item.id, entrySize(value));
    for (const row of this.state.rows) if (this.protected(row)) bytes.set(row.entry.item.id, row.bytes);
    return [...bytes.values()].reduce((sum, value) => sum + value, 0) <= 8 * 1024 * 1024;
  }
  async refreshQueue() {
    const conversation = this.state;
    const controller = conversation.controller;
    const read = ++conversation.queueRead;
    try {
      if (conversation.header.provider === "antigravity") {
        const status = this.host.antigravity;
        if (!status) return;
        if (!status.features.has("queue")) {
          conversation.queue = { status: "ready", value: { entries: [], hold: null } };
          this.publish();
          return;
        }
      }
      if (conversation.header.provider === "claude") {
        const supported = await this.actions.claudeQueue(this.host.host.id);
        if (
          controller.signal.aborted ||
          conversation.controller !== controller ||
          conversation.queueRead !== read
        )
          return;
        if (supported === undefined) return;
        if (!supported) {
          conversation.queue = { status: "ready", value: { entries: [], hold: null } };
          this.publish();
          return;
        }
      }
      const result = object(
        await this.host.rpc.call(
          "thread/queue/list",
          { threadId: conversation.address.threadId, limit: 50 },
          { signal: controller.signal },
        ),
      );
      if (
        controller.signal.aborted ||
        conversation.controller !== controller ||
        conversation.queueRead !== read
      )
        return;
      const hold = result.hold === undefined || result.hold === null ? null : object(result.hold).message;
      conversation.queue = {
        status: "ready",
        value: {
          entries: array(result.data, 50).map((value) => {
            const row = object(value);
            return {
              id: identifier(row.id),
              clientUserMessageId: identifier(row.clientUserMessageId),
              input: inputParts(row.input),
            };
          }),
          hold: typeof hold === "string" ? hold : null,
        },
      };
    } catch (error) {
      if (
        !controller.signal.aborted &&
        conversation.controller === controller &&
        conversation.queueRead === read
      )
        conversation.queue = { status: "failed", error: failure(error) };
      this.publish();
      return undefined;
    }
    const queue = conversation.queue.status === "ready" ? conversation.queue.value : undefined;
    if (queue) this.actions.reconcileReceipts(conversation);
    this.publish();
    return queue;
  }
  async deleteQueued(id: string) {
    const conversation = this.state;
    const result = object(
      await this.host.rpc.call("thread/queue/delete", {
        threadId: conversation.address.threadId,
        queuedSubmissionId: id,
      }),
    );
    if (typeof result.deleted !== "boolean") throw new Error("The queue deletion is unconfirmed");
    await this.refreshQueue();
    return result.deleted;
  }
  async refreshQuestions() {
    const conversation = this.state;
    if (!providerTraits(conversation.header.provider).asksAsyncQuestions) {
      conversation.questionRead += 1;
      conversation.questions = {
        status: "failed",
        error: `Canonical question inventory is unavailable for ${providerNames[conversation.header.provider]}.`,
      };
      this.publish();
      return;
    }
    const controller = conversation.controller;
    const read = ++conversation.questionRead;
    conversation.questions = { status: "loading" };
    this.publish();
    try {
      const value = await this.host.rpc.call(
        "conversation/questions/read",
        { queries: [{ threadId: conversation.address.threadId, itemIds: [] }] },
        { signal: controller.signal },
      );
      if (
        controller.signal.aborted ||
        conversation.controller !== controller ||
        conversation.questionRead !== read
      )
        return;
      const next = questions(value, conversation.address.threadId);
      conversation.questions = { status: "ready", value: next };
      this.actions.receiveQuestions(this.host, conversation.address.threadId, next);
    } catch (error) {
      if (
        !controller.signal.aborted &&
        conversation.controller === controller &&
        conversation.questionRead === read
      )
        conversation.questions = { status: "failed", error: failure(error) };
    }
    this.publish();
  }
  async dismissQuestion(record: QuestionRecord) {
    const conversation = this.state;
    if (conversation?.questions.status !== "ready") return;
    await this.host.rpc.call("conversation/question/dismiss", {
      threadId: conversation.address.threadId,
      itemId: record.itemId,
      expectedEpoch: conversation.questions.value.epoch,
      expectedRecordRevision: record.revision,
      mutationId: crypto.randomUUID(),
    });
    await this.refreshQuestions();
  }
  answerRequest(request: RequestCard, result: unknown) {
    const conversation = this.state;
    this.host.rpc.reply(request.id, result);
    conversation.requests = conversation.requests.filter((candidate) => candidate.id !== request.id);
    this.publish();
  }
  private upsert(
    value: Entry,
    complete: boolean,
    previous?: Row,
    delta?: string,
    livePrefix?: boolean,
    fallbacks?: readonly DictationDelivery[],
  ) {
    let dictationFallbacks = fallbacks ?? previous?.dictationFallbacks;
    let dictationRefs: readonly DictationReference[] | undefined;
    const conversation = this.state;
    if (value.item.type === "userMessage" && value.item.clientId) {
      const clientId = value.item.clientId;
      const sends = userSendIds(value.item);
      if (
        sends.length === 1 &&
        conversation.rows.some(({ entry }) => {
          const ids = userSendIds(entry.item);
          return ids.length > 1 && ids.includes(clientId);
        })
      )
        return;
      const refs = value.item.content.flatMap((part) =>
        part.type === "rcDictation" ? [{ uploadId: part.uploadId, sha256: part.sha256 }] : [],
      );
      if (refs.length) dictationRefs = refs;
      conversation.rows = conversation.rows.filter((row) => {
        const keep =
          row.entry.item.id === value.item.id ||
          row.entry.item.type !== "userMessage" ||
          !row.entry.item.clientId ||
          !sends.includes(row.entry.item.clientId);
        if (!keep) {
          conversation.bytes -= row.bytes;
          dictationFallbacks ??= row.dictationFallbacks;
          dictationRefs ??= row.dictationRefs;
        }
        return keep;
      });
    }
    const index = conversation.rows.findIndex((row) => row.entry.item.id === value.item.id);
    const old = index >= 0 ? conversation.rows[index] : previous;
    const revision = (old?.revision ?? 0) + 1;
    const bytes = delta !== undefined && old ? old.bytes + delta.length * 2 : entrySize(value);
    const row: Row = {
      steer: false,
      bytes,
      entry: value,
      revision,
      markdown: old?.markdown,
      dictationFallbacks: dictationFallbacks ?? old?.dictationFallbacks,
      dictationRefs:
        dictationRefs ??
        (value.item.type === "userMessage" &&
        value.item.clientId &&
        old?.entry.item.type === "userMessage" &&
        value.item.clientId === old.entry.item.clientId
          ? old.dictationRefs
          : undefined),
      livePrefix: livePrefix ?? (!complete && old?.livePrefix === true),
    };
    conversation.bytes += bytes - (index >= 0 ? (old?.bytes ?? 0) : 0);
    if (index >= 0) conversation.rows[index] = row;
    else conversation.rows.push(row);
    if (!this.rebuilding) this.trimRows();
    const text = source(value.item);
    if (text !== undefined) {
      if (delta !== undefined)
        this.renderer?.append(renderKey(conversation.address, value.item.id), delta, revision, text);
      else this.renderer?.update(renderKey(conversation.address, value.item.id), text, revision, complete);
    }
  }
  private protected(row: Row) {
    return (
      row.delivery === "sending" ||
      row.delivery === "uncertain" ||
      (row.steer && this.actions.receipts().has(row.entry.item.id))
    );
  }
  private async readTurns(cursor: string | null, controller: AbortController) {
    const response = object(
      await this.host.rpc.call(
        "thread/turns/list",
        {
          threadId: this.state.address.threadId,
          sortDirection: "desc",
          itemsView: "notLoaded",
          limit: 100,
          ...(cursor ? { cursor } : {}),
        },
        { signal: controller.signal },
      ),
    );
    controller.signal.throwIfAborted();
    const older = optionalString(response.nextCursor);
    if (cursor && older === cursor) throw new Error("Turn history cursor did not advance");
    const records = array(response.data, 100).map(object);
    const turns = records.flatMap((turn) => {
      const status = terminalTurn(turn);
      return status ? [[identifier(turn.id), status] as const] : [];
    });
    this.mergeSwitches(
      records.flatMap((turn) => {
        const change = turnSwitch(turn.rcSwitch);
        return change ? [[identifier(turn.id), change] as const] : [];
      }),
    );
    return { turns, older };
  }
  private async coverTurns(values: Entry[], controller: AbortController) {
    const missing = new Set(
      values.map((value) => value.turnId).filter((turnId) => !this.state.turns.has(turnId)),
    );
    for (let page = 0; page < turnMetadataPages && missing.size && this.turnsOlder; page++) {
      let read: Awaited<ReturnType<typeof this.readTurns>>;
      try {
        read = await this.readTurns(this.turnsOlder, controller);
      } catch {
        return;
      }
      if (this.state.controller !== controller) return;
      this.turnsOlder = read.older;
      this.mergeTurns(read.turns);
      for (const [turnId] of read.turns) missing.delete(turnId);
    }
  }
  private mergeSwitches(updates: readonly (readonly [string, TurnSwitch])[]) {
    if (!updates.length) return;
    const switches = new Map(this.state.switches);
    for (const [turnId, change] of updates) {
      switches.delete(turnId);
      switches.set(turnId, change);
    }
    for (const turnId of switches.keys()) {
      if (switches.size <= turnStatusLimit) break;
      switches.delete(turnId);
    }
    this.state.switches = switches;
  }
  private mergeEdits(updates: readonly TurnEdits[]) {
    const current = updates.filter((update) => {
      const known = this.state.edits.get(update.turnId);
      return !known || update.revision > known.revision;
    });
    if (!current.length) return false;
    const edits = new Map(this.state.edits);
    for (const update of current) {
      edits.delete(update.turnId);
      edits.set(update.turnId, update);
    }
    for (const turnId of edits.keys()) {
      if (edits.size <= turnStatusLimit) break;
      edits.delete(turnId);
    }
    this.state.edits = edits;
    return true;
  }
  private mergeTurns(
    updates: readonly (readonly [string, Omit<TurnStatus, "observedLive"> & { observedLive?: boolean }])[],
  ) {
    if (!updates.length) return;
    const turns = new Map(this.state.turns);
    for (const [turnId, update] of updates) {
      const observedLive = update.observedLive === true || turns.get(turnId)?.observedLive === true;
      turns.delete(turnId);
      turns.set(turnId, {
        status: update.status,
        ...(update.error === undefined ? {} : { error: update.error }),
        observedLive,
      });
    }
    for (const turnId of turns.keys()) {
      if (turns.size <= turnStatusLimit) break;
      turns.delete(turnId);
    }
    this.state.turns = turns;
  }
  private trimRows(direction: "older" | "newer" = "newer") {
    if (this.rebuilding) return;
    const conversation = this.state;
    while (conversation.rows.length > 240 || conversation.bytes > 8 * 1024 * 1024) {
      if (this.pages.length > 1) {
        const removed = direction === "older" ? this.pages.pop() : this.pages.shift();
        if (!removed) break;
        conversation.rows = conversation.rows.filter((row) => {
          if (
            !removed.ids.has(row.entry.item.id) ||
            this.protected(row) ||
            this.pages.some((page) => page.ids.has(row.entry.item.id))
          )
            return true;
          conversation.bytes -= row.bytes;
          this.renderer?.remove(renderKey(conversation.address, row.entry.item.id));
          return false;
        });
        conversation.older = this.pages[0]?.older ?? null;
        conversation.newer = this.pages.at(-1)?.newer ?? null;
        continue;
      }
      const index = conversation.rows.findIndex((row) => !this.protected(row));
      if (index < 0)
        throw new Error("Unconfirmed steer inputs exceed the transcript capacity. Restore one to its draft.");
      const [dropped] = conversation.rows.splice(index, 1);
      if (dropped) {
        conversation.bytes -= dropped.bytes;
        this.renderer?.remove(renderKey(conversation.address, dropped.entry.item.id));
        conversation.historyReloadRequired = true;
      }
    }
  }
  private restoreSteers(receipts: ReadonlyMap<string, SubmissionReceipt>) {
    const conversation = this.state;
    for (const [id, receipt] of receipts) {
      if (!receipt.steer || addressKey(receipt.address) !== addressKey(conversation.address)) continue;
      if (conversation.rows.some((row) => userSendIds(row.entry.item).includes(id))) continue;
      const value = receipt.steer.entry;
      const row: Row = {
        steer: true,
        bytes: entrySize(value),
        entry: value,
        revision: 1,
        delivery: receipt.steer.acknowledged ? "admitted" : "uncertain",
      };
      const ownTurn = conversation.rows.findLastIndex((candidate) => candidate.entry.turnId === value.turnId);
      const laterTurn = conversation.rows.find(
        (candidate) =>
          candidate.entry.turnId !== value.turnId &&
          (candidate.entry.turnId === conversation.activeTurnId ||
            (candidate.entry.startedAtMs !== null &&
              value.startedAtMs !== null &&
              candidate.entry.startedAtMs > value.startedAtMs)),
      )?.entry.turnId;
      const later = laterTurn
        ? conversation.rows.findIndex((candidate) => candidate.entry.turnId === laterTurn)
        : -1;
      conversation.rows.splice(
        ownTurn >= 0 ? ownTurn + 1 : later >= 0 ? later : conversation.rows.length,
        0,
        row,
      );
      conversation.bytes += row.bytes;
      this.trimRows();
    }
  }
  private reconcileSteers() {
    const conversation = this.state;
    if (conversation.activeTurnId === undefined) return;
    const finished = new Set(
      conversation.rows
        .filter(
          (row) => row.steer && row.delivery === "admitted" && row.entry.turnId !== conversation.activeTurnId,
        )
        .map((row) => row.entry.turnId),
    );
    for (const turnId of finished) this.finishSteers(turnId);
  }
  private finishSteers(turnId: string) {
    const conversation = this.state;
    conversation.rows = conversation.rows.map((row) =>
      row.steer && row.delivery === "admitted" && row.entry.turnId === turnId
        ? { ...row, delivery: "uncertain" }
        : row,
    );
  }

  markdownReady(id: string, result: MarkdownBlocks) {
    const separator = id.indexOf("\u0000");
    const address = decodeAddress(JSON.parse(id.slice(0, separator)));
    const conversation = this.state;
    if (!sameBinding(conversation.address, address)) return;
    const index = conversation.rows.findIndex((row) => row.entry.item.id === id.slice(separator + 1));
    const row = conversation.rows[index];
    if (!row || row.revision !== result.revision) return;
    conversation.rows[index] = { ...row, markdown: result };
    this.publish(true);
  }
  ingest(notification: Frame) {
    if (!notification.method) return;
    const params = object(notification.params ?? {});
    const conversation = this.state;
    const host = this.host;
    if (conversation?.observationBuffer && notification.id === undefined) {
      const buffer = conversation.observationBuffer;
      buffer.bytes += JSON.stringify(notification).length * 2;
      if (buffer.bytes > 4 * 1024 * 1024 || buffer.events.length >= 8192) {
        conversation.controller.abort();
        conversation.status = "failed";
        conversation.error = "Live catch-up exceeded its buffer. Refresh this conversation.";
        conversation.observationBuffer = undefined;
        this.publish();
        return;
      }
      buffer.events.push(notification);
      return;
    }
    if (
      conversation?.observationReceipt &&
      notification.receipt &&
      (notification.receipt.connection !== conversation.observationReceipt.connection ||
        notification.receipt.sequence <= conversation.observationReceipt.sequence)
    )
      return;
    const marker = notification.rcClaudeLive;
    const prefix = conversation?.claudeCheckpoint;
    if (
      marker &&
      prefix &&
      ((marker.epoch === prefix.epoch && marker.sequence <= prefix.sequence) ||
        (marker.epoch !== prefix.epoch && params.turnId === prefix.turnId))
    )
      return;
    if (notification.id !== undefined && conversation) {
      if (conversation.requests.length >= 32) throw new Error("Too many outstanding agent requests");
      conversation.requests = [
        ...conversation.requests.filter((value) => value.id !== notification.id),
        { id: notification.id, method: notification.method, params },
      ];
      this.publish();
      return;
    }
    if (
      notification.method === "thread/settings/updated" &&
      conversation.header.provider === "codex" &&
      !conversation.header.switching
    ) {
      const settings = object(params.threadSettings);
      const header = conversation.header;
      conversation.header = {
        ...header,
        model: typeof settings.model === "string" ? settings.model : header.model,
        reasoningEffort:
          typeof settings.effort === "string"
            ? (settings.effort as ConversationHeader["reasoningEffort"])
            : settings.effort === null
              ? null
              : header.reasoningEffort,
        extra: Object.hasOwn(settings, "serviceTier")
          ? { ...header.extra, serviceTier: optionalString(settings.serviceTier) }
          : header.extra,
      };
      this.actions.observeSettings(conversation, settings);
      this.publish();
      return;
    }
    if (["item/started", "item/completed"].includes(notification.method)) {
      const value = item(params.item);
      if (conversation.newer !== null) return;
      this.upsert(
        {
          turnId: identifier(params.turnId),
          item: value,
          startedAtMs: null,
          completedAtMs: notification.method === "item/completed" ? Date.now() : null,
          isComplete: notification.method === "item/completed",
        },
        notification.method === "item/completed",
        undefined,
        undefined,
        notification.method === "item/started",
      );
      this.actions.reconcileReceipts(conversation);
      this.publish();
    } else if (
      [
        "item/agentMessage/delta",
        "item/plan/delta",
        "item/reasoning/summaryTextDelta",
        "item/reasoning/textDelta",
        "item/commandExecution/outputDelta",
      ].includes(notification.method) &&
      typeof params.itemId === "string" &&
      typeof params.delta === "string"
    ) {
      const row = conversation.rows.find((row) => row.entry.item.id === params.itemId);
      if (!row || conversation.newer !== null) return;
      if (replaysFromGatewayHistory(conversation.header) && !row.livePrefix) return;
      const value = row.entry.item;
      let updated: Item = value;
      if (value.type === "agentMessage" || value.type === "plan")
        updated = { ...value, text: value.text + params.delta };
      else if (value.type === "commandExecution")
        updated = { ...value, aggregatedOutput: (value.aggregatedOutput ?? "") + params.delta };
      else if (value.type === "reasoning") {
        const field = notification.method.includes("summary") ? "summary" : "content";
        const values = [...value[field]];
        const index = Number(params.summaryIndex ?? params.contentIndex ?? 0);
        if (!Number.isInteger(index) || index < 0 || index >= 128)
          throw new Error("Reasoning segment exceeds limit");
        values[index] = (values[index] ?? "") + params.delta;
        updated = { ...value, [field]: values };
      }
      this.upsert({ ...row.entry, item: updated, isComplete: false }, false, undefined, params.delta);
      this.publish(true);
    } else if (notification.method === "turn/started") {
      this.hosts.beginActivityRead(host);
      conversation.activeTurnId = identifier(object(params.turn).id);
      const change = turnSwitch(object(params.turn).rcSwitch);
      if (change) this.mergeSwitches([[conversation.activeTurnId, change]]);
      if (conversation.turns.get(conversation.activeTurnId)?.status === "interrupted") {
        const turns = new Map(conversation.turns);
        turns.delete(conversation.activeTurnId);
        conversation.turns = turns;
      }
      this.publish();
    } else if (notification.method === "turn/completed") {
      this.hosts.beginActivityRead(host);
      const turn = object(params.turn);
      if (conversation.activeTurnId === turn.id) conversation.activeTurnId = null;
      if (turn.completedAt != null) {
        if (typeof turn.completedAt !== "number" || !Number.isSafeInteger(turn.completedAt))
          throw new Error("Invalid turn completion time");
        if (turn.completedAt > (conversation.header.lastTurnCompletedAt ?? -Infinity))
          conversation.header = { ...conversation.header, lastTurnCompletedAt: turn.completedAt };
      }
      this.finishSteers(identifier(turn.id));
      const status = terminalTurn(turn);
      if (status) this.mergeTurns([[identifier(turn.id), { ...status, observedLive: true }]]);
      conversation.requests = [];
      void this.refreshQueue();
      void this.refreshQuestions();
      this.publish();
    } else if (notification.method === "thread/tokenUsage/updated") {
      conversation.usage = threadTokenUsage(params.tokenUsage);
      this.publish(true);
    } else if (notification.method === "item/shellEdits") {
      const turnId = identifier(params.turnId);
      const index = conversation.rows.findLastIndex((row) => row.entry.turnId === turnId);
      const row = conversation.rows[index];
      if (!row) return;
      const updated = { ...row.entry, rcShellEdits: shellEdits(params.edits) };
      const bytes = entrySize(updated);
      conversation.bytes += bytes - row.bytes;
      conversation.rows[index] = { ...row, entry: updated, bytes };
      this.trimRows();
      this.publish();
    } else if (notification.method === "edits/updated") {
      if (this.mergeEdits([turnEdits(params.edits)])) this.publish();
    } else if (notification.method === "turn/diff/updated") {
      conversation.diff = string(params.diff);
      this.publish(true);
    } else if (notification.method === "turn/plan/updated") {
      conversation.plan = array(params.plan, 128).map((value) => {
        const step = object(value);
        return { step: string(step.step), status: string(step.status) };
      });
      this.publish(true);
    } else if (notification.method === "conversation/questions/changed") {
      conversation.questions = { status: "unread" };
      void this.refreshQuestions();
    } else if (notification.method === "thread/queue/changed") void this.refreshQueue();
    else if (notification.method === "error") {
      conversation.error = string(object(params.error).message);
      this.publish();
    }
  }
  cancel() {
    this.state.controller.abort();
  }
  dispose() {
    this.state.controller.abort();
    for (const row of this.state.rows)
      this.renderer?.remove(renderKey(this.state.address, row.entry.item.id));
    if (this.state.observation)
      void this.host.rpc
        .call("thread/subscription/close", { subscriptionId: this.state.observation })
        .catch(() => undefined);
  }
}

function terminalTurn(turn: Record<string, unknown>): Omit<TurnStatus, "observedLive"> | undefined {
  const status = turn.status;
  if (status !== "completed" && status !== "failed" && status !== "interrupted") return undefined;
  const error = turn.error == null ? undefined : optionalString(object(turn.error).message);
  return error ? { status, error } : { status };
}
