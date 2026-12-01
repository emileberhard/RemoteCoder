import { afterEach, expect, test } from "bun:test";
import { type BrowserUploadedFile, UploadInterrupted } from "../src/platform/uploads";
import type { UploadTransport } from "../src/workspace/attachment-uploads";
import { cleanupWorkspaces, deferred, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

type Call = {
  id: string;
  name: string;
  signal: AbortSignal;
  progress(progress: { confirmed: number; sent: number }): void;
  done: ReturnType<typeof deferred<BrowserUploadedFile>>;
  fail(error: Error): void;
};

async function uploading() {
  const calls: Call[] = [];
  const discarded: string[] = [];
  const transport: UploadTransport = {
    upload: (_hostId, upload, { signal, progress }) => {
      const done = deferred<BrowserUploadedFile>();
      let fail: (error: Error) => void = () => undefined;
      const failed = new Promise<never>((_resolve, reject) => {
        fail = reject;
      });
      signal.addEventListener("abort", () => fail(new DOMException("Canceled", "AbortError") as Error));
      calls.push({ id: upload.id, name: upload.file.name, signal, progress, done, fail });
      return Promise.race([done.promise, failed]);
    },
    discard: async (_hostId, id) => {
      discarded.push(id);
    },
  };
  const { workspace, harness } = await setup(["mini"], undefined, true, transport);
  workspace.updateDraft({ text: "With files" });
  return { workspace, harness, calls, discarded };
}
const file = (name: string) => new File(["content"], name, { type: "text/plain" });
const stored = (name: string): BrowserUploadedFile => ({
  path: `/uploads/${name}`,
  bytes: 7,
  sha256: "a".repeat(64),
});
const settle = () => new Promise((resolve) => setTimeout(resolve, 5));

test("uploads run four at a time with per-file progress, and send waits for all of them", async () => {
  const { workspace, calls } = await uploading();
  workspace.attachFiles(["a", "b", "c", "d", "e"].map(file));
  await settle();
  expect(calls.map((call) => call.name)).toEqual(["a", "b", "c", "d"]);
  expect(workspace.pendingUploads.map((upload) => upload.state.status)).toEqual([
    "uploading",
    "uploading",
    "uploading",
    "uploading",
    "waiting",
  ]);
  calls[0]?.progress({ confirmed: 0, sent: 7 });
  expect(workspace.pendingUploads[0]?.state).toEqual({ status: "uploading", fraction: 0.99 });
  await expect(workspace.send()).rejects.toThrow("Wait for files to finish uploading");
  calls[0]?.done.resolve(stored("a"));
  await settle();
  expect(workspace.draft.attachments.map((attachment) => attachment.path)).toEqual(["/uploads/a"]);
  expect(calls.map((call) => call.name)).toContain("e");
  for (const call of calls.slice(1)) call.done.resolve(stored(call.name));
  await settle();
  expect(workspace.pendingUploads).toHaveLength(0);
  expect(workspace.draft.attachments).toHaveLength(5);
});

test("one failed upload leaves the others running and retries on request", async () => {
  const { workspace, calls } = await uploading();
  workspace.attachFiles([file("a"), file("b")]);
  await settle();
  calls[0]?.fail(new Error("The gateway stored a different file than was sent"));
  await settle();
  expect(workspace.pendingUploads.map((upload) => upload.state)).toEqual([
    { status: "failed", error: "The gateway stored a different file than was sent" },
    { status: "uploading", fraction: 0 },
  ]);
  const failed = workspace.pendingUploads[0];
  if (!failed) throw new Error("Missing failed upload");
  workspace.retryUpload(failed.id);
  await settle();
  expect(calls).toHaveLength(3);
  calls[2]?.done.resolve(stored("a"));
  calls[1]?.done.resolve(stored("b"));
  await settle();
  expect(workspace.draft.attachments.map((attachment) => attachment.name).sort()).toEqual(["a", "b"]);
});

test("removing a pending tile aborts its upload, discards the gateway session and never attaches it", async () => {
  const { workspace, calls, discarded } = await uploading();
  workspace.attachFiles([file("a")]);
  await settle();
  const pending = workspace.pendingUploads[0];
  if (!pending) throw new Error("Missing pending upload");
  workspace.removeUpload(pending.id);
  expect(calls[0]?.signal.aborted).toBe(true);
  expect(discarded).toEqual([pending.id]);
  calls[0]?.done.resolve(stored("a"));
  await settle();
  expect(workspace.pendingUploads).toHaveLength(0);
  expect(workspace.draft.attachments).toHaveLength(0);
});

test("an interrupted upload pauses at its progress and the host reconnecting resumes the same session", async () => {
  const { workspace, harness, calls } = await uploading();
  workspace.attachFiles([file("a")]);
  await settle();
  calls[0]?.progress({ confirmed: 0, sent: 3 });
  calls[0]?.fail(new UploadInterrupted("The upload connection failed"));
  await settle();
  expect(workspace.pendingUploads[0]?.state).toEqual({ status: "paused", fraction: 3 / 7 });
  harness.emit("daemon/ready", {});
  await settle();
  const id = calls[0]?.id ?? "";
  expect(calls.map((call) => call.id)).toEqual([id, id]);
  calls[1]?.done.resolve(stored("a"));
  await settle();
  expect(workspace.draft.attachments.map((attachment) => attachment.id)).toEqual([id]);
});

test("more than eight files and files over 50 MiB are accepted; empty files are refused", async () => {
  const { workspace } = await uploading();
  workspace.attachFiles(Array.from({ length: 12 }, (_, index) => file(`f${index}`)));
  class LargeFile extends File {
    override get size() {
      return 60 * 1024 * 1024;
    }
  }
  workspace.attachFiles([new LargeFile(["x"], "large.bin")]);
  expect(workspace.pendingUploads).toHaveLength(13);
  expect(() => workspace.attachFiles([new File([], "empty.txt")])).toThrow("Empty files can't be uploaded");
});
