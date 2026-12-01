import { identifier, object } from "../protocol/boundary";
import type { HostState } from "./host-services";

export type GatewayCapabilities = Readonly<{
  conversationSearch: boolean;
  conversationSearchByMeaning: boolean;
}>;

export class GatewayIdentities {
  private readonly capabilityReads = new WeakMap<HostState, Promise<GatewayCapabilities>>();
  private readonly gatewayIdReads = new WeakMap<HostState, Promise<string>>();
  capabilities(state: HostState): Promise<GatewayCapabilities> {
    return cached(this.capabilityReads, state, () =>
      state.rpc.call("host/info", {}, { signal: state.controller.signal }).then((value) => {
        const info = object(value);
        return {
          conversationSearch: info.conversationSearch === true,
          conversationSearchByMeaning: info.conversationSearchByMeaning === true,
        };
      }),
    );
  }
  gatewayId(state: HostState): Promise<string> {
    return cached(this.gatewayIdReads, state, () =>
      state.rpc
        .call("cluster/list", { protocol: 1 }, { signal: state.controller.signal, timeout: 10000 })
        .then((value) => identifier(object(object(value).self).hostId)),
    );
  }
  invalidate(state: HostState) {
    this.capabilityReads.delete(state);
    this.gatewayIdReads.delete(state);
  }
}

function cached<T>(reads: WeakMap<HostState, Promise<T>>, state: HostState, start: () => Promise<T>) {
  const existing = reads.get(state);
  if (existing) return existing;
  const read = start();
  reads.set(state, read);
  read.catch(() => {
    if (reads.get(state) === read) reads.delete(state);
  });
  return read;
}
