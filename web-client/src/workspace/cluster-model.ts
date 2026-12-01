import { array, identifier, object, string } from "../protocol/boundary";

export type ClusterReachability = "reachable" | "unreachable" | "unsupported" | "unknown";
export type ClusterMember = Readonly<{
  hostId: string;
  membership: string;
  name: string;
  state: "active" | "remove_pending" | "unknown";
  version?: string;
  reachability: ClusterReachability;
  load?: Readonly<{ cpuPercent?: number; memoryPressure?: string; activeAgents?: number }>;
}>;
export type ClusterListing = Readonly<{
  local: Readonly<{ hostId: string; name: string; version: string }>;
  members: readonly ClusterMember[];
}>;
export type ClusterPair = Readonly<{
  first: string;
  second: string;
  membership: string;
  operation: "join" | "remove";
  firstComplete: boolean;
  secondComplete: boolean;
  error?: string;
}>;
export type ClusterHost = Readonly<{
  id: string;
  name: string;
  call(method: string, params: unknown): Promise<unknown>;
}>;
export type ClusterSnapshot = Readonly<{
  listings: ReadonlyMap<string, ClusterListing>;
  failures: ReadonlyMap<string, string>;
  pairs: readonly ClusterPair[];
  running: ReadonlySet<string>;
  refreshing: boolean;
  persistenceFailure?: string;
  operationFailure?: string;
}>;

const pairsKey = "remotecoder.web.cluster.pairs.v1";
const maximumPairs = 256;
const readLimit = 3;
const oneOf = <T extends string>(value: unknown, values: readonly T[], fallback: T) =>
  values.includes(value as T) ? (value as T) : fallback;
const optionalNumber = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) ? value : undefined;

export function clusterListing(value: unknown): ClusterListing {
  const list = object(value);
  const local = object(list.self);
  return {
    local: { hostId: identifier(local.hostId), name: string(local.name), version: string(local.version) },
    members: array(list.members, 256).map((raw) => {
      const member = object(raw);
      const load = member.load == null ? undefined : object(member.load);
      return {
        hostId: identifier(member.hostId),
        membership: identifier(member.membership),
        name: string(member.name),
        state: oneOf(member.state, ["active", "remove_pending"] as const, "unknown"),
        version: typeof member.version === "string" ? member.version : undefined,
        reachability: oneOf(
          object(member.reachability).state,
          ["reachable", "unreachable", "unsupported"] as const,
          "unknown",
        ),
        load: load && {
          cpuPercent: optionalNumber(load.cpuPercent),
          memoryPressure: typeof load.memoryPressure === "string" ? load.memoryPressure : undefined,
          activeAgents: optionalNumber(load.activeAgents),
        },
      };
    }),
  };
}

function storedPairs(raw: string): ClusterPair[] {
  return array(JSON.parse(raw), maximumPairs).map((value) => {
    const pair = object(value);
    return {
      first: identifier(pair.first),
      second: identifier(pair.second),
      membership: identifier(pair.membership),
      operation: oneOf(pair.operation, ["join", "remove"] as const, "join"),
      firstComplete: pair.firstComplete === true,
      secondComplete: pair.secondComplete === true,
      error: typeof pair.error === "string" ? pair.error : undefined,
    };
  });
}

const complete = (pair: ClusterPair) => pair.firstComplete && pair.secondComplete;
const includes = (pair: ClusterPair, host: string) => pair.first === host || pair.second === host;
const failure = (error: unknown) => (error instanceof Error ? error.message : "The cluster operation failed");

