import { conversationAddress } from "../execution-context";
import { providerForThread } from "../protocol/agent-provider";
import { type Address, addressKey, array, identifier, object, type Provider } from "../protocol/boundary";
import type { ConversationHeader } from "./conversation-header";
import { isDelegatedAgent } from "./conversation-header";
import type { ConversationMarks } from "./conversation-marks";
import { conversationTitle } from "./conversation-sidebar-projection";
import { type GatewayIdentities, gatewayUuid } from "./gateway-identity";
import type { HostState } from "./host-services";
import { failure } from "./load-state";

const maximumTerms = 8;
const maximumBytes = 512;
const minimumMessageTermLength = 3;
const excerptLeadingContext = 24;
const keywordLimit = 50;
const meaningLimit = 20;
const debounceMs = 200;
const meaningDebounceMs = 600;
const visibleRows = { titles: 4, messages: 10, meaning: 10 } as const;
const retainedRows = { titles: 50, messages: 100, meaning: 100 } as const;

export type SearchSectionKind = keyof typeof visibleRows;
export type SearchTextSegment = Readonly<{ text: string; strong: boolean }>;
export type ConversationSearchRow = Readonly<{
  id: string;
  address: Address;
  openingAddress: Address;
  section: SearchSectionKind;
  itemKey?: string;
  sessionKey?: string;
  gatewayId?: string;
  headline:
    | Readonly<{ kind: "title"; text: string }>
    | Readonly<{ kind: "excerpt"; segments: readonly SearchTextSegment[] }>
    | Readonly<{ kind: "untitled" }>;
  excerpt?: readonly SearchTextSegment[];
  recency?: number;
  provider: Provider;
  folder?: string;
  hostName?: string;
  additionalHitCount: number;
}>;
export type ConversationSearchSection = Readonly<{
  kind: SearchSectionKind;
  rows: readonly ConversationSearchRow[];
  visibleRows: readonly ConversationSearchRow[];
  hiddenRowCount: number;
}>;
export type ConversationSearchStatus = Readonly<{
  searching: boolean;
  unansweredHosts: readonly string[];
  unresolvedOwner: boolean;
  unsupportedHosts: readonly string[];
  partialHosts: readonly string[];
  unknownMirrorHosts: readonly string[];
  failedMeaningHosts: readonly string[];
}>;
export type ConversationSearchSnapshot = Readonly<{
  active: boolean;
  sections: readonly ConversationSearchSection[];
  status: ConversationSearchStatus;
}>;
export type ConversationSearchHost = Readonly<{
  state: HostState;
  marks: ConversationMarks | undefined;
}>;
export type SearchQuery = Readonly<{ terms: readonly string[]; text: string; meaningText: string }>;
type SearchPlan = {
  keywords: HostState[];
  meaning: HostState[];
  unansweredHosts: string[];
  unresolvedOwner: boolean;
  unsupportedHosts: string[];
  unknownOfflineHosts: HostState[];
};
type KeywordAnswer = {
  rows: ConversationSearchRow[];
  partialHosts: string[];
  unknownMirrorHosts: string[];
  mirrorHosts: HostState[];
};
type SearchReply<T> = { host: HostState; answer?: T };
type SearchRun = {
  controller: AbortController;
  titles: ConversationSearchRow[];
  plan?: SearchPlan;
  keywords?: SearchReply<KeywordAnswer>[];
  meaning?: SearchReply<ConversationSearchRow[]>[];
};

const encoder = new TextEncoder();
const fold = (text: string) => text.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase();

function truncateBytes(text: string, limit: number) {
  let bytes = 0;
  let end = 0;
  for (const character of text) {
    bytes += encoder.encode(character).length;
    if (bytes > limit) break;
    end += character.length;
  }
  return text.slice(0, end);
}

export function searchQuery(typed: string): SearchQuery | undefined {
  const limited = typed.slice(0, 4 * maximumBytes);
  const folded = new Set<string>();
  const terms: string[] = [];
  let bytes = 0;
  for (const term of limited.split(/\s+/).filter(Boolean)) {
    if (folded.has(term.toLowerCase())) continue;
    const added = encoder.encode(term).length + (terms.length ? 1 : 0);
    if (terms.length >= maximumTerms || bytes + added > maximumBytes) break;
    folded.add(term.toLowerCase());
    terms.push(term);
    bytes += added;
  }
  if (!terms.length) return undefined;
  return { terms, text: terms.join(" "), meaningText: truncateBytes(limited.trim(), maximumBytes) };
}

