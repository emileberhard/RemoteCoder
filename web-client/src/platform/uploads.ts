import { record, requiredString } from "./contracts";
import { dictationWAVLimit } from "./dictation-limits";
import { fileSha256 } from "./sha256";

export type BrowserUploadedFile = { path: string; bytes: number; sha256: string };
export type BrowserUploadOptions = {
  fetch?: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;
};
export type PreparedUpload = Readonly<{ id: string; file: File; sha256: string }>;
export type BrowserUploadProgress = (progress: Readonly<{ confirmed: number; sent: number }>) => void;

export class UploadInterrupted extends Error {}

export const uploadPartBytes = 60 * 1024 * 1024;
const stalledAfterMilliseconds = 90_000;
const uploadIdPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
let activeDictationUploads = 0;

export async function prepareUpload(id: string, file: File, signal?: AbortSignal): Promise<PreparedUpload> {
  if (!uploadIdPattern.test(id)) throw new Error("The upload id must be a lowercase UUID");
  if (!Number.isSafeInteger(file.size) || file.size < 1) throw new Error("Empty files can't be uploaded");
  if (!file.name.trim() || file.name.length > 1024) throw new Error("The attachment filename is invalid");
  return { id, file, sha256: await fileSha256(file, signal) };
}

function xhrPut(url: string, init: RequestInit, sent: (loaded: number) => void): Promise<Response> {
  return new Promise((resolve, reject) => {
    const request = new XMLHttpRequest();
    let watchdog: ReturnType<typeof setTimeout> | undefined;
    let stalled = false;
    const arm = () => {
      clearTimeout(watchdog);
      watchdog = setTimeout(() => {
        stalled = true;
        request.abort();
      }, stalledAfterMilliseconds);
    };
    const abort = () => request.abort();
    init.signal?.addEventListener("abort", abort, { once: true });
    const settle = () => {
      clearTimeout(watchdog);
      init.signal?.removeEventListener("abort", abort);
    };
    request.open("PUT", url);
    request.responseType = "blob";
    for (const [name, value] of new Headers(init.headers)) request.setRequestHeader(name, value);
    request.upload.onprogress = (event) => {
      arm();
      sent(event.loaded);
    };
    request.upload.onload = arm;
    request.onload = () => {
      settle();
      const length = request.getResponseHeader("content-length");
      resolve(
        new Response(request.response as Blob, {
          status: request.status,
          headers: length ? { "content-length": length } : {},
        }),
      );
    };
    request.onerror = () => {
      settle();
      reject(new UploadInterrupted("The upload connection failed"));
    };
    request.onabort = () => {
      settle();
      reject(
        stalled
          ? new UploadInterrupted("The upload stopped sending data")
          : (init.signal?.reason ?? new DOMException("Canceled", "AbortError")),
      );
    };
    arm();
    request.send(init.body as XMLHttpRequestBodyInit);
  });
}

async function replyBody(response: Response): Promise<Record<string, unknown> | undefined> {
  const limit = 64 * 1024;
  const declared = response.headers.get("content-length");
  if (declared && Number(declared) > limit) {
    await response.body?.cancel();
    return undefined;
  }
  const text = await response.text();
  if (text.length > limit) return undefined;
  try {
    return record(JSON.parse(text));
  } catch {
    return undefined;
  }
}

async function failure(response: Response) {
  const body = await replyBody(response);
  const message =
    typeof body?.error === "string" ? body.error : `The gateway answered HTTP ${response.status}.`;
  return [408, 429, 500, 502, 503, 504].includes(response.status)
    ? new UploadInterrupted(message)
    : new Error(message);
}

function storedFile(value: unknown): BrowserUploadedFile {
  const result = record(value);
  const path = requiredString(result.path, "uploaded host path");
  if (
    !path.startsWith("/") ||
    /[\0\r\n]/.test(path) ||
    path.split("/").some((part) => part === "." || part === "..")
  )
    throw new Error("The gateway returned an invalid uploaded host path");
  if (typeof result.bytes !== "number" || typeof result.sha256 !== "string")
    throw new Error("The gateway's upload reply could not be read.");
  return { path, bytes: result.bytes, sha256: result.sha256 };
}

export class BrowserUploadService {
  private readonly operations = new Set<AbortController>();
  private retired = false;

  constructor(
    readonly hostId: string,
    private readonly options: BrowserUploadOptions = {},
  ) {
    requiredString(hostId, "upload host");
  }

