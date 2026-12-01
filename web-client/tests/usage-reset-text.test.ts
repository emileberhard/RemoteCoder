import { expect, test } from "bun:test";
import { resetText } from "../src/ui/accounts/usage-details";

const tuesdayNoon = new Date(2026, 11, 1, 12, 1);
const at = (date: Date) => date.getTime() / 1000;

test("a reset reads as a time today, a weekday within six days and a date a week or more away", () => {
  expect(resetText(at(new Date(2026, 11, 1, 16, 0)), tuesdayNoon)).toMatch(/^Resets 16.00$/);
  expect(resetText(at(new Date(2026, 11, 2, 9, 0)), tuesdayNoon)).toMatch(/^Resets \S+ 09.00$/);
  const nextWeek = resetText(at(new Date(2026, 11, 8, 11, 0)), tuesdayNoon);
  expect(nextWeek).toContain("8");
  expect(nextWeek).not.toMatch(/11.00/);
  expect(resetText(undefined, tuesdayNoon)).toBeUndefined();
});