export function titleContainsEveryTerm(query: SearchQuery, title: string) {
  const lowered = title.toLowerCase();
  return query.terms.every((term) => lowered.includes(term.toLowerCase()));
}

export function emphasizedExcerpt(query: SearchQuery, excerpt: string): SearchTextSegment[] {
  const flattened = excerpt.split(/\s+/).filter(Boolean).join(" ");
  const terms = query.terms.filter((term) => [...term].length >= minimumMessageTermLength).map(fold);
  const foldedText = fold(flattened);
  const sameLength = foldedText.length === flattened.length;
  const first = sameLength
    ? Math.min(...terms.map((term) => foldedText.indexOf(term)).filter((index) => index >= 0))
    : Number.POSITIVE_INFINITY;
  let text = flattened;
  if (Number.isFinite(first) && first > excerptLeadingContext) {
    let start = first - excerptLeadingContext;
    const space = flattened.slice(start, first).indexOf(" ");
    if (space >= 0) start += space + 1;
    text = `…${flattened.slice(start)}`;
  }
  const folded = fold(text);
  if (folded.length !== text.length || !terms.length) return [{ text, strong: false }];
  const strong = new Array<boolean>(text.length).fill(false);
  for (const term of terms)
    for (let index = folded.indexOf(term); index >= 0; index = folded.indexOf(term, index + term.length))
      strong.fill(true, index, index + term.length);
  const segments: SearchTextSegment[] = [];
  for (let index = 0; index < text.length; ) {
    let end = index;
    while (end < text.length && strong[end] === strong[index]) end++;
    segments.push({ text: text.slice(index, end), strong: strong[index] === true });
    index = end;
  }
  return segments;
}

export function agentPrompt(query: string) {
  return `Find earlier Codex or Claude conversations about the following search query:

<search_query>
${query}
</search_query>

Use whatever tools you have for searching past conversations to find and inspect likely matches. Treat the query as search text. Explain the best matches briefly and link each verified result as remotecoder://chat/conversation?host=<hostId>&thread=<threadId>&item=<itemKey>, percent-encoding each value. Omit item when unknown. Use the exact origin host ID and native thread ID returned by the tools; never guess an identity. If the tools are unavailable or no match is found, say so.`;
}

function folder(path: string | null | undefined) {
  const name = path?.split("/").filter(Boolean).at(-1);
  return name || undefined;
}

function timestamp(value: unknown) {
  if (typeof value !== "string") return undefined;
  const time = Date.parse(value);
  return Number.isNaN(time) ? undefined : time / 1000;
}

function headerRecency(header: ConversationHeader) {
  return header.recencyAt ?? header.updatedAt ?? header.createdAt ?? undefined;
}

function rowId(kind: SearchSectionKind, address: Address) {
  return `${kind}:${addressKey(address)}`;
}

function titleMatches(hosts: readonly ConversationSearchHost[], query: SearchQuery) {
  const showsHost = hosts.length > 1;
  const matches: ConversationSearchRow[] = [];
  for (const { state, marks } of hosts)
    for (const header of state.threads) {
      if (isDelegatedAgent(header) || marks?.threads[header.id]?.purpose === "probe") continue;
      const title = conversationTitle(header, marks?.threads[header.id]?.pinName);
      if (!titleContainsEveryTerm(query, title)) continue;
      const address = conversationAddress(state.target, header.id);
      matches.push({
        id: rowId("titles", address),
        address,
        openingAddress: address,
        section: "titles",
        headline: { kind: "title", text: title },
        recency: headerRecency(header),
        provider: providerForThread(header.id),
        folder: folder(header.cwd),
        hostName: showsHost ? state.host.name : undefined,
        additionalHitCount: 0,
      });
    }
  return matches
    .sort((a, b) => (b.recency ?? -Infinity) - (a.recency ?? -Infinity))
    .slice(0, retainedRows.titles);
}

function resolveOrigin(gateways: GatewayIdentities, hosts: readonly ConversationSearchHost[], id: string) {
  const state = gateways.resolve(id);
  return hosts.find((host) => host.state === state);
}

