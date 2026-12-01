import { type ZipEntry, zipFiles } from "./zip";

type Entry = FileSystemEntry;

const isFile = (entry: Entry): entry is FileSystemFileEntry => entry.isFile;
const isDirectory = (entry: Entry): entry is FileSystemDirectoryEntry => entry.isDirectory;

const file = (entry: FileSystemFileEntry) =>
  new Promise<File>((resolve, reject) => entry.file(resolve, reject));

async function children(directory: FileSystemDirectoryEntry) {
  const reader = directory.createReader();
  const entries: Entry[] = [];
  for (;;) {
    const batch = await new Promise<Entry[]>((resolve, reject) => reader.readEntries(resolve, reject));
    if (!batch.length) return entries;
    entries.push(...batch);
    if (entries.length > 20_000) throw new Error("The folder has more than 20,000 files");
  }
}

async function collect(directory: FileSystemDirectoryEntry, prefix: string, into: ZipEntry[]) {
  for (const entry of await children(directory)) {
    const path = `${prefix}${entry.name}`;
    if (isDirectory(entry)) await collect(entry, `${path}/`, into);
    else if (isFile(entry)) into.push({ path, file: await file(entry) });
    if (into.length > 20_000) throw new Error("The folder has more than 20,000 files");
  }
}

export function hasDroppedFiles(transfer: DataTransfer) {
  return Array.from(transfer.types).includes("Files");
}

export function droppedFiles(transfer: DataTransfer): Promise<File[]> {
  const items = Array.from(transfer.items).filter((item) => item.kind === "file");
  const entries = items.map((item) => item.webkitGetAsEntry?.() ?? null);
  const plain = Array.from(transfer.files);
  if (!entries.some((entry) => entry && isDirectory(entry))) return Promise.resolve(plain);
  return Promise.all(
    entries.map(async (entry, index) => {
      if (entry && isDirectory(entry)) {
        const contents: ZipEntry[] = [];
        await collect(entry, `${entry.name}/`, contents);
        return zipFiles(entry.name, contents);
      }
      if (entry && isFile(entry)) return file(entry);
      const fallback = items[index]?.getAsFile();
      if (!fallback) throw new Error("A dropped item couldn't be read");
      return fallback;
    }),
  );
}
