import { expect, test } from "bun:test";
import { type ClusterHost, ClusterModel } from "../src/workspace/cluster-model";
import { MemoryStorage } from "./fixtures/workspace";

const gateway = {
  mini: "11111111-1111-4111-8111-111111111111",
  linux: "22222222-2222-4222-8222-222222222222",
};
function fleet(removal: { pending: boolean } = { pending: false }) {
  const calls: string[] = [];
  const members = new Map<string, Record<string, unknown>[]>([
    ["mini", []],
    ["linux", []],
  ]);
  const host = (id: "mini" | "linux"): ClusterHost => ({
    id,
    name: id,
    async call(method, raw) {
      const params = raw as Record<string, string>;
      calls.push(`${id}:${method}`);
      if (method === "cluster/list")
        return { self: { hostId: gateway[id], name: id, version: "4.43.0" }, members: members.get(id) };
      if (method === "cluster/issue")
        return {
          protocol: 1,
          host: gateway[id],
          membership: params.membership,
          pin: "pin",
          routes: [],
          credential: "c",
        };
      if (method === "cluster/accept") {
        members.get(id)?.push({
          hostId: params.host,
          membership: params.membership,
          name: params.name,
          state: "active",
          reachability: { state: "reachable" },
          load: { cpuPercent: 12, activeAgents: 2 },
        });
        return {};
      }
      if (method === "cluster/remove")
        return {
          removed: true,
          pending: removal.pending,
          hostId: params.host,
          membership: params.membership,
        };
      throw new Error(method);
    },
  });
  return { hosts: [host("mini"), host("linux")], calls };
}

test("join issues and accepts on both gateways and lists the new member", async () => {
  const { hosts, calls } = fleet();
  const storage = new MemoryStorage();
  const model = new ClusterModel(storage, () => {});
  await model.refresh(hosts);
  await model.join(gateway.linux, gateway.mini, hosts);
  expect(calls.filter((call) => !call.endsWith("cluster/list"))).toEqual([
    "mini:cluster/issue",
    "linux:cluster/issue",
    "mini:cluster/accept",
    "linux:cluster/accept",
  ]);
  const listing = model.snapshot.listings.get("mini");
  expect(
    listing?.members.map((member) => [member.name, member.reachability, member.load?.cpuPercent]),
  ).toEqual([["linux", "reachable", 12]]);
  expect(model.isMember(gateway.linux, gateway.mini)).toBe(true);
  expect(model.snapshot.pairs.every((pair) => pair.firstComplete && pair.secondComplete)).toBe(true);
});

test("a pending removal persists across reloads and completes on retry", async () => {
  const removal = { pending: true };
  const { hosts } = fleet(removal);
  const storage = new MemoryStorage();
  const model = new ClusterModel(storage, () => {});
  await model.refresh(hosts);
  await model.join(gateway.linux, gateway.mini, hosts);
  await model.remove(gateway.linux, hosts);
  const reloaded = new ClusterModel(storage, () => {});
  const pending = reloaded.snapshot.pairs.find((pair) => pair.operation === "remove");
  expect([pending?.firstComplete, pending?.secondComplete]).toEqual([false, false]);
  expect(pending?.error?.split("\n").sort()).toEqual([
    "Removal is pending on linux. Retry.",
    "Removal is pending on mini. Retry.",
  ]);
  removal.pending = false;
  await reloaded.refresh(hosts);
  await reloaded.retry(pending?.membership ?? "", hosts);
  const done = reloaded.snapshot.pairs.find((pair) => pair.membership === pending?.membership);
  expect([done?.firstComplete, done?.secondComplete, done?.error]).toEqual([true, true, undefined]);
});

test("retry names a gateway that is not connected instead of guessing a route", async () => {
  const { hosts } = fleet();
  const model = new ClusterModel(new MemoryStorage(), () => {});
  await model.refresh(hosts);
  await model.join(gateway.linux, gateway.mini, [hosts[0] as ClusterHost]);
  expect(model.snapshot.pairs[0]?.error).toBe(
    `Add ${gateway.linux} in Hosts, verify its identity, then retry.`,
  );
});
