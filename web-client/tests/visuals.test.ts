import { expect, test } from "bun:test";
import { verifiedVisual, visualDocument, visualHeaders } from "../server/visuals";

const sha256 = (text: string) => new Bun.CryptoHasher("sha256").update(text).digest("hex");

test("visual documents run sandboxed without the bridge origin", () => {
  const policy = visualHeaders["Content-Security-Policy"];
  expect(policy).toStartWith("sandbox allow-scripts ");
  expect(policy).not.toContain("allow-same-origin");
  expect(policy).toContain("frame-ancestors 'self'");
});

test("the prelude leads every visual so the visual's own markup cannot hide it", () => {
  const html = "<!-- template: <head> --><section>Chart</section>";
  const document = visualDocument(html);
  expect(document).toStartWith("<!doctype html><style>:root{color-scheme");
  expect(document).toEndWith(`</script>${html}`);
});

test("a visual is served only when its bytes match the reference", async () => {
  const html = "<p>Chart</p>";
  expect(await verifiedVisual(new Response(html), sha256(html))).toBe(html);
  await expect(verifiedVisual(new Response(html), sha256("<p>Other</p>"))).rejects.toThrow("reference");
  const oversized = "x".repeat(2 * 1024 * 1024 + 1);
  await expect(verifiedVisual(new Response(oversized), sha256(oversized))).rejects.toThrow("2 MiB");
});

import { unzipSync } from "fflate";
import { parseVersion, VisualBundles } from "../server/visual-bundles";

test("the frame can read listed files only, and a warm caption edit shares verified bytes", async () => {
  const media = "abcdef",
    values = new Map<string, string>();
  let reads = 0;
  const host = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request) {
      if (request.headers.get("authorization") !== "Bearer fixture")
        return new Response(null, { status: 401 });
      const path = new URL(request.url).pathname;
      if (path.endsWith("video.mp4") && request.headers.has("range"))
        return new Response("cd", { status: 206, headers: { "Content-Range": "bytes 2-3/6" } });
      if (path.endsWith("video.mp4")) reads++;
      return new Response(values.get(path));
    },
  });
  try {
    let valid = true;
    const bridge = new VisualBundles(async () => {
      if (!valid) throw Error("expired");
      return "fixture";
    }, "https://bridge.test");
    for (const caption of ["One", "Two"]) {
      const html = `<p>${caption}`;
      const raw = JSON.stringify({
        version: 1,
        entry: "index.html",
        files: {
          "index.html": { sha256: sha256(html), bytes: html.length, mime: "text/html" },
          "video.mp4": { sha256: sha256(media), bytes: 6, mime: "video/mp4" },
        },
      });
      const digest = sha256(raw);
      expect(() => parseVersion(new TextEncoder().encode(raw), "f".repeat(64))).toThrow();
      values.set(`/visuals/${digest}/manifest`, raw);
      values.set(`/visuals/${digest}/files/index.html`, html);
      values.set(`/visuals/${digest}/files/video.mp4`, media);
      const access = { digest, session: "test", host: "host", url: host.url.href };
      const page = await bridge.page(access, new URL("https://bridge.test/"));
      const base = (await page?.text())?.match(/<base href="([^"]+)"/)?.[1];
      expect(base).toBeTruthy();
      const asset = (name: string, headers?: Record<string, string>) => {
        const url = new URL(name, base);
        return bridge.asset(new Request(url, { headers }), url);
      };
      expect((await asset("secret")).status).toBe(404);
      expect(await (await asset("video.mp4", { Range: "bytes=2-3" })).text()).toBe("cd");
      expect(await (await asset("video.mp4")).text()).toBe(media);
      const archive = await bridge.page(access, new URL("https://bridge.test/?export=1"));
      expect(archive?.headers.get("Content-Type")).toBe("application/zip");
      if (!archive) throw Error("Missing archive");
      expect(
        new TextDecoder().decode(unzipSync(new Uint8Array(await archive.arrayBuffer()))["video.mp4"]),
      ).toBe(media);
      valid = false;
      expect((await asset("video.mp4")).status).toBe(404);
      valid = true;
    }
    expect(reads).toBe(1);
  } finally {
    host.stop(true);
  }
});
