export class HostFileBusy extends Error {
  constructor(
    message: string,
    readonly retryAfterMs: number | undefined,
  ) {
    super(message);
  }
}

export type HostFileMetadata = Readonly<{ path: string; name: string; bytes: number; modifiedAt?: number }>;

export function resolvedHostPath(path: string, cwd: string) {
  return path.startsWith("/") ? path : `${cwd.replace(/\/$/, "")}/${path}`;
}

export async function readHostFileMetadata(hostId: string, path: string, cwd: string, signal: AbortSignal) {
  const response = await download(hostId, path, cwd, signal);
  await response.body?.cancel();
  const metadata = decodeMetadata(response.headers.get("X-RemoteCoder-File-Metadata"));
  if (!metadata) throw new Error("The host returned no file details");
  return metadata;
}

function decodeMetadata(header: string | null): HostFileMetadata | undefined {
  if (!header || header.length > 32_768) return;
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(header), (code) => code.charCodeAt(0))));
  } catch {
    return;
  }
  if (!value || typeof value !== "object") return;
  const { path, name, bytes, modifiedAt } = value as Record<string, unknown>;
  if (typeof path !== "string" || typeof name !== "string") return;
  if (typeof bytes !== "number" || !Number.isSafeInteger(bytes) || bytes < 0) return;
  return {
    path,
    name,
    bytes,
    ...(typeof modifiedAt === "number" && Number.isFinite(modifiedAt) && modifiedAt > 0
      ? { modifiedAt }
      : {}),
  };
}

async function download(hostId: string, path: string, cwd: string, signal: AbortSignal) {
  const response = await fetch(`/api/hosts/${encodeURIComponent(hostId)}/download`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ path: resolvedHostPath(path, cwd) }),
    signal,
  });
  if (!response.ok) {
    const value = await response.json();
    if (response.status === 429) {
      const header = response.headers.get("Retry-After");
      const delay =
        header === null
          ? undefined
          : /^\d+(\.\d+)?$/.test(header)
            ? Number(header) * 1000
            : Date.parse(header) - Date.now();
      throw new HostFileBusy(
        value.error ?? "The host is busy downloading files",
        delay !== undefined && Number.isFinite(delay) ? Math.max(0, delay) : undefined,
      );
    }
    throw new Error(value.error ?? "The host file could not be downloaded");
  }
  return response;
}

export async function readHostFile(
  hostId: string,
  path: string,
  cwd: string,
  signal: AbortSignal,
  maximumBytes: number,
) {
  const response = await download(hostId, path, cwd, signal);
  const chunks: Uint8Array<ArrayBuffer>[] = [];
  let bytes = 0;
  const reader = response.body?.getReader();
  if (!reader) throw new Error("The host returned no file content");
  try {
    if (Number(response.headers.get("Content-Length")) > maximumBytes)
      throw new Error("The file is too large to preview");
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > maximumBytes) throw new Error("The file is too large to preview");
      chunks.push(value);
    }
    return new Blob(chunks, { type: response.headers.get("Content-Type") ?? "" });
  } finally {
    await reader.cancel();
    reader.releaseLock();
  }
}
