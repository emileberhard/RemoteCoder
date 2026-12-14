import { identifier, object } from "../protocol/boundary";
import type { HostState } from "./host-services";

const storageKey = "rc.web.gateway-identities.v1";
const maximumHosts = 12;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function gatewayUuid(value: unknown) {
  if (typeof value !== "string" || !uuid.test(value)) throw new Error("Invalid gateway UUID");
  return value.toLowerCase();
}

type SearchInfo = Readonly<{
  ownerId?: string;
  keyword: boolean;
  meaning: boolean;
}>;

type SearchGateway = {
  host: HostState;
  info?: SearchInfo;
  online: boolean;
  read?: Promise<void>;
};

type Identity = readonly [url: string, gatewayId: string];

export class GatewayIdentities {
  private readonly gatewayIdReads = new WeakMap<HostState, Promise<string>>();
  private readonly retained = new Map<string, Identity>();
  private configured = false;
  private searchGateways = new Map<HostState, SearchGateway>();

  constructor(private readonly storage?: Storage) {
    try {
      const value: unknown = JSON.parse(storage?.getItem(storageKey) ?? "[]");
      if (!Array.isArray(value) || value.length > maximumHosts) return;
      for (const entry of value) {
        if (!Array.isArray(entry) || typeof entry[0] !== "string" || typeof entry[1] !== "string") continue;
        if (typeof entry[2] === "string" && uuid.test(entry[2]))
          this.retained.set(entry[0], [entry[1], gatewayUuid(entry[2])]);
      }
    } catch {}
  }

  configure(hosts: readonly HostState[]) {
    const previous = [...this.searchGateways.keys()];
    if (
      this.configured &&
      hosts.length === previous.length &&
      hosts.every((host, index) => host === previous[index])
    )
      return false;
    this.configured = true;
    this.searchGateways = new Map(
      hosts.map((host) => [host, this.searchGateways.get(host) ?? { host, online: false }]),
    );
    for (const [id, [url]] of this.retained) {
      if (!hosts.some(({ host }) => host.id === id && host.url === url)) this.retained.delete(id);
    }
    this.save();
    for (const host of hosts) {
      if (!previous.includes(host) || !host.connection || host.status === "connected") this.refresh(host);
    }
    return true;
  }

  private save() {
    try {
      this.storage?.setItem(
        storageKey,
        JSON.stringify([...this.retained].map(([id, [url, gatewayId]]) => [id, url, gatewayId])),
      );
    } catch {}
  }

  refresh(host: HostState) {
    const entry = this.searchGateways.get(host);
    if (!entry || host.controller.signal.aborted) return;
    this.gatewayIdReads.delete(host);
    const read = this.readSearchInfo(host)
      .then(({ info, gatewayId }) => {
        if (
          this.searchGateways.get(host) !== entry ||
          entry.read !== read ||
          host.controller.signal.aborted ||
          (host.connection && host.status !== "connected")
        )
          return;
        entry.info = info;
        entry.online = true;
        if (gatewayId && this.retained.get(host.host.id)?.[1] !== gatewayId) {
          this.retained.set(host.host.id, [host.host.url, gatewayId]);
          this.save();
        }
      })
      .catch(() => {
        if (entry.read === read) entry.online = false;
      });
    entry.read = read;
  }

  private async readSearchInfo(host: HostState) {
    const value = object(
      await host.rpc.call("host/info", {}, { signal: host.controller.signal, timeout: 5000 }),
    );
    const ownerId =
      value.conversationSearchOwnerId === undefined
        ? undefined
        : gatewayUuid(value.conversationSearchOwnerId);
    const gatewayId =
      value.hostId === undefined
        ? await this.gatewayId(host)
            .then(gatewayUuid)
            .catch(() => undefined)
        : gatewayUuid(value.hostId);
    return {
      gatewayId,
      info: {
        ownerId,
        keyword: value.conversationSearch === true,
        meaning: value.conversationSearchByMeaning === true,
      },
    };
  }

  async searchCatalogs() {
    const entries = [...this.searchGateways.values()];
    await Promise.all(
      entries.map(({ host, read }) => (!host.connection || host.status === "connected" ? read : undefined)),
    );
    return entries;
  }

  retainedId(host: HostState) {
    return this.retained.get(host.host.id)?.[1];
  }

  resolve(id: string) {
    const matches = [...this.searchGateways.keys()].filter(
      (host) => !host.controller.signal.aborted && this.retainedId(host) === id,
    );
    return matches.length === 1 ? matches[0] : undefined;
  }

  isOffline(host: HostState) {
    return host.connection ? host.status !== "connected" : this.searchGateways.get(host)?.online === false;
  }

  gatewayId(state: HostState): Promise<string> {
    const existing = this.gatewayIdReads.get(state);
    if (existing) return existing;
    const read = state.rpc
      .call("cluster/list", { protocol: 1 }, { signal: state.controller.signal, timeout: 10000 })
      .then((value) => identifier(object(object(value).self).hostId));
    this.gatewayIdReads.set(state, read);
    read.catch(() => {
      if (this.gatewayIdReads.get(state) === read) this.gatewayIdReads.delete(state);
    });
    return read;
  }

  disconnected(host: HostState) {
    this.gatewayIdReads.delete(host);
    const entry = this.searchGateways.get(host);
    if (!entry) return false;
    const wasOnline = entry.online;
    entry.online = false;
    entry.read = undefined;
    if (!wasOnline) return false;
    return !entry.info?.ownerId || entry.info.ownerId === this.retained.get(host.host.id)?.[1];
  }
}