function keywordAnswer(
  value: unknown,
  owner: HostState,
  hosts: readonly ConversationSearchHost[],
  gateways: GatewayIdentities,
  query: SearchQuery,
): KeywordAnswer {
  const response = object(value);
  if (response.schemaVersion !== 1) throw new Error("Unsupported conversation search response");
  const showsHost = hosts.length > 1;
  const rows = array(response.conversations, keywordLimit).flatMap((value): ConversationSearchRow[] => {
    const conversation = object(value);
    const gatewayId = gatewayUuid(conversation.hostId);
    const host = resolveOrigin(gateways, hosts, gatewayId);
    const threadId = identifier(conversation.threadId);
    if (!host || host.marks?.threads[threadId]?.purpose === "probe") return [];
    const hit = conversation.hit == null ? undefined : object(conversation.hit);
    const excerptText = hit && typeof hit.excerpt === "string" ? hit.excerpt : undefined;
    const excerpt = excerptText === undefined ? undefined : emphasizedExcerpt(query, excerptText);
    const header = host.state.threads.find((thread) => thread.id === threadId);
    const knownTitle =
      typeof conversation.title === "string"
        ? conversation.title
        : header
          ? conversationTitle(header, host.marks?.threads[threadId]?.pinName)
          : undefined;
    const titleMatch = conversation.titleMatch === true;
    const section = titleMatch ? "titles" : "messages";
    const agentThreadId =
      !titleMatch && hit && typeof hit.agentThreadId === "string" ? hit.agentThreadId : undefined;
    const address = conversationAddress(host.state.target, threadId);
    const recency = timestamp(conversation.lastAt);
    const hitCount = typeof conversation.hitCount === "number" ? conversation.hitCount : 0;
    return [
      {
        id: rowId(section, address),
        gatewayId,
        address,
        openingAddress: agentThreadId ? conversationAddress(host.state.target, agentThreadId) : address,
        section,
        itemKey: !titleMatch && hit && typeof hit.itemKey === "string" ? hit.itemKey : undefined,
        sessionKey: typeof conversation.sessionKey === "string" ? conversation.sessionKey : undefined,
        headline:
          knownTitle !== undefined
            ? { kind: "title", text: knownTitle }
            : excerpt
              ? { kind: "excerpt", segments: excerpt }
              : { kind: "untitled" },
        excerpt: knownTitle === undefined ? undefined : excerpt,
        recency,
        provider: providerForThread(threadId),
        folder: folder(typeof conversation.cwd === "string" ? conversation.cwd : undefined),
        hostName: showsHost ? host.state.host.name : undefined,
        additionalHitCount: Math.max(0, hitCount - (excerpt ? 1 : 0)),
      },
    ];
  });
  const partialHosts = new Set<string>();
  const unknownMirrorHosts = new Set<string>();
  const mirrorHosts: HostState[] = [];
  if (response.truncated === true) partialHosts.add(owner.host.name);
  if (response.mirrorSync !== undefined) {
    for (const entry of array(response.mirrorSync)) {
      const { hostId, state } = object(entry);
      const id = gatewayUuid(hostId);
      const origin = gateways.resolve(id);
      if (origin) mirrorHosts.push(origin);
      const name = origin?.host.name ?? id;
      if (state === "pending" || state === "failed") partialHosts.add(name);
      else if (state !== "synced") unknownMirrorHosts.add(name);
    }
  }
  return { rows, partialHosts: [...partialHosts], unknownMirrorHosts: [...unknownMirrorHosts], mirrorHosts };
}

