import { conversationAddress } from "../execution-context";
import { providerForThread } from "../protocol/agent-provider";
import { type Address, addressKey, array, identifier, object, type Provider } from "../protocol/boundary";
import type { ConversationHeader } from "./conversation-header";
import { isDelegatedAgent } from "./conversation-header";
import type { ConversationMarks } from "./conversation-marks";
import { conversationTitle } from "./conversation-sidebar-projection";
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
const firstPaintHoldMs = 150;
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
  unsupportedHosts: readonly string[];
  partialHosts: readonly string[];
  failedMeaningHosts: readonly string[];
}>;
export type ConversationSearchSnapshot = Readonly<{
  active: boolean;
  painted: boolean;
  sections: readonly ConversationSearchSection[];
  status: ConversationSearchStatus;
}>;
export type ConversationSearchHost = Readonly<{
  state: HostState;
  marks: ConversationMarks | undefined;
}>;
export type SearchQuery = Readonly<{ terms: readonly string[]; text: string; meaningText: string }>;
type Candidate = Readonly<{ row: ConversationSearchRow; titleMatch: boolean; recency?: number }>;
type Identity = Readonly<{ gatewayId: string; keyword: boolean; meaning: boolean }>;
type MutableStatus = {
  searching: boolean;
  unansweredHosts: string[];
  unsupportedHosts: string[];
  partialHosts: string[];
  failedMeaningHosts: string[];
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

function newestFirst(candidates: readonly Candidate[]) {
  return candidates
    .map((candidate, index) => ({ candidate, index }))
    .sort((left, right) => {
      const a = left.candidate.recency;
      const b = right.candidate.recency;
      if (a !== undefined && b !== undefined && a !== b) return b - a;
      if (a !== undefined && b === undefined) return -1;
      if (a === undefined && b !== undefined) return 1;
      return left.index - right.index;
    })
    .map(({ candidate }) => candidate);
}

export function titleMatches(hosts: readonly ConversationSearchHost[], query: SearchQuery): Candidate[] {
  const showsHost = hosts.length > 1;
  const matches: Candidate[] = [];
  for (const { state, marks } of hosts)
    for (const header of state.threads) {
      if (isDelegatedAgent(header) || marks?.threads[header.id]?.purpose === "probe") continue;
      const title = conversationTitle(header, marks?.threads[header.id]?.pinName);
      if (!titleContainsEveryTerm(query, title)) continue;
      const address = conversationAddress(state.target, header.id);
      const recency = headerRecency(header);
      matches.push({
        row: {
          id: addressKey(address),
          address,
          openingAddress: address,
          section: "titles",
          headline: { kind: "title", text: title },
          recency,
          provider: providerForThread(header.id),
          folder: folder(header.cwd),
          hostName: showsHost ? state.host.name : undefined,
          additionalHitCount: 0,
        },
        titleMatch: true,
        recency,
      });
    }
  return newestFirst(matches).slice(0, retainedRows.titles);
}

function resolveHost(
  hostId: string,
  hosts: readonly ConversationSearchHost[],
  identities: ReadonlyMap<string, string>,
) {
  const matches = hosts.filter(
    ({ state }) => state.host.id === hostId || identities.get(state.host.id) === hostId,
  );
  return matches.length === 1 ? matches[0] : undefined;
}

export function keywordCandidates(
  value: unknown,
  hosts: readonly ConversationSearchHost[],
  identities: ReadonlyMap<string, string>,
  query: SearchQuery,
): { candidates: Candidate[]; truncated: boolean } {
  const response = object(value);
  if (response.schemaVersion !== 1) throw new Error("Unsupported conversation search response");
  const showsHost = hosts.length > 1;
  const candidates = array(response.conversations, keywordLimit).flatMap((value): Candidate[] => {
    const conversation = object(value);
    const host = resolveHost(identifier(conversation.hostId), hosts, identities);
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
    const agentThreadId =
      !titleMatch && hit && typeof hit.agentThreadId === "string" ? hit.agentThreadId : undefined;
    const address = conversationAddress(host.state.target, threadId);
    const recency = timestamp(conversation.lastAt);
    const hitCount = typeof conversation.hitCount === "number" ? conversation.hitCount : 0;
    return [
      {
        row: {
          id: addressKey(address),
          address,
          openingAddress: agentThreadId ? conversationAddress(host.state.target, agentThreadId) : address,
          section: titleMatch ? "titles" : "messages",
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
        titleMatch,
        recency,
      },
    ];
  });
  return { candidates, truncated: response.truncated === true };
}

export function meaningCandidates(
  value: unknown,
  hosts: readonly ConversationSearchHost[],
  identities: ReadonlyMap<string, string>,
): Candidate[] {
  const response = object(value);
  if (response.schemaVersion !== 1) throw new Error("Unsupported conversation search response");
  const showsHost = hosts.length > 1;
  return array(response.conversations, meaningLimit).flatMap((value): Candidate[] => {
    const conversation = object(value);
    const host = resolveHost(identifier(conversation.hostId), hosts, identities);
    const threadId = identifier(conversation.threadId);
    if (!host || host.marks?.threads[threadId]?.purpose === "probe") return [];
    const address = conversationAddress(host.state.target, threadId);
    const recency = timestamp(conversation.lastAt);
    return [
      {
        row: {
          id: addressKey(address),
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
        titleMatch: false,
        recency,
      },
    ];
  });
}

class Results {
  readonly rows: Record<SearchSectionKind, ConversationSearchRow[]> = {
    titles: [],
    messages: [],
    meaning: [],
  };
  private readonly listed = new Set<string>();
  private readonly sessionKeys = new Set<string>();
  admit(row: ConversationSearchRow) {
    if (this.listed.has(row.id) || (row.sessionKey !== undefined && this.sessionKeys.has(row.sessionKey)))
      return;
    this.listed.add(row.id);
    if (row.sessionKey !== undefined) this.sessionKeys.add(row.sessionKey);
    const rows = this.rows[row.section];
    if (rows.length < retainedRows[row.section]) rows.push(row);
  }
}

export function firstPaint(titles: readonly Candidate[], answer: readonly Candidate[]) {
  const results = new Results();
  const answered = answer.filter((candidate) => candidate.titleMatch);
  const ids = new Set(answered.map((candidate) => candidate.row.id));
  for (const candidate of newestFirst([...answered, ...titles.filter((title) => !ids.has(title.row.id))]))
    results.admit(candidate.row);
  for (const section of ["messages", "meaning"] as const)
    for (const candidate of answer) if (candidate.row.section === section) results.admit(candidate.row);
  return results;
}

const emptyStatus = (): MutableStatus => ({
  searching: false,
  unansweredHosts: [],
  unsupportedHosts: [],
  partialHosts: [],
  failedMeaningHosts: [],
});
const idle: ConversationSearchSnapshot = {
  active: false,
  painted: false,
  sections: [],
  status: emptyStatus(),
};

export function searchStatusSummary(status: ConversationSearchStatus) {
  const list = (names: readonly string[]) =>
    new Intl.ListFormat(undefined, { type: "conjunction" }).format(names);
  const parts: string[] = [];
  if (status.searching) parts.push("Searching…");
  if (status.partialHosts.length) parts.push(`Search incomplete on ${list(status.partialHosts)}`);
  if (status.failedMeaningHosts.length) parts.push(`By meaning failed on ${list(status.failedMeaningHosts)}`);
  if (status.unansweredHosts.length) parts.push(`No answer from ${list(status.unansweredHosts)}`);
  if (status.unsupportedHosts.length)
    parts.push(`${list(status.unsupportedHosts)} can't search messages yet`);
  return parts.length ? parts.join(" · ") : undefined;
}

export class ConversationSearch {
  private generation = 0;
  private controller?: AbortController;
  private timer?: ReturnType<typeof setTimeout>;
  private readonly identities = new WeakMap<HostState, Promise<Identity>>();
  private readonly revealed = new Set<SearchSectionKind>();
  private results?: Results;
  private status: MutableStatus = emptyStatus();
  private active = false;
  private value: ConversationSearchSnapshot = idle;
  constructor(
    private readonly hosts: () => readonly ConversationSearchHost[],
    private readonly publish: () => void,
  ) {}
  get snapshot() {
    return this.value;
  }
  setQuery(typed: string) {
    this.cancel();
    this.revealed.clear();
    this.results = undefined;
    this.status = emptyStatus();
    const query = searchQuery(typed);
    this.active = query !== undefined;
    if (!query) {
      this.commit();
      return;
    }
    this.status.searching = true;
    this.commit();
    const generation = this.generation;
    const controller = new AbortController();
    this.controller = controller;
    this.timer = setTimeout(() => {
      void this.collect(query, generation, controller.signal);
    }, debounceMs);
  }
  reveal(kind: SearchSectionKind) {
    this.revealed.add(kind);
    this.commit();
  }
  dispose() {
    this.cancel();
  }
  private cancel() {
    this.generation++;
    clearTimeout(this.timer);
    this.controller?.abort();
    this.controller = undefined;
  }
  private current(generation: number) {
    return generation === this.generation;
  }
  private identity(state: HostState): Promise<Identity> {
    let identity = this.identities.get(state);
    if (!identity) {
      identity = Promise.all([
        state.rpc.call("host/info", {}, { signal: state.controller.signal }),
        state.rpc.call("cluster/list", { protocol: 1 }, { signal: state.controller.signal }),
      ]).then(([info, cluster]) => {
        const capabilities = object(info);
        return {
          gatewayId: identifier(object(object(cluster).self).hostId),
          keyword: capabilities.conversationSearch === true,
          meaning: capabilities.conversationSearchByMeaning === true,
        };
      });
      identity.catch(() => this.identities.delete(state));
      this.identities.set(state, identity);
    }
    return identity;
  }
  private commit() {
    const results = this.results;
    this.value = {
      active: this.active,
      painted: results !== undefined,
      sections: results
        ? (["titles", "messages", "meaning"] as const).map((kind) => {
            const rows = results.rows[kind];
            const visible = this.revealed.has(kind) ? rows : rows.slice(0, visibleRows[kind]);
            return { kind, rows, visibleRows: visible, hiddenRowCount: rows.length - visible.length };
          })
        : [],
      status: {
        ...this.status,
        unansweredHosts: [...this.status.unansweredHosts],
        unsupportedHosts: [...this.status.unsupportedHosts],
        partialHosts: [...this.status.partialHosts],
        failedMeaningHosts: [...this.status.failedMeaningHosts],
      },
    };
    this.publish();
  }
  private async collect(query: SearchQuery, generation: number, signal: AbortSignal) {
    const hosts = this.hosts();
    const titles = titleMatches(hosts, query);
    const identities = new Map<string, string>();
    const pending = new Set<string>();
    let held: Candidate[] = [];
    const add = (list: string[], name: string) => {
      if (!list.includes(name)) list.push(name);
    };
    const settle = (request: string, answer?: readonly Candidate[], meaning = false) => {
      if (!this.current(generation)) return;
      pending.delete(request);
      this.status.searching = pending.size > 0;
      if (this.results) {
        for (const candidate of answer ?? []) this.results.admit(candidate.row);
      } else if (meaning && answer) held = [...held, ...answer];
      else if (answer || pending.size === 0) {
        this.results = firstPaint(titles, [...(answer ?? []), ...held]);
        held = [];
      }
      this.commit();
    };
    const requests: Promise<void>[] = [];
    for (const host of hosts) {
      const name = host.state.host.name;
      const keyword = `${host.state.host.id}:keyword`;
      const meaning = `${host.state.host.id}:meaning`;
      pending.add(keyword);
      pending.add(meaning);
      requests.push(
        (async () => {
          let identity: Identity;
          try {
            identity = await this.identity(host.state);
          } catch {
            if (!this.current(generation)) return;
            add(this.status.unansweredHosts, name);
            pending.delete(meaning);
            settle(keyword);
            return;
          }
          if (!this.current(generation)) return;
          identities.set(host.state.host.id, identity.gatewayId);
          if (!identity.meaning) pending.delete(meaning);
          await Promise.all([
            (async () => {
              if (!identity.keyword) {
                add(this.status.unsupportedHosts, name);
                settle(keyword);
                return;
              }
              try {
                const value = await host.state.rpc.call(
                  "sessions/conversations/search",
                  { query: query.text, limit: keywordLimit },
                  { signal: AbortSignal.any([signal, host.state.controller.signal]), timeout: 5000 },
                );
                if (!this.current(generation)) return;
                const answer = keywordCandidates(value, hosts, identities, query);
                if (answer.truncated) add(this.status.partialHosts, name);
                settle(keyword, answer.candidates);
              } catch {
                if (!this.current(generation)) return;
                add(this.status.unansweredHosts, name);
                settle(keyword);
              }
            })(),
            (async () => {
              if (!identity.meaning) return;
              await new Promise((resolve) => setTimeout(resolve, meaningDebounceMs - debounceMs));
              if (!this.current(generation)) return;
              try {
                const value = await host.state.rpc.call(
                  "sessions/conversations/searchByMeaning",
                  { query: query.meaningText, limit: meaningLimit },
                  { signal: AbortSignal.any([signal, host.state.controller.signal]), timeout: 10000 },
                );
                if (!this.current(generation)) return;
                settle(meaning, meaningCandidates(value, hosts, identities), true);
              } catch {
                if (!this.current(generation)) return;
                add(this.status.failedMeaningHosts, name);
                settle(meaning, undefined, true);
              }
            })(),
          ]);
        })(),
      );
    }
    if (!pending.size) {
      this.results = firstPaint(titles, []);
      this.status.searching = false;
      this.commit();
      return;
    }
    setTimeout(() => {
      if (!this.current(generation) || this.results) return;
      this.results = firstPaint(titles, held);
      held = [];
      this.commit();
    }, firstPaintHoldMs);
    await Promise.allSettled(requests);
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
    !status.unsupportedHosts.length &&
    !status.partialHosts.length &&
    !status.failedMeaningHosts.length
  );
}

export function additionalHitLabel(count: number) {
  if (count <= 0) return undefined;
  return count > 9 ? "9+ more" : `+${count} more`;
}
