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
  gatewayId?: string;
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

  constructor(
    private readonly storage?: Storage,
    private readonly changed: () => void = () => {},
  ) {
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
    const membershipChanged =
      !this.configured || hosts.length !== previous.length || hosts.some((host) => !previous.includes(host));
    if (!membershipChanged && hosts.every((host, index) => host === previous[index])) return;
    this.configured = true;
    this.searchGateways = new Map(
      hosts.map((host) => [host, this.searchGateways.get(host) ?? { host, online: false }]),
    );
    if (membershipChanged) {
      for (const [id, [url]] of this.retained) {
        if (!hosts.some(({ host }) => host.id === id && host.url === url)) this.retained.delete(id);
      }
      this.save();
      for (const host of hosts) {
        if (!previous.includes(host) || !host.connection || host.status === "connected") this.refresh(host);
      }
    }
    this.changed();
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
    if (!entry || entry.read || host.controller.signal.aborted) return;
    const read = this.readSearchInfo(host)
      .then((info) => {
        if (
          this.searchGateways.get(host) !== entry ||
          entry.read !== read ||
          host.controller.signal.aborted ||
          (host.connection && host.status !== "connected")
        )
          return;
        const { gatewayId } = info;
        entry.info = info;
        entry.online = true;
        if (gatewayId && this.retained.get(host.host.id)?.[1] !== gatewayId) {
          this.retained.set(host.host.id, [host.host.url, gatewayId]);
          this.save();
        }
      })
      .catch(() => {
        if (entry.read === read) entry.online = false;
      })
      .finally(() => {
        if (this.searchGateways.get(host) !== entry || entry.read !== read || host.controller.signal.aborted)
          return;
        entry.read = undefined;
        this.changed();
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
      ownerId,
      keyword: value.conversationSearch === true,
      meaning: value.conversationSearchByMeaning === true,
    };
  }

  get searchCatalogs() {
    return [...this.searchGateways.values()];
  }

  async prepareSearch() {
    await Promise.all(
      this.searchCatalogs.map(({ host, online, read }) => {
        if (host.connection && host.status !== "connected") return undefined;
        if (!online && !read) this.refresh(host);
        return this.searchGateways.get(host)?.read;
      }),
    );
  }

  async prepareLink() {
    await Promise.all([this.prepareSearch(), ...this.searchCatalogs.map(({ read }) => read)]);
  }

  connectedHost(id: string) {
    const host = this.resolve(id);
    const entry = host && this.searchGateways.get(host);
    return host && entry?.online && entry.info?.gatewayId === id && !this.isOffline(host) ? host : undefined;
  }

  linkedHost(id: string) {
    const host = this.connectedHost(id);
    if (!host)
      throw new Error("This link needs a unique, connected gateway. Check your hosts and reopen the link.");
    return host;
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
    if (!entry) return;
    const wasOnline = entry.online;
    entry.online = false;
    entry.read = undefined;
    if (wasOnline) this.changed();
  }
}