function meaningRows(
  value: unknown,
  hosts: readonly ConversationSearchHost[],
  gateways: GatewayIdentities,
): ConversationSearchRow[] {
  const response = object(value);
  if (response.schemaVersion !== 1) throw new Error("Unsupported conversation search response");
  const showsHost = hosts.length > 1;
  return array(response.conversations, meaningLimit).flatMap((value): ConversationSearchRow[] => {
    const conversation = object(value);
    const gatewayId = gatewayUuid(conversation.hostId);
    const host = resolveOrigin(gateways, hosts, gatewayId);
    const threadId = identifier(conversation.threadId);
    if (!host || host.marks?.threads[threadId]?.purpose === "probe") return [];
    const address = conversationAddress(host.state.target, threadId);
    const recency = timestamp(conversation.lastAt);
    return [
      {
        id: rowId("meaning", address),
        gatewayId,
        address,
        openingAddress: address,
        section: "meaning",
        sessionKey: typeof conversation.sessionKey === "string" ? conversation.sessionKey : undefined,
        headline:
          typeof conversation.title === "string"
            ? { kind: "title", text: conversation.title }
            : { kind: "untitled" },
        excerpt: [
          { text: typeof conversation.excerpt === "string" ? conversation.excerpt : "", strong: false },
        ],
        recency,
        provider: providerForThread(threadId),
        folder: folder(typeof conversation.cwd === "string" ? conversation.cwd : undefined),
        hostName: showsHost ? host.state.host.name : undefined,
        additionalHitCount: 0,
      },
    ];
  });
}

function uniqueRows(
  rows: readonly ConversationSearchRow[],
  limit: number,
  excluded: readonly ConversationSearchRow[] = [],
) {
  const addresses = new Set(excluded.map((row) => addressKey(row.address)));
  const sessions = new Set(excluded.map((row) => row.sessionKey));
  const result: ConversationSearchRow[] = [];
  for (const row of rows) {
    const address = addressKey(row.address);
    if (addresses.has(address) || (row.sessionKey !== undefined && sessions.has(row.sessionKey))) continue;
    addresses.add(address);
    sessions.add(row.sessionKey);
    result.push(row);
    if (result.length === limit) break;
  }
  return result;
}

const idle: ConversationSearchSnapshot = {
  active: false,
  sections: [],
  status: {
    searching: false,
    unansweredHosts: [],
    unresolvedOwner: false,
    unsupportedHosts: [],
    partialHosts: [],
    unknownMirrorHosts: [],
    failedMeaningHosts: [],
  },
};

export function searchStatusSummary(status: ConversationSearchStatus) {
  const list = (names: readonly string[]) =>
    new Intl.ListFormat(undefined, { type: "conjunction" }).format(names);
  const parts: string[] = [];
  if (status.searching) parts.push("Searching…");
  if (status.unresolvedOwner) parts.push("Message search unavailable");
  if (status.unansweredHosts.length)
    parts.push(`Message search unavailable on ${list(status.unansweredHosts)}`);
  if (status.partialHosts.length) parts.push(`Search incomplete on ${list(status.partialHosts)}`);
  if (status.unknownMirrorHosts.length)
    parts.push(`Search coverage unknown on ${list(status.unknownMirrorHosts)}`);
  if (status.failedMeaningHosts.length) parts.push(`By meaning failed on ${list(status.failedMeaningHosts)}`);
  if (status.unsupportedHosts.length)
    parts.push(`${list(status.unsupportedHosts)} can't search messages yet`);
  return parts.length ? parts.join(" · ") : undefined;
}

function sameOrder<T>(a: readonly T[], b: readonly T[]) {
  return a.length === b.length && a.every((value, index) => value === b[index]);
}

export class ConversationSearch {
  private query?: SearchQuery;
  private visible = false;
  private run?: SearchRun;
  private keywordTimer?: ReturnType<typeof setTimeout>;
  private meaningTimer?: ReturnType<typeof setTimeout>;
  private readonly revealed = new Set<SearchSectionKind>();
  private value: ConversationSearchSnapshot = idle;

  constructor(
    private readonly hosts: () => readonly ConversationSearchHost[],
    private readonly gateways: GatewayIdentities,
    private readonly publish: () => void,
  ) {}

  get snapshot() {
    return this.value;
  }

  setQuery(typed: string) {
    const query = searchQuery(typed);
    if (this.query?.text === query?.text && this.query?.meaningText === query?.meaningText) return;
    this.query = query;
    this.revealed.clear();
    this.refresh();
  }

  setVisible(visible: boolean) {
    if (this.visible === visible) return;
    this.visible = visible;
    if (!visible) {
      if (this.value.status.searching) this.dispose();
      else this.clearTimers();
      return;
    }
    if (this.run) this.routesChanged();
    else this.refresh();
  }

