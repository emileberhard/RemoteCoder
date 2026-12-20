import { zipSync } from "fflate";
import {
  cappedBytes,
  exportedVisual,
  exportedVisualHeaders,
  visualDigestPattern,
  visualDocument,
  visualHeaders,
} from "./visuals";

type FileRecord = { sha256: string; bytes: number; mime: string };
type Version = { version: number; entry: string; files: Record<string, FileRecord> };
type Access = { session: string; host: string; url: string; digest: string };
type Grant = Access & { expires: number; version: Version };
type Gateway = (access: Access) => Promise<string>;
const hash = (bytes: Uint8Array) => new Bun.CryptoHasher("sha256").update(bytes).digest("hex");
const decode = (bytes: Uint8Array) => new TextDecoder("utf-8", { fatal: true }).decode(bytes);
const max = 256 << 20;
export function parseVersion(bytes: Uint8Array, digest: string): Version {
  const version: Version = JSON.parse(decode(bytes));
  const files = Object.entries(version.files);
  const entry = version.files["index.html"];
  if (
    version.entry !== "index.html" ||
    !entry ||
    entry.bytes > 16 << 20 ||
    files.length > 2048 ||
    !(version.version === 1
      ? hash(bytes) === digest
      : version.version === 0 && files.length === 1 && entry.sha256 === digest)
  )
    throw Error("Invalid visual version");
  const sizes = new Map<string, number>();
  let size = version.version ? bytes.length : 0;
  for (const [path, file] of files) {
    const previous = sizes.get(file.sha256);
    if (previous === undefined) {
      sizes.set(file.sha256, file.bytes);
      size += file.bytes;
    } else if (previous !== file.bytes) throw Error("Conflicting visual file sizes");
    if (
      path.includes("\\") ||
      path.includes(":") ||
      path.includes("\0") ||
      path.split("/").some((part) => !part || part === "." || part === "..") ||
      !Number.isSafeInteger(file.bytes) ||
      file.bytes < 0 ||
      size > max ||
      !visualDigestPattern.test(file.sha256) ||
      typeof file.mime !== "string"
    )
      throw Error("Invalid visual file");
  }
  return version;
}
export class VisualBundles {
  private grants = new Map<string, Grant>();
  private cache = new Map<string, Uint8Array<ArrayBuffer>>();
  private pending = new Map<string, Promise<Uint8Array<ArrayBuffer>>>();
  private bytes = 0;
  constructor(
    private readonly authorize: Gateway,
    private readonly origin: string,
  ) {}
  private async get(access: Access, path: string, range?: string, signal?: AbortSignal) {
    const token = await this.authorize(access);
    const headers = new Headers({ Authorization: `Bearer ${token}`, "Accept-Encoding": "identity" });
    if (range) headers.set("Range", range);
    return fetch(new URL(`/visuals/${access.digest}/${path}`, access.url), {
      headers,
      redirect: "error",
      signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(120000)]) : AbortSignal.timeout(120000),
    });
  }
  private async full(access: Access, path: string, file: FileRecord) {
    await this.authorize(access);
    const key = JSON.stringify([access.host, access.url, file.sha256]);
    const cached = this.cache.get(key);
    if (cached) {
      this.cache.delete(key);
      this.cache.set(key, cached);
      return cached;
    }
    const running = this.pending.get(key);
    if (running) return running;
    const task = this.read(access, path, file, key);
    this.pending.set(key, task);
    try {
      return await task;
    } finally {
      this.pending.delete(key);
    }
  }
  private async read(access: Access, path: string, file: FileRecord, key: string) {
    const response = await this.get(access, `files/${path.split("/").map(encodeURIComponent).join("/")}`);
    if (response.status !== 200) {
      await response.body?.cancel();
      throw Error("Missing file");
    }
    const bytes = await cappedBytes(response, "Visual file", file.bytes);
    if (bytes.length !== file.bytes || hash(bytes) !== file.sha256) throw Error("Invalid visual bytes");
    for (const [old, value] of this.cache) {
      if (this.bytes + bytes.length <= max && this.cache.size < 4096) break;
      this.cache.delete(old);
      this.bytes -= value.length;
    }
    this.cache.set(key, bytes);
    this.bytes += bytes.length;
    return bytes;
  }
  async page(access: Access, url: URL) {
    const response = await this.get(access, "manifest");
    if (response.status === 404) {
      await response.body?.cancel();
      return undefined;
    }
    if (!response.ok) {
      await response.body?.cancel();
      throw Error("Visual unavailable");
    }
    const version = parseVersion(await cappedBytes(response, "Manifest", 4 << 20), access.digest);
    const entry = version.files["index.html"];
    if (!entry) throw Error("Missing entry");
    const html = decode(await this.full(access, "index.html", entry));
    const files = Object.entries(version.files);
    const title = encodeURIComponent((url.searchParams.get("filename") || "Visual").replaceAll("/", "-"));
    if (url.searchParams.has("export")) {
      if (files.reduce((sum, [, f]) => sum + f.bytes, 0) > max)
        throw Error("Expanded archive exceeds 256 MiB");
      const result = exportedVisual(html, url.searchParams.get("theme"));
      if (files.length === 1)
        return new Response(result, {
          headers: {
            ...exportedVisualHeaders,
            "Content-Disposition": `attachment; filename*=UTF-8''${title}.html`,
          },
        });
      const entries: Record<string, Uint8Array> = Object.create(null);
      for (const [name, file] of files)
        entries[name] =
          name === "index.html" ? new TextEncoder().encode(result) : await this.full(access, name, file);
      return new Response(zipSync(entries, { level: 0 }), {
        headers: {
          "Content-Type": "application/zip",
          "Cache-Control": "no-store",
          "Content-Disposition": `attachment; filename*=UTF-8''${title}.zip`,
        },
      });
    }
    if (files.length === 1) return new Response(visualDocument(html), { headers: visualHeaders });
    const now = Date.now();
    for (const [key, grant] of this.grants)
      if (grant.expires <= now || this.grants.size >= 256) this.grants.delete(key);
    const token = crypto.randomUUID();
    this.grants.set(token, { ...access, expires: now + 3600000, version });
    const base = new URL(`/api/visual-assets/${token}/`, this.origin).href;
    const policy = visualHeaders["Content-Security-Policy"]
      .replace("base-uri 'none'", `base-uri ${base}`)
      .replaceAll("src https:", `src ${base} https:`);
    return new Response(visualDocument(`<base href="${base}">${html}`), {
      headers: { ...visualHeaders, "Content-Security-Policy": policy, "Cache-Control": "no-store" },
    });
  }
  async asset(request: Request, url: URL) {
    const match = url.pathname.match(/^\/api\/visual-assets\/([\da-f-]+)\/(.+)$/);
    const access = match?.[1] && this.grants.get(match[1]);
    if (!access || !match?.[2] || access.expires <= Date.now() || !["GET", "HEAD"].includes(request.method))
      return new Response(null, { status: 404 });
    try {
      const path = decodeURIComponent(match[2]);
      const file = Object.hasOwn(access.version.files, path) ? access.version.files[path] : undefined;
      if (!file) return new Response(null, { status: 404 });
      const headers = new Headers({
        "Content-Type": file.mime,
        "X-Content-Type-Options": "nosniff",
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Expose-Headers": "Content-Range, Accept-Ranges",
        "Cross-Origin-Resource-Policy": "cross-origin",
        "Cache-Control": "private, no-store",
        "Referrer-Policy": "no-referrer",
        "Content-Security-Policy": "sandbox; default-src 'none'",
        "Accept-Ranges": "bytes",
      });
      if (request.method === "HEAD") {
        await this.authorize(access);
        headers.set("Content-Length", String(file.bytes));
        return new Response(null, { headers });
      }
      const range = request.headers.get("Range");
      if (range && /^(audio|video)\//.test(file.mime)) {
        const cached = this.cache.get(JSON.stringify([access.host, access.url, file.sha256]));
        if (cached) {
          await this.authorize(access);
          const parts = /^bytes=([0-9]*)-([0-9]*)$/.exec(range);
          const start = parts?.[1] ? Number(parts[1]) : Math.max(0, file.bytes - Number(parts?.[2]));
          const end = parts?.[2] && parts[1] ? Math.min(file.bytes, Number(parts[2]) + 1) : file.bytes;
          if (!parts || start >= end) {
            headers.set("Content-Range", `bytes */${file.bytes}`);
            return new Response(null, { status: 416, headers });
          }
          headers.set("Content-Range", `bytes ${start}-${end - 1}/${file.bytes}`);
          headers.set("Content-Length", String(end - start));
          return new Response(cached.subarray(start, end), { status: 206, headers });
        }
        const upstream = await this.get(
          access,
          `files/${path.split("/").map(encodeURIComponent).join("/")}`,
          range,
          request.signal,
        );
        if (![206, 416].includes(upstream.status)) {
          await upstream.body?.cancel();
          throw Error("Bad range");
        }
        for (const name of ["Content-Length", "Content-Range"]) {
          const v = upstream.headers.get(name);
          if (v) headers.set(name, v);
        }
        return new Response(upstream.body, { status: upstream.status, headers });
      }
      const data = await this.full(access, path, file);
      headers.set("Content-Length", String(data.length));
      return new Response(data, { headers });
    } catch {
      return new Response(null, { status: 404 });
    }
  }
}
