import { expect, test } from "bun:test";
import {
  collage,
  fit,
  overviewPage,
  overviewPageCount,
  overviewRange,
  type Rect,
  stripLayout,
} from "../src/ui/chat/transcript/photo-layout";

test("the strip caps at five columns and two rows with a remaining-count tile", () => {
  expect(stripLayout(1, 400)).toEqual({ columns: 1, shown: 1, remaining: 0 });
  expect(stripLayout(10, 400)).toEqual({ columns: 5, shown: 10, remaining: 0 });
  expect(stripLayout(11, 400)).toEqual({ columns: 5, shown: 9, remaining: 2 });
  expect(stripLayout(9, 300)).toEqual({ columns: 4, shown: 7, remaining: 2 });
  expect(stripLayout(3, 80)).toEqual({ columns: 1, shown: 1, remaining: 2 });
});

test("overview pages hold twelve images and locate any occurrence", () => {
  expect(overviewPageCount(12)).toBe(1);
  expect(overviewPageCount(13)).toBe(2);
  expect(overviewPage(11)).toBe(0);
  expect(overviewPage(12)).toBe(1);
  expect(overviewRange(1, 13)).toEqual({ start: 12, end: 13 });
});

test("fit centers an uncropped image in its bounds", () => {
  expect(fit(2, { x: 0, y: 0, width: 400, height: 400 })).toEqual({ x: 0, y: 100, width: 400, height: 200 });
  expect(fit(0.5, { x: 10, y: 0, width: 400, height: 400 })).toEqual({
    x: 110,
    y: 0,
    width: 200,
    height: 400,
  });
});

function expectFitted(rects: Rect[], aspects: number[], width: number, height: number) {
  rects.forEach((rect, index) => {
    expect(rect.x).toBeGreaterThanOrEqual(-0.001);
    expect(rect.y).toBeGreaterThanOrEqual(-0.001);
    expect(rect.x + rect.width).toBeLessThanOrEqual(width + 0.001);
    expect(rect.y + rect.height).toBeLessThanOrEqual(height + 0.001);
    expect(rect.width / rect.height).toBeCloseTo(aspects[index] ?? 1, 6);
    rects.slice(index + 1).forEach((other) => {
      const overlaps =
        rect.x < other.x + other.width - 0.001 &&
        other.x < rect.x + rect.width - 0.001 &&
        rect.y < other.y + other.height - 0.001 &&
        other.y < rect.y + rect.height - 0.001;
      expect(overlaps).toBe(false);
    });
  });
}

test("two tall screenshots share one row and stay centered", () => {
  const aspects = [0.46, 0.46];
  const rects = collage(aspects, 400, 700, 5, 44);
  expectFitted(rects, aspects, 400, 700);
  expect(rects[0]?.y).toBeCloseTo(rects[1]?.y ?? Number.NaN, 6);
  const top = Math.min(...rects.map((rect) => rect.y));
  const bottom = Math.max(...rects.map((rect) => rect.y + rect.height));
  expect(top).toBeCloseTo(700 - bottom, 6);
});

test("mixed and twelve-image pages fit without crops, overlaps or illegible tiles", () => {
  const mixed = [1.5, 0.61, 0.67, 1.5, 1.5];
  for (const [width, height] of [
    [376, 640],
    [980, 700],
  ] as const) {
    const rects = collage(mixed, width, height, 5, 44);
    expectFitted(rects, mixed, width, height);
    expect(Math.min(...rects.flatMap((rect) => [rect.width, rect.height]))).toBeGreaterThanOrEqual(44);
  }
  const twelve = [1.33, 0.75, 1, 1.78, 0.56, 1.5, 1, 0.8, 1.25, 2, 0.5, 1];
  const rects = collage(twelve, 376, 640, 5, 44);
  expectFitted(rects, twelve, 376, 640);
  expect(Math.min(...rects.flatMap((rect) => [rect.width, rect.height]))).toBeGreaterThanOrEqual(44);
  expect(collage(twelve, 376, 640, 5, 44)).toEqual(rects);
});

test("a cramped page still fits every image when no layout reaches the legible size", () => {
  const aspects = Array.from({ length: 12 }, () => 1);
  const rects = collage(aspects, 120, 120, 5, 44);
  expect(rects).toHaveLength(12);
  expectFitted(rects, aspects, 120, 120);
});
