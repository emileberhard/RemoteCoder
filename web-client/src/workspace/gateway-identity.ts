import { identifier, object } from "../protocol/boundary";
import type { HostState } from "./host-services";

export type GatewayIdentity = Readonly<{
  gatewayId: string;
  conversationSearch: boolean;
  conversationSearchByMeaning: boolean;
}>;

export class GatewayIdentities {
  private readonly reads = new WeakMap<HostState, Promise<GatewayIdentity>>();
  read(state: HostState): Promise<GatewayIdentity> {
    let read = this.reads.get(state);
    if (!read) {
      const signal = state.controller.signal;
      read = Promise.all([
        state.rpc.call("host/info", {}, { signal }),
        state.rpc.call("cluster/list", { protocol: 1 }, { signal, timeout: 10000 }),
      ]).then(([info, cluster]) => {
        const capabilities = object(info);
        return {
          gatewayId: identifier(object(object(cluster).self).hostId),
          conversationSearch: capabilities.conversationSearch === true,
          conversationSearchByMeaning: capabilities.conversationSearchByMeaning === true,
        };
      });
      read.catch(() => this.reads.delete(state));
      this.reads.set(state, read);
    }
    return read;
  }
}
