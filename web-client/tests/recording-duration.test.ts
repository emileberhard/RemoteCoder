import { expect, test } from "bun:test";
import { recordingDuration } from "../src/ui/chat/media";

test("recording tiles show mm:ss and leave an unknown length unknown", () => {
  expect(recordingDuration(65_400)).toBe("1:05");
  expect(recordingDuration(400)).toBe("0:00");
  expect(recordingDuration(undefined)).toBeUndefined();
});
