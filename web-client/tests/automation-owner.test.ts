import { expect, test } from "bun:test";
import { mergeRuns, newAutomation } from "../src/ui/automations/automations-panel";
import {
  automationExecutionHost,
  automationHostInfo,
  automationOwner,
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