  async upload(
    upload: PreparedUpload,
    options: { signal?: AbortSignal; progress?: BrowserUploadProgress } = {},
  ): Promise<BrowserUploadedFile> {
    if (this.retired) throw new Error("The attachment upload service has been retired");
    options.signal?.throwIfAborted();
    const controller = new AbortController();
    const cancel = () => controller.abort(options.signal?.reason);
    options.signal?.addEventListener("abort", cancel, { once: true });
    this.operations.add(controller);
    try {
      const status = await this.offset(upload, controller.signal);
      if (typeof status !== "number") return this.verified(status, upload);
      let offset = status;
      for (;;) {
        options.progress?.({ confirmed: offset, sent: offset });
        const reply = await this.append(upload, offset, controller.signal, (loaded) =>
          options.progress?.({ confirmed: offset, sent: offset + loaded }),
        );
        if (typeof reply !== "number") return this.verified(reply, upload);
        if (reply <= offset || reply >= upload.file.size)
          throw new Error("The gateway reported an impossible upload offset.");
        offset = reply;
      }
    } catch (error) {
      if (error instanceof TypeError && !controller.signal.aborted)
        throw new UploadInterrupted(error.message);
      throw error;
    } finally {
      options.signal?.removeEventListener("abort", cancel);
      this.operations.delete(controller);
    }
  }

  async discard(id: string): Promise<void> {
    const response = await this.send(id, { method: "DELETE" });
    if (response.status !== 204 && response.status !== 409) throw await failure(response);
  }

  async uploadDictation(
    file: File,
    options: { signal?: AbortSignal } = {},
  ): Promise<BrowserUploadedFile & { uploadId: string }> {
    if (file.size > dictationWAVLimit)
      throw new Error(`Dictation upload must be between 1 and ${dictationWAVLimit} bytes`);
    if (activeDictationUploads >= 2)
      throw new Error("Two dictation uploads are already active. Try again after one finishes.");
    activeDictationUploads += 1;
    try {
      const uploadId = crypto.randomUUID();
      return {
        ...(await this.upload(await prepareUpload(uploadId, file, options.signal), options)),
        uploadId,
      };
    } finally {
      activeDictationUploads -= 1;
    }
  }

  dispose(): void {
    this.retired = true;
    for (const operation of this.operations) operation.abort();
  }

  private url(id: string, name?: string) {
    const base = `/api/hosts/${encodeURIComponent(this.hostId)}/uploads/${id}`;
    return name === undefined ? base : `${base}?name=${encodeURIComponent(name)}`;
  }
  private send(id: string, init: RequestInit) {
    return (this.options.fetch ?? fetch)(this.url(id), init);
  }
  private async offset(upload: PreparedUpload, signal: AbortSignal): Promise<number | BrowserUploadedFile> {
    const response = await this.send(upload.id, { method: "GET", signal });
    signal.throwIfAborted();
    if (response.status === 404) {
      await response.body?.cancel();
      throw new Error("Update this host's gateway to upload files.");
    }
    if (response.status !== 200) throw await failure(response);
    const body = await replyBody(response);
    if (!body || typeof body.offset !== "number" || !Number.isSafeInteger(body.offset))
      throw new Error("The gateway's upload status could not be read.");
    if (body.file !== undefined) return storedFile(body.file);
    if (body.offset < 0 || body.offset > upload.file.size)
      throw new Error("The gateway reported an impossible upload offset.");
    return body.offset;
  }
  private async append(
    upload: PreparedUpload,
    offset: number,
    signal: AbortSignal,
    sent: (loaded: number) => void,
  ): Promise<number | BrowserUploadedFile> {
    const part = upload.file.slice(offset, Math.min(upload.file.size, offset + uploadPartBytes));
    const init: RequestInit = {
      method: "PUT",
      signal,
      headers: {
        "Content-Type": "application/octet-stream",
        "X-RemoteCoder-Upload-Offset": String(offset),
        "X-RemoteCoder-Upload-Length": String(upload.file.size),
        "X-RemoteCoder-SHA256": upload.sha256,
      },
      body: part,
    };
    const url = this.url(upload.id, upload.file.name);
    const response =
      !this.options.fetch && typeof XMLHttpRequest !== "undefined"
        ? await xhrPut(url, init, sent)
        : await (this.options.fetch ?? fetch)(url, init);
    signal.throwIfAborted();
    if (response.status === 201) {
      const body = await replyBody(response);
      if (!body) throw new Error("The gateway's upload reply could not be read.");
      return storedFile(body);
    }
    if (response.status === 200) {
      const body = await replyBody(response);
      if (!body || typeof body.offset !== "number" || !Number.isSafeInteger(body.offset))
        throw new Error("The gateway's upload reply could not be read.");
      return body.offset;
    }
    if (response.status === 409) {
      await response.body?.cancel();
      throw new UploadInterrupted("The upload continued from another offset.");
    }
    throw await failure(response);
  }
  private verified(file: BrowserUploadedFile, upload: PreparedUpload): BrowserUploadedFile {
    if (file.sha256 !== upload.sha256 || file.bytes !== upload.file.size)
      throw new Error("The gateway stored a different file than was sent");
    return file;
  }
}
