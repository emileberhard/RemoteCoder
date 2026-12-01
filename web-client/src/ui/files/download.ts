import { readHostFile } from "../../platform/host-files";
import { basename } from "../formatting";

export async function downloadFile(hostId: string, path: string, cwd: string) {
  const blob = await readHostFile(hostId, path, cwd, new AbortController().signal, 1024 * 1024 * 1024);
  saveBlob(blob, basename(path));
}

export function saveURL(url: string, name: string) {
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = name;
  anchor.click();
}

export function saveBlob(blob: Blob, name: string) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = name;
  anchor.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}
