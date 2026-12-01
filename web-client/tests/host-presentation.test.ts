import { expect, test } from "bun:test";
import { hostProblem, isHostUnavailable } from "../src/workspace/host-presentation";

const seen = new Date(2026, 10, 18, 12, 54).getTime();

test("only failed connections are host problems, and a never-seen host has no time", () => {
  for (const status of ["connected", "connecting"] as const)
    expect(hostProblem({ hostName: "Mini", status, error: "stale", lastSeen: seen }, seen)).toBeUndefined();
  expect(hostProblem({ hostName: "Mini", status: "disconnected" }, seen)).toBeUndefined();
  expect(isHostUnavailable({ status: "disconnected", error: "Browser session expired." })).toBe(true);
  expect(hostProblem({ hostName: "Mini", status: "reconnecting", error: "Socket closed" }, seen)).toEqual({
    text: "Can't reach Mini",
    detail: "Socket closed",
  });
});

test("the last-seen time names the day only when it is not today", () => {
  const today = hostProblem({ hostName: "Mini", status: "reconnecting", lastSeen: seen }, seen + 600_000);
  expect(today?.text).toMatch(/^Can't reach Mini since \d{2}:\d{2}$/);
  expect(today?.detail).toBeUndefined();
  const older = hostProblem(
    { hostName: "Mini", status: "reconnecting", lastSeen: seen },
    seen + 2 * 86_400_000,
  );
  expect(older?.text).toMatch(/^Can't reach Mini since \S+ \S+ 12:54$/);
});
