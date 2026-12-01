import { expect, test } from "bun:test";
import { chooseAction, triggerList, withTriggerKind } from "../src/ui/automations/automation-editor-fields";
import { compareAutomations, mergeRuns, newAutomation } from "../src/ui/automations/automations-panel";
import {
  automationExecutionHost,
  automationHostInfo,
  automationOwner,
  discoverAutomationOwner,
} from "../src/ui/settings/automations-settings";

test("new automation uses the discovered authority's physical hostname and home", () => {
  const secondary = {
    info: automationHostInfo({
      hostname: "gateway-secondary",
      automationsAuthority: "gateway-primary",
      homeDirectory: "/home/secondary",
    }),
  };
  const primary = {
    info: automationHostInfo({
      hostname: "gateway-primary",
      automationsAuthority: "gateway-primary",
      homeDirectory: "/home/operator",
    }),
  };
  const owner = automationOwner([secondary, primary]);
  expect(owner).toBe(primary);
  if (!owner) throw new Error("Expected the primary automation owner");
  expect(newAutomation(owner.info)).toMatchObject({
    cwd: "/home/operator",
    run: { agent: { gateway_host: "gateway-primary" } },
  });
});

test("missing owner is unavailable and ambiguous or inconsistent owners fail", () => {
  const none = {
    info: automationHostInfo({
      hostname: "gateway-secondary",
      automationsAuthority: null,
      homeDirectory: "/home/secondary",
    }),
  };
  const owner = {
    info: automationHostInfo({
      hostname: "gateway-primary",
      automationsAuthority: "gateway-primary",
      homeDirectory: "/home/operator",
    }),
  };
  expect(automationOwner([none])).toBeUndefined();
  expect(
    automationOwner([{ ...none, info: { ...none.info, authority: "gateway-primary" } }]),
  ).toBeUndefined();
  expect(() => automationOwner([owner, owner])).toThrow("disagree");
  expect(() => automationOwner([owner, { info: { ...none.info, authority: "gateway-other" } }])).toThrow(
    "disagree",
  );
  expect(() => automationHostInfo({ hostname: "gateway", homeDirectory: "relative" })).toThrow(
    "home directory",
  );
});

test("execution hosts resolve by connection address first, then a unique reported hostname", () => {
  const hosts = [
    { id: "mini", url: "https://mini.example.test", hostname: "gateway-primary" },
    { id: "linux", url: "https://linux.example.test", hostname: "gateway-linux" },
    { id: "copy", url: "https://copy.example.test", hostname: "gateway-linux" },
  ];
  expect(automationExecutionHost("mini.example.test", hosts)?.id).toBe("mini");
  expect(automationExecutionHost("gateway-primary", hosts)?.id).toBe("mini");
  expect(automationExecutionHost("gateway-linux", hosts)).toBeUndefined();
  expect(automationExecutionHost("auto", hosts)).toBeUndefined();
});

test("earlier run pages append without duplicating runs that shifted between reads", () => {
  const run = (id: string) => ({ id, state: "succeeded" });
  expect(mergeRuns([run("c"), run("b")], [run("b"), run("a")]).map((entry) => entry.id)).toEqual([
    "c",
    "b",
    "a",
  ]);
});

test("revision comparison lists changed fields and compares the prompt by line", () => {
  const before = {
    id: "daily",
    timeout: 60,
    when: { every: "1h" },
    run: { agent: { prompt: "one\ntwo", model: "a" } },
  };
  const after = {
    id: "daily",
    timeout: 60,
    when: { every: "2h" },
    run: { agent: { prompt: "one\nthree", model: "a" } },
  };
  const comparison = compareAutomations(before, after);
  expect(comparison.fields).toEqual([{ path: "when.every", before: '"1h"', after: '"2h"' }]);
  expect(comparison.promptChanges).toEqual([{ path: "Line 2", before: "two", after: "three" }]);
  expect(compareAutomations(before, before).promptChanged).toBe(false);
});

test("structured editor operations keep only the fields valid for the chosen trigger and action", () => {
  expect(
    withTriggerKind({ event: "push", source: "github", match: { "/data/a": 1 }, timezone: "UTC" }, "cron"),
  ).toEqual({
    cron: "",
    timezone: "UTC",
  });
  expect(withTriggerKind({ event: "push", match: { "/data/a": 1 } }, "imessage")).toEqual({
    imessage: "",
    match: { "/data/a": 1 },
  });
  const command = chooseAction(
    { id: "daily", run: { agent: { prompt: "hi" }, finding_exit_codes: [1] } },
    "command",
    "mini",
  );
  expect(command.run).toEqual({ command: [""], finding_exit_codes: [1] });
  expect(chooseAction(command, "agent", "mini").run).toMatchObject({
    agent: { provider: "codex", gateway_host: "mini" },
  });
  expect(triggerList({ when: { every: "1h" } })).toEqual([{ every: "1h" }]);
});

test("an offline gateway doesn't hide the owner the answering gateways report", async () => {
  const reports: Record<string, unknown> = {
    primary: {
      hostname: "gateway-primary",
      automationsAuthority: "gateway-primary",
      homeDirectory: "/home/op",
    },
    secondary: {
      hostname: "gateway-secondary",
      automationsAuthority: "gateway-other",
      homeDirectory: "/home/s",
    },
  };
  const read = async (name: string) => {
    if (!(name in reports)) throw new Error(`${name} is offline`);
    return { name, info: automationHostInfo(reports[name]) };
  };
  const found = await discoverAutomationOwner(["offline", "primary"], read);
  expect(found.owner?.name).toBe("primary");
  expect(found.reports.map((report) => report.name)).toEqual(["primary"]);
  await expect(discoverAutomationOwner(["offline", "primary", "secondary"], read)).rejects.toThrow(
    "The configured gateways disagree about the automations owner",
  );
  await expect(discoverAutomationOwner(["offline"], read)).rejects.toThrow("offline is offline");
});
