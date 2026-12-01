import { expect, test } from "bun:test";
import { GatewayIdentities } from "../src/workspace/gateway-identity";
import type { HostState } from "../src/workspace/host-services";

function host(cluster: () => unknown) {
  const calls: string[] = [];
  let capable = true;
  const state = {
    controller: new AbortController(),
    rpc: {
      call: async (method: string) => {
        calls.push(method);
        if (method === "host/info")
          return { conversationSearch: capable, conversationSearchByMeaning: false };
        return cluster();
      },
    },
  } as unknown as HostState;
  return { state, calls, disable: () => (capable = false) };
}

test("capabilities come from host/info alone, so a failing cluster/list only fails the gateway id", async () => {
  const identities = new GatewayIdentities();
  const { state, calls } = host(() => {
    throw new Error("cluster/list is unsupported");
  });
  expect(await identities.capabilities(state)).toEqual({
    conversationSearch: true,
    conversationSearchByMeaning: false,
  });
  expect(calls).toEqual(["host/info"]);
  await expect(identities.gatewayId(state)).rejects.toThrow("cluster/list is unsupported");
});

test("invalidating a host rereads its capabilities and gateway id after reconnecting", async () => {
  const identities = new GatewayIdentities();
  let gateway = "uuid-before";
  const { state, calls, disable } = host(() => ({ self: { hostId: gateway }, members: [] }));
  expect(await identities.gatewayId(state)).toBe("uuid-before");
  await identities.capabilities(state);
  gateway = "uuid-after";
  disable();
  expect(await identities.gatewayId(state)).toBe("uuid-before");
  identities.invalidate(state);
  expect(await identities.gatewayId(state)).toBe("uuid-after");
  expect((await identities.capabilities(state)).conversationSearch).toBe(false);
  expect(calls).toEqual(["cluster/list", "host/info", "cluster/list", "host/info"]);
});
