import { expect, test } from "bun:test";
import { PhotoImages, type PhotoSource } from "../src/ui/chat/transcript/photo-images";

const source = (path: string): PhotoSource => ({ hostId: "host", cwd: "/repo", path, mimeType: "image/png" });

function harness(concurrency = 4) {
  const reads: {
    path: string;
    signal: AbortSignal;
    resolve(blob: Blob): void;
    reject(error: Error): void;
  }[] = [];
  const created: string[] = [];
  const revoked: string[] = [];
  let aspect: (url: string) => Promise<number> = async () => 1.5;
  const images = new PhotoImages(
    (photo, signal) =>
      new Promise<Blob>((resolve, reject) => reads.push({ path: photo.path, signal, resolve, reject })),
    (url) => aspect(url),
    {
      createObjectURL: () => {
        const url = `blob:${created.length}`;
        created.push(url);
        return url;
      },
      revokeObjectURL: (url) => revoked.push(url),
    },
    concurrency,
  );
  return {
    images,
    reads,
    created,
    revoked,
    failDecoding() {
      aspect = async () => {
        throw new Error("decode");
      };
    },
  };
}
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

test("consumers of one path share a read and its URL until the last one leaves", async () => {
  const { images, reads, revoked } = harness();
  let notified = 0;
  const first = images.acquire(source("/a.png"), () => notified++);
  const second = images.acquire(source("/a.png"), () => notified++);
  expect(reads).toHaveLength(1);
  reads[0]?.resolve(new Blob(["png"], { type: "image/png" }));
  await settle();
  expect(images.state(source("/a.png"))).toEqual({ status: "ready", url: "blob:0", aspect: 1.5 });
  expect(notified).toBe(2);
  first();
  expect(revoked).toEqual([]);
  second();
  expect(revoked).toEqual(["blob:0"]);
  expect(images.state(source("/a.png"))).toEqual({ status: "loading" });
});

test("leaving during a read aborts it and never publishes a URL", async () => {
  const { images, reads, created } = harness();
  const release = images.acquire(source("/a.png"), () => undefined);
  release();
  expect(reads[0]?.signal.aborted).toBe(true);
  reads[0]?.resolve(new Blob(["png"]));
  await settle();
  expect(created).toEqual([]);
});

test("reads wait for admission and gallery requests go first", async () => {
  const { images, reads } = harness(1);
  images.acquire(source("/strip-1.png"), () => undefined);
  images.acquire(source("/strip-2.png"), () => undefined);
  const leave = images.acquire(source("/strip-3.png"), () => undefined);
  images.acquire(source("/viewer.png"), () => undefined, true);
  leave();
  expect(reads.map((read) => read.path)).toEqual(["/strip-1.png"]);
  reads[0]?.resolve(new Blob(["png"], { type: "image/png" }));
  await settle();
  reads[1]?.resolve(new Blob(["png"], { type: "image/png" }));
  await settle();
  expect(reads.map((read) => read.path)).toEqual(["/strip-1.png", "/viewer.png", "/strip-2.png"]);
});

test("failures stay visible until retry, and undecodable images release their URL", async () => {
  const { images, reads, revoked, failDecoding } = harness();
  images.acquire(source("/a.png"), () => undefined);
  reads[0]?.reject(new Error("The file is too large to preview"));
  await settle();
  expect(images.state(source("/a.png"))).toEqual({
    status: "failed",
    error: "The file is too large to preview",
  });
  failDecoding();
  images.retry(source("/a.png"));
  expect(images.state(source("/a.png"))).toEqual({ status: "loading" });
  reads[1]?.resolve(new Blob(["not an image"]));
  await settle();
  expect(images.state(source("/a.png"))).toEqual({ status: "failed", error: "Image could not be displayed" });
  expect(revoked).toEqual(["blob:0"]);
});

test("dispose aborts reads, revokes URLs and refuses later work", async () => {
  const { images, reads, revoked } = harness();
  images.acquire(source("/ready.png"), () => undefined);
  images.acquire(source("/pending.png"), () => undefined);
  reads[0]?.resolve(new Blob(["png"], { type: "image/png" }));
  await settle();
  images.dispose();
  expect(reads[1]?.signal.aborted).toBe(true);
  expect(revoked).toEqual(["blob:0"]);
  images.acquire(source("/late.png"), () => undefined);
  expect(reads).toHaveLength(2);
});
