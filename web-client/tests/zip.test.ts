import { expect, test } from "bun:test";
import { zipFiles } from "../src/platform/zip";

async function unzip(file: File) {
  const bytes = new Uint8Array(await file.arrayBuffer());
  const view = new DataView(bytes.buffer);
  const end = bytes.length - 22;
  expect(view.getUint32(end, true)).toBe(0x06054b50);
  const count = view.getUint16(end + 10, true);
  let cursor = view.getUint32(end + 16, true);
  const decoder = new TextDecoder();
  const files: Record<string, string> = {};
  for (let index = 0; index < count; index++) {
    expect(view.getUint32(cursor, true)).toBe(0x02014b50);
    const method = view.getUint16(cursor + 10, true);
    const compressed = view.getUint32(cursor + 20, true);
    const nameLength = view.getUint16(cursor + 28, true);
    const offset = view.getUint32(cursor + 42, true);
    const name = decoder.decode(bytes.subarray(cursor + 46, cursor + 46 + nameLength));
    const start = offset + 30 + view.getUint16(offset + 26, true);
    const data = bytes.subarray(start, start + compressed);
    const raw =
      method === 0
        ? data
        : new Uint8Array(
            await new Response(
              new Blob([data]).stream().pipeThrough(new DecompressionStream("deflate-raw")),
            ).arrayBuffer(),
          );
    files[name] = decoder.decode(raw);
    cursor += 46 + nameLength;
  }
  return files;
}

test("a dropped folder becomes a zip that round-trips its paths and contents", async () => {
  const repeated = "räksmörgås ".repeat(400);
  const zip = await zipFiles("project", [
    { path: "project/README.md", file: new Blob(["# Hello"]) },
    { path: "project/src/notes.txt", file: new Blob([repeated]) },
  ]);
  expect(zip.name).toBe("project.zip");
  expect(zip.type).toBe("application/zip");
  expect(await unzip(zip)).toEqual({ "project/README.md": "# Hello", "project/src/notes.txt": repeated });
});

test("an empty folder is rejected instead of uploading an empty archive", async () => {
  await expect(zipFiles("empty", [])).rejects.toThrow("The folder is empty");
});