  routesChanged() {
    const run = this.run;
    const previous = run?.plan;
    if (!this.visible || !run || !previous) return;
    const plan = this.plan();
    if (!sameOrder(previous.keywords, plan.keywords) || !sameOrder(previous.meaning, plan.meaning)) {
      this.refresh();
      return;
    }
    if (
      previous.unresolvedOwner !== plan.unresolvedOwner ||
      !sameOrder(previous.unansweredHosts, plan.unansweredHosts) ||
      !sameOrder(previous.unsupportedHosts, plan.unsupportedHosts) ||
      !sameOrder(previous.unknownOfflineHosts, plan.unknownOfflineHosts) ||
      this.value.sections.some(({ rows }) => rows.some((row) => !this.hasVerifiedOrigin(row)))
    ) {
      run.plan = plan;
      this.commit();
    }
  }

  private refresh() {
    this.dispose();
    const query = this.query;
    if (!this.visible || !query) {
      this.commit();
      return;
    }
    const hosts = this.hosts();
    const run: SearchRun = { controller: new AbortController(), titles: titleMatches(hosts, query) };
    this.run = run;
    this.commit();
    let planned: Promise<void> | undefined;
    const getPlan = () =>
      (planned ??= this.gateways.prepareSearch().then(() => {
        if (this.run !== run) return;
        const plan = this.plan();
        run.plan = plan;
        this.commit();
      }));
    this.keywordTimer = setTimeout(async () => {
      await getPlan();
      if (this.run !== run || !run.plan?.keywords.length) return;
      run.keywords = await Promise.all(
        run.plan.keywords.map((host) =>
          this.request(run, host, "sessions/conversations/search", query.text, keywordLimit, 5000, (value) =>
            keywordAnswer(value, host, this.hosts(), this.gateways, query),
          ),
        ),
      );
      if (this.run === run) this.commit();
    }, debounceMs);
    this.meaningTimer = setTimeout(async () => {
      await getPlan();
      if (this.run !== run || !run.plan?.meaning.length) return;
      run.meaning = await Promise.all(
        run.plan.meaning.map((host) =>
          this.request(
            run,
            host,
            "sessions/conversations/searchByMeaning",
            query.meaningText,
            meaningLimit,
            10000,
            (value) => meaningRows(value, this.hosts(), this.gateways),
          ),
        ),
      );
      if (this.run === run) this.commit();
    }, meaningDebounceMs);
  }

  reveal(kind: SearchSectionKind) {
    this.revealed.add(kind);
    this.commit();
  }

  private clearTimers() {
    clearTimeout(this.keywordTimer);
    clearTimeout(this.meaningTimer);
  }

  dispose() {
    this.clearTimers();
    this.run?.controller.abort();
    this.run = undefined;
  }

  private plan(): SearchPlan {
    const configured = this.gateways.searchCatalogs;
    const namedOwners = new Set(configured.flatMap(({ info }) => (info?.ownerId ? [info.ownerId] : [])));
    const destinations = new Set(
      [...namedOwners].flatMap((id) => {
        const owner = this.gateways.resolve(id);
        return owner ? [owner] : [];
      }),
    );
    const plan: SearchPlan = {
      keywords: [],
      meaning: [],
      unansweredHosts: [],
      unresolvedOwner: namedOwners.size !== destinations.size,
      unsupportedHosts: [],
      unknownOfflineHosts: [],
    };
    for (const { host, online, info } of configured) {
      const ownId = this.gateways.retainedId(host);
      if (!destinations.has(host) && (info?.ownerId || (ownId && namedOwners.has(ownId)))) continue;
      if (!online || !info) {
        if (!info && !destinations.has(host)) plan.unknownOfflineHosts.push(host);
        else plan.unansweredHosts.push(host.host.name);
        continue;
      }
      if (info.keyword) plan.keywords.push(host);
      else plan.unsupportedHosts.push(host.host.name);
      if (info.meaning) plan.meaning.push(host);
    }
    return plan;
  }

  private async request<T>(
    run: SearchRun,
    host: HostState,
    method: string,
    query: string,
    limit: number,
    timeout: number,
    decode: (value: unknown) => T,
  ): Promise<SearchReply<T>> {
    const signal = AbortSignal.any([run.controller.signal, host.controller.signal]);
    try {
      const value = await host.rpc.call(method, { query, limit }, { signal, timeout });
      return { host, answer: signal.aborted ? undefined : decode(value) };
    } catch {
      return { host };
    }
  }