export class ClusterModel {
  private listings = new Map<string, ClusterListing>();
  private failures = new Map<string, string>();
  private pairs: ClusterPair[] = [];
  private running = new Set<string>();
  private refreshing = false;
  private persistenceFailure?: string;
  private operationFailure?: string;
  private generation = 0;
  private current?: ClusterSnapshot;
  constructor(
    private readonly storage: Storage | undefined,
    private readonly publish: () => void,
  ) {
    try {
      const raw = storage?.getItem(pairsKey);
      if (raw) this.pairs = storedPairs(raw);
    } catch (error) {
      this.persistenceFailure = `Pending cluster operations could not be read: ${failure(error)}`;
    }
  }
  get snapshot(): ClusterSnapshot {
    this.current ??= {
      listings: new Map(this.listings),
      failures: new Map(this.failures),
      pairs: [...this.pairs],
      running: new Set(this.running),
      refreshing: this.refreshing,
      persistenceFailure: this.persistenceFailure,
      operationFailure: this.operationFailure,
    };
    return this.current;
  }
  gatewayId(hostId: string) {
    return this.listings.get(hostId)?.local.hostId;
  }
  isMember(gatewayId: string, anchor: string) {
    if (gatewayId === anchor) return true;
    const owner = [...this.listings.values()].find((listing) => listing.local.hostId === anchor);
    return owner?.members.some((member) => member.hostId === gatewayId && member.state === "active") ?? false;
  }
  async refresh(hosts: readonly ClusterHost[]) {
    const generation = ++this.generation;
    const ids = new Set(hosts.map((host) => host.id));
    for (const id of this.listings.keys()) if (!ids.has(id)) this.listings.delete(id);
    for (const id of this.failures.keys()) if (!ids.has(id)) this.failures.delete(id);
    this.refreshing = true;
    this.changed();
    const queue = [...hosts];
    await Promise.all(
      Array.from({ length: Math.min(readLimit, queue.length) }, async () => {
        for (let host = queue.shift(); host; host = queue.shift()) {
          const read = host;
          try {
            const listing = clusterListing(await read.call("cluster/list", { protocol: 1 }));
            if (generation !== this.generation) return;
            this.listings.set(read.id, listing);
            this.failures.delete(read.id);
          } catch (error) {
            if (generation !== this.generation) return;
            this.failures.set(read.id, failure(error));
          }
          this.changed();
        }
      }),
    );
    if (generation !== this.generation) return;
    this.refreshing = false;
    this.changed();
  }
  async join(gatewayId: string, anchor: string, hosts: readonly ClusterHost[]) {
    if (this.persistenceFailure) return;
    const owner = [...this.listings.values()].find((listing) => listing.local.hostId === anchor);
    const members = new Set([
      anchor,
      ...(owner?.members.filter((member) => member.state === "active").map((member) => member.hostId) ?? []),
    ]);
    for (const member of [...members].sort()) {
      if (member === gatewayId || this.isMember(gatewayId, member)) continue;
      const existing = this.pairs.find(
        (pair) =>
          includes(pair, gatewayId) && includes(pair, member) && pair.operation === "join" && !complete(pair),
      );
      const pair = existing ?? {
        first: member,
        second: gatewayId,
        membership: crypto.randomUUID().toLowerCase(),
        operation: "join" as const,
        firstComplete: false,
        secondComplete: false,
      };
      if (!existing) {
        if (!this.reservePair()) return;
        this.replace(pair);
      }
      await this.retry(pair.membership, hosts);
    }
    await this.refresh(hosts);
  }
  async remove(gatewayId: string, hosts: readonly ClusterHost[]) {
    if (this.persistenceFailure) return;
    const edges = new Map<string, ClusterPair>();
    for (const listing of this.listings.values()) {
      const owner = listing.local.hostId;
      for (const member of listing.members) {
        if (owner === member.hostId || (owner !== gatewayId && member.hostId !== gatewayId)) continue;
        edges.set(member.membership, {
          first: owner,
          second: member.hostId,
          membership: member.membership,
          operation: "remove",
          firstComplete: false,
          secondComplete: false,
        });
      }
    }
    for (const edge of [...edges.values()].sort((left, right) =>
      left.membership < right.membership ? -1 : 1,
    )) {
      const existing = this.pairs.find((pair) => pair.membership === edge.membership);
      if (!existing && !this.reservePair()) return;
      this.replace(existing?.operation === "remove" ? existing : edge);
    }
    for (const membership of edges.keys()) await this.retry(membership, hosts);
    await this.refresh(hosts);
  }
  async retry(membership: string, hosts: readonly ClusterHost[]) {
    let pair = this.pairs.find((entry) => entry.membership === membership);
    if (this.persistenceFailure || this.running.has(membership) || !pair) return;
    this.running.add(membership);
    this.changed();
    try {
      if (pair.operation === "join") {
        const first = this.connected(pair.first, hosts);
        const second = this.connected(pair.second, hosts);
        const issuedFirst = await this.issue(first, second, pair);
        const issuedSecond = await this.issue(second, first, pair);
        if (!pair.firstComplete) {
          await first.host.call("cluster/accept", accept(issuedSecond, second.name, pair.membership));
          pair = { ...pair, firstComplete: true };
          this.replace(pair);
        }
        if (!pair.secondComplete) {
          await second.host.call("cluster/accept", accept(issuedFirst, first.name, pair.membership));
          pair = { ...pair, secondComplete: true };
        }
        pair = { ...pair, error: undefined };
      } else {
        const errors: string[] = [];
        for (const side of ["first", "second"] as const) {
          const done = side === "first" ? "firstComplete" : "secondComplete";
          if (pair[done]) continue;
          try {
            const owner = this.connected(pair[side], hosts);
            const peer = side === "first" ? pair.second : pair.first;
            const receipt = object(
              await owner.host.call("cluster/remove", {
                protocol: 1,
                host: peer,
                membership: pair.membership,
              }),
            );
            if (receipt.hostId !== peer || receipt.membership !== pair.membership || receipt.removed !== true)
              throw new Error("The gateway's verified identity changed. Reconnect before joining.");
            pair = { ...pair, [done]: receipt.pending !== true };
            if (receipt.pending === true) errors.push(`Removal is pending on ${owner.name}. Retry.`);
            this.replace(pair);
          } catch (error) {
            errors.push(failure(error));
          }
        }
        pair = { ...pair, error: errors.length ? errors.join("\n") : undefined };
      }
    } catch (error) {
      pair = { ...pair, error: failure(error) };
    } finally {
      this.running.delete(membership);
    }
    this.replace(pair);
  }
  private async issue(
    issuer: { host: ClusterHost; name: string; gatewayId: string },
    peer: { name: string; gatewayId: string },
    pair: ClusterPair,
  ) {
    const issued = object(
      await issuer.host.call("cluster/issue", {
        protocol: 1,
        for: peer.gatewayId,
        name: peer.name,
        membership: pair.membership,
      }),
    );
    if (issued.host !== issuer.gatewayId || issued.membership !== pair.membership || issued.protocol !== 1)
      throw new Error("The gateway's verified identity changed. Reconnect before joining.");
    return issued;
  }
  private connected(gatewayId: string, hosts: readonly ClusterHost[]) {
    const host = hosts.find((entry) => this.gatewayId(entry.id) === gatewayId);
    const name =
      host?.name ??
      [...this.listings.values()]
        .flatMap((listing) => listing.members)
        .find((member) => member.hostId === gatewayId)?.name ??
      gatewayId;
    if (!host) throw new Error(`Add ${name} in Hosts, verify its identity, then retry.`);
    return { host, name, gatewayId };
  }
  private reservePair() {
    if (this.pairs.length >= maximumPairs) this.pairs = this.pairs.filter((pair) => !complete(pair));
    if (this.pairs.length >= maximumPairs) {
      this.operationFailure = "Finish the 256 pending cluster operations before starting another.";
      this.changed();
      return false;
    }
    this.operationFailure = undefined;
    return true;
  }
  private replace(pair: ClusterPair) {
    this.pairs = [
      ...this.pairs.filter(
        (entry) =>
          entry.membership !== pair.membership &&
          !(complete(entry) && includes(entry, pair.first) && includes(entry, pair.second)),
      ),
      pair,
    ];
    try {
      this.storage?.setItem(pairsKey, JSON.stringify(this.pairs));
    } catch (error) {
      this.persistenceFailure = `Pending cluster operations could not be saved: ${failure(error)}`;
    }
    this.changed();
  }
  private changed() {
    this.current = undefined;
    this.publish();
  }
}

function accept(issued: Record<string, unknown>, name: string, membership: string) {
  return {
    protocol: 1,
    host: issued.host,
    name,
    membership,
    pin: issued.pin,
    routes: issued.routes,
    credential: issued.credential,
  };
}
