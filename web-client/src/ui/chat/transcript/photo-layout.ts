export type Rect = Readonly<{ x: number; y: number; width: number; height: number }>;

const stripTile = 56;
const stripGap = 5;
const stripColumns = 5;
const stripRows = 2;
const stripChrome = 50;
const overviewPageSize = 12;
const maximumBands = 4;

export type StripLayout = Readonly<{ columns: number; shown: number; remaining: number }>;

export function stripLayout(count: number, width: number): StripLayout {
  const fitting = Math.floor((width - stripChrome + stripGap) / (stripTile + stripGap));
  const columns = Math.max(1, Math.min(stripColumns, count, fitting));
  const slots = columns * stripRows;
  const shown = count > slots ? slots - 1 : count;
  return { columns, shown, remaining: count - shown };
}

export const overviewPageCount = (count: number) => Math.max(1, Math.ceil(count / overviewPageSize));
export const overviewPage = (index: number) => Math.floor(index / overviewPageSize);
export function overviewRange(page: number, count: number) {
  const start = page * overviewPageSize;
  return { start, end: Math.min(count, start + overviewPageSize) };
}

export function fit(aspect: number, bounds: Rect): Rect {
  const ratio = usableAspect(aspect);
  const width = Math.min(bounds.width, bounds.height * ratio);
  const height = width / ratio;
  return {
    x: bounds.x + (bounds.width - width) / 2,
    y: bounds.y + (bounds.height - height) / 2,
    width,
    height,
  };
}

type Candidate = { bands: number[][]; scale: number; thickness: number[]; area: number; smallest: number };

export function collage(
  aspects: readonly number[],
  width: number,
  height: number,
  gap: number,
  minimumSide: number,
): Rect[] {
  const rowRatios = aspects.map(usableAspect);
  const columnRatios = rowRatios.map((ratio) => 1 / ratio);
  const rows = best(rowRatios, width, height, gap, minimumSide);
  const columns = best(columnRatios, height, width, gap, minimumSide);
  if (columns && (!rows || better(columns, rows, minimumSide)))
    return place(columns, columnRatios, height, width, gap).map((rect) => ({
      x: rect.y,
      y: rect.x,
      width: rect.height,
      height: rect.width,
    }));
  if (rows) return place(rows, rowRatios, width, height, gap);
  return rowRatios.map(() => ({ x: 0, y: 0, width: 0, height: 0 }));
}

function best(ratios: readonly number[], length: number, depth: number, gap: number, minimumSide: number) {
  if (!ratios.length || length <= 0 || depth <= 0) return undefined;
  let chosen: Candidate | undefined;
  for (const bands of partitions(ratios.length, Math.min(maximumBands, ratios.length))) {
    const candidate = measure(bands, ratios, length, depth, gap);
    if (candidate && (!chosen || better(candidate, chosen, minimumSide))) chosen = candidate;
  }
  return chosen;
}

function better(candidate: Candidate, current: Candidate, minimumSide: number) {
  const legible = candidate.smallest >= minimumSide;
  if (legible !== current.smallest >= minimumSide) return legible;
  if (!legible && candidate.smallest !== current.smallest) return candidate.smallest > current.smallest;
  return candidate.area > current.area;
}

function measure(bands: number[][], ratios: readonly number[], length: number, depth: number, gap: number) {
  const space = depth - (bands.length - 1) * gap;
  if (space <= 0) return undefined;
  const thickness: number[] = [];
  for (const band of bands) {
    const available = length - (band.length - 1) * gap;
    if (available <= 0) return undefined;
    thickness.push(available / band.reduce((sum, index) => sum + (ratios[index] ?? 1), 0));
  }
  const scale = Math.min(1, space / thickness.reduce((sum, value) => sum + value, 0));
  let area = 0;
  let smallest = Number.POSITIVE_INFINITY;
  bands.forEach((band, bandIndex) => {
    const side = (thickness[bandIndex] ?? 0) * scale;
    for (const index of band) {
      const along = side * (ratios[index] ?? 1);
      area += side * along;
      smallest = Math.min(smallest, side, along);
    }
  });
  return { bands, scale, thickness, area, smallest };
}

function place(candidate: Candidate, ratios: readonly number[], length: number, depth: number, gap: number) {
  const { bands, scale, thickness } = candidate;
  const sides = thickness.map((value) => value * scale);
  const total = sides.reduce((sum, value) => sum + value, 0) + (bands.length - 1) * gap;
  const rects: Rect[] = [];
  let offset = (depth - total) / 2;
  bands.forEach((band, bandIndex) => {
    const side = sides[bandIndex] ?? 0;
    const extent =
      band.reduce((sum, index) => sum + side * (ratios[index] ?? 1), 0) + (band.length - 1) * gap;
    let along = (length - extent) / 2;
    for (const index of band) {
      const size = side * (ratios[index] ?? 1);
      rects[index] = { x: along, y: offset, width: size, height: side };
      along += size + gap;
    }
    offset += side + gap;
  });
  return rects;
}

function* partitions(count: number, maximum: number): Generator<number[][]> {
  function* split(start: number, remaining: number): Generator<number[][]> {
    if (remaining === 1) {
      yield [range(start, count)];
      return;
    }
    for (let end = start + 1; end <= count - remaining + 1; end++)
      for (const rest of split(end, remaining - 1)) yield [range(start, end), ...rest];
  }
  for (let bands = 1; bands <= maximum; bands++) yield* split(0, bands);
}

const range = (start: number, end: number) =>
  Array.from({ length: end - start }, (_, index) => start + index);

function usableAspect(aspect: number) {
  return Number.isFinite(aspect) && aspect > 0 ? Math.min(20, Math.max(0.05, aspect)) : 1;
}
