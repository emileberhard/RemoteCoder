import { browserUploadLimit } from "./uploads";

export type ZipEntry = Readonly<{ path: string; file: Blob }>;

const maximumEntries = 20_000;
const maximumInputBytes = 1024 * 1024 * 1024;

const crcTable = (() => {
  const table = new Uint32Array(256);
  for (let index = 0; index < 256; index++) {
    let value = index;
    for (let bit = 0; bit < 8; bit++) value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
    table[index] = value >>> 0;
  }
  return table;
})();

function crc32(bytes: Uint8Array, previous = 0) {
  let crc = ~previous >>> 0;
  for (const byte of bytes) crc = (crcTable[(crc ^ byte) & 0xff] ?? 0) ^ (crc >>> 8);
  return ~crc >>> 0;
}

async function deflate(bytes: Uint8Array) {
  const stream = new Blob([bytes as BlobPart]).stream().pipeThrough(new CompressionStream("deflate-raw"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

function dosTime(date: Date) {
  const time = (date.getHours() << 11) | (date.getMinutes() << 5) | Math.floor(date.getSeconds() / 2);
  const day = ((Math.max(1980, date.getFullYear()) - 1980) << 9) | ((date.getMonth() + 1) << 5) | date.getDate();
  return { time, day };
}

export async function zipFiles(name: string, entries: readonly ZipEntry[]): Promise<File> {
  if (!entries.length) throw new Error("The folder is empty");
  if (entries.length > maximumEntries) throw new Error("The folder has more than 20,000 files");
  if (entries.reduce((total, entry) => total + entry.file.size, 0) > maximumInputBytes)
    throw new Error("The folder is larger than 1 GiB");
  const encoder = new TextEncoder();
  const { time, day } = dosTime(new Date());
  const parts: Uint8Array[] = [];
  const central: Uint8Array[] = [];
  let offset = 0;
  for (const entry of entries) {
    const path = encoder.encode(entry.path);
    const raw = new Uint8Array(await entry.file.arrayBuffer());
    const crc = crc32(raw);
    const deflated = await deflate(raw);
    const stored = deflated.length >= raw.length;
    const data = stored ? raw : deflated;
    const local = new DataView(new ArrayBuffer(30));
    local.setUint32(0, 0x04034b50, true);
    local.setUint16(4, 20, true);
    local.setUint16(6, 0x0800, true);
    local.setUint16(8, stored ? 0 : 8, true);
    local.setUint16(10, time, true);
    local.setUint16(12, day, true);
    local.setUint32(14, crc, true);
    local.setUint32(18, data.length, true);
    local.setUint32(22, raw.length, true);
    local.setUint16(26, path.length, true);
    const header = new DataView(new ArrayBuffer(46));
    header.setUint32(0, 0x02014b50, true);
    header.setUint16(4, 20, true);
    header.setUint16(6, 20, true);
    header.setUint16(8, 0x0800, true);
    header.setUint16(10, stored ? 0 : 8, true);
    header.setUint16(12, time, true);
    header.setUint16(14, day, true);
    header.setUint32(16, crc, true);
    header.setUint32(20, data.length, true);
    header.setUint32(24, raw.length, true);
    header.setUint16(28, path.length, true);
    header.setUint32(42, offset, true);
    parts.push(new Uint8Array(local.buffer), path, data);
    central.push(new Uint8Array(header.buffer), path);
    offset += 30 + path.length + data.length;
    if (offset > browserUploadLimit) throw new Error("The folder is larger than 50 MiB once zipped");
  }
  const directorySize = central.reduce((total, part) => total + part.length, 0);
  const end = new DataView(new ArrayBuffer(22));
  end.setUint32(0, 0x06054b50, true);
  end.setUint16(8, entries.length, true);
  end.setUint16(10, entries.length, true);
  end.setUint32(12, directorySize, true);
  end.setUint32(16, offset, true);
  if (offset + directorySize + 22 > browserUploadLimit)
    throw new Error("The folder is larger than 50 MiB once zipped");
  return new File([...parts, ...central, new Uint8Array(end.buffer)] as BlobPart[], `${name}.zip`, {
    type: "application/zip",
  });
}
