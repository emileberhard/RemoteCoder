import { expect, test } from "bun:test";
import { GatewayIdentities } from "../src/workspace/gateway-identity";
import type { HostState } from "../src/workspace/host-services";
import { deferred, host } from "./fixtures/workspace";

test("the shared gateway ID reader retries a failed cluster lookup and refreshes on disconnect", async () => {
  const identities = new GatewayIdentities();
  let gateway: string | undefined;
  const calls: string[] = [];
  const host = {
    controller: new AbortController(),
    rpc: {
      call: async (method: string) => {
        calls.push(method);
        if (!gateway) throw new Error("cluster/list is unavailable");
        return { self: { hostId: gateway }, members: [] };
      },
    },
  } as unknown as HostState;

  await expect(identities.gatewayId(host)).rejects.toThrow("cluster/list is unavailable");
  gateway = "gateway-before";
  expect(await identities.gatewayId(host)).toBe("gateway-before");
  gateway = "gateway-after";
  expect(await identities.gatewayId(host)).toBe("gateway-before");
  identities.disconnected(host);
  expect(await identities.gatewayId(host)).toBe("gateway-after");
  expect(calls).toEqual(["cluster/list", "cluster/list", "cluster/list"]);
});

test("search planning does not wait for a disconnected gateway's pending bootstrap", async () => {
  const identities = new GatewayIdentities();
  const bootstrap = deferred<unknown>();
  const sleeping = {
    host: host("sleeping"),
    controller: new AbortController(),
    connection: {},
    status: "reconnecting",
    rpc: { call: () => bootstrap.promise },
  } as unknown as HostState;
  identities.configure([sleeping]);
  await identities.prepareSearch();
  const catalogs = identities.searchCatalogs;
  expect(catalogs.map(({ online }) => online)).toEqual([false]);
  identities.disconnected(sleeping);
  const gatewayId = "951cf548-266d-44ee-ade4-af5a9a7939ba";
  bootstrap.resolve({ hostId: gatewayId, conversationSearch: true });
  await Promise.resolve();
  await Promise.resolve();
  expect(identities.resolve(gatewayId)).toBeUndefined();
});