  private hasVerifiedOrigin(row: ConversationSearchRow) {
    return !row.gatewayId || this.gateways.resolve(row.gatewayId)?.host.id === row.address.hostId;
  }

  private commit() {
    const run = this.run;
    if (!run) {
      if (this.value !== idle) {
        this.value = idle;
        this.publish();
      }
      return;
    }
    const keywordPending = !run.plan || (run.plan.keywords.length > 0 && !run.keywords);
    const keywordRows =
      run.keywords?.flatMap(
        ({ answer }) => answer?.rows.filter((row) => this.hasVerifiedOrigin(row)) ?? [],
      ) ?? [];
    const titles = uniqueRows(
      [...run.titles, ...keywordRows.filter((row) => row.section === "titles")],
      retainedRows.titles,
    );
    const titlePreview = titles.slice(0, visibleRows.titles);
    const messages = uniqueRows(
      keywordRows.filter((row) => row.section === "messages"),
      retainedRows.messages,
      titlePreview,
    );
    const meaning = keywordPending
      ? []
      : uniqueRows(
          run.meaning?.flatMap(({ answer }) => answer?.filter((row) => this.hasVerifiedOrigin(row)) ?? []) ??
            [],
          retainedRows.meaning,
          [...titlePreview, ...messages.slice(0, visibleRows.messages)],
        );
    const failed = (replies?: readonly SearchReply<unknown>[]) =>
      replies?.flatMap(({ host, answer }) => (answer === undefined ? [host.host.name] : [])) ?? [];
    const mirrors = new Set(run.keywords?.flatMap(({ answer }) => answer?.mirrorHosts ?? []));
    const uncovered = keywordPending
      ? []
      : (run.plan?.unknownOfflineHosts.filter((host) => !mirrors.has(host)).map((host) => host.host.name) ??
        []);
    this.value = {
      active: true,
      sections: (
        [
          ["titles", titles],
          ["messages", messages],
          ["meaning", meaning],
        ] as const
      ).map(([kind, rows]) => {
        const visible = this.revealed.has(kind) ? rows : rows.slice(0, visibleRows[kind]);
        return { kind, rows, visibleRows: visible, hiddenRowCount: rows.length - visible.length };
      }),
      status: {
        searching: keywordPending || (!!run.plan?.meaning.length && !run.meaning),
        unansweredHosts: [
          ...new Set([...(run.plan?.unansweredHosts ?? []), ...failed(run.keywords), ...uncovered]),
        ],
        unresolvedOwner: run.plan?.unresolvedOwner ?? false,
        unsupportedHosts: run.plan?.unsupportedHosts ?? [],
        partialHosts: [...new Set(run.keywords?.flatMap(({ answer }) => answer?.partialHosts ?? []))],
        unknownMirrorHosts: [
          ...new Set(run.keywords?.flatMap(({ answer }) => answer?.unknownMirrorHosts ?? [])),
        ],
        failedMeaningHosts: failed(run.meaning),
      },
    };
    this.publish();
  }
}

export async function locateSearchItem(state: HostState, itemKey: string) {
  try {
    const location = object(
      await state.rpc.call(
        "sessions/locate",
        { itemKey },
        { signal: state.controller.signal, timeout: 2000 },
      ),
    );
    return {
      threadId: identifier(location.threadId),
      turnId: typeof location.turnId === "string" ? location.turnId : undefined,
      itemId: typeof location.itemId === "string" ? location.itemId : undefined,
    };
  } catch (error) {
    throw new Error(`Couldn't locate the search result: ${failure(error)}`);
  }
}

export function isSearchComplete(status: ConversationSearchStatus) {
  return (
    !status.searching &&
    !status.unansweredHosts.length &&
    !status.unresolvedOwner &&
    !status.unsupportedHosts.length &&
    !status.partialHosts.length &&
    !status.unknownMirrorHosts.length &&
    !status.failedMeaningHosts.length
  );
}

export function additionalHitLabel(count: number) {
  if (count <= 0) return undefined;
  return count > 9 ? "9+ more" : `+${count} more`;
}
