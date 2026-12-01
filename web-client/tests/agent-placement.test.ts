import { afterEach, expect, test } from "bun:test";
import { parseCoverage } from "../src/workspace/cluster-coverage";
import { cleanupWorkspaces, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

test("moving an agent sends both gateway identities and Move to Sidebar sends no parent", async () => {
  const { workspace, harnesses } = await setup(["mini", "linux"]);
  for (const [id, harness] of harnesses)
    harness.handler = (method) =>
      method === "cluster/list" ? { self: { hostId: `uuid-${id}` }, members: [] } : undefined;
  const mini = harnesses.get("mini");
  await workspace.moveAgent({ hostId: "mini", threadId: "child" }, { hostId: "linux", threadId: "root" });
  await workspace.moveAgent({ hostId: "mini", threadId: "child" }, null);
  expect(mini?.calls.filter((call) => call.method === "agent/parent/set").map((call) => call.params)).toEqual(
    [
      {
        protocol: 1,
        agent: { hostId: "uuid-mini", threadId: "child" },
        parent: { hostId: "uuid-linux", threadId: "root" },
      },
      { protocol: 1, agent: { hostId: "uuid-mini", threadId: "child" }, parent: null },
    ],
  );
  expect(harnesses.get("linux")?.calls.some((call) => call.method === "agent/parent/set")).toBe(false);
});

test("parent candidates exclude the agent and match title or host name", async () => {
  const { workspace } = await setup(["mini", "linux"]);
  const all = workspace.agentParentCandidates({ hostId: "mini", threadId: "shared" }, "");
  expect(all.map((candidate) => candidate.address)).toEqual([{ hostId: "linux", threadId: "shared" }]);
  expect(workspace.agentParentCandidates({ hostId: "mini", threadId: "other" }, "LINUX")).toHaveLength(1);
  expect(workspace.agentParentCandidates({ hostId: "mini", threadId: "other" }, "nothing")).toEqual([]);
});

test("agent list coverage keeps unknown states unknown", () => {
  expect(
    parseCoverage([
      { hostId: "a", name: "Mini", state: "unreachable", since: "2026-11-30T10:00:00Z" },
      { hostId: "b", state: "brand-new" },
      { name: "missing id", state: "ok" },
    ]),
  ).toEqual([
    { hostId: "a", name: "Mini", state: "unreachable", since: Date.parse("2026-11-30T10:00:00Z") },
    { hostId: "b", name: undefined, state: "unknown", since: undefined },
  ]);
});
