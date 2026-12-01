import { afterEach, expect, test } from "bun:test";
import type { BrowserUploadedFile } from "../src/platform/uploads";
import type { UploadFile } from "../src/workspace/attachment-uploads";
import { cleanupWorkspaces, deferred, setup } from "./fixtures/workspace";

afterEach(cleanupWorkspaces);

type Call = {
  name: string;
  signal: AbortSignal;
  progress(fraction: number): void;
  done: ReturnType<typeof deferred<BrowserUploadedFile>>;
  fail(error: Error): void;
};

async function uploading() {
  const calls: Call[] = [];
  const uploadFile: UploadFile = (_hostId, file, { signal, progress }) => {
    const done = deferred<BrowserUploadedFile>();
    let fail: (error: Error) => void = () => undefined;
    const failed = new Promise<never>((_resolve, reject) => {
      fail = reject;
    });
    signal.addEventListener("abort", () => fail(new DOMException("Canceled", "AbortError") as Error));
    calls.push({ name: file.name, signal, progress, done, fail });
    return Promise.race([done.promise, failed]);
  };
  const { workspace } = await setup(["mini"], undefined, true, uploadFile);
  workspace.updateDraft({ text: "With files" });
  return { workspace, calls };
}
const file = (name: string) => new File(["content"], name, { type: "text/plain" });
const stored = (name: string): BrowserUploadedFile => ({
  path: `/uploads/${name}`,
  bytes: 7,
  sha256: "a".repeat(64),
});
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

test("uploads run four at a time with per-file progress, and send waits for all of them", async () => {
  const { workspace, calls } = await uploading();
  workspace.attachFiles(["a", "b", "c", "d", "e"].map(file));
  expect(calls.map((call) => call.name)).toEqual(["a", "b", "c", "d"]);
  expect(workspace.pendingUploads.map((upload) => upload.state.status)).toEqual([
    "uploading",
    "uploading",
    "uploading",
    "uploading",
    "waiting",
  ]);
  calls[0]?.progress(1);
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
  calls[0]?.fail(new Error("Network dropped"));
  await settle();
  expect(workspace.pendingUploads.map((upload) => upload.state)).toEqual([
    { status: "failed", error: "Network dropped" },
    { status: "uploading", fraction: 0 },
  ]);
  const failed = workspace.pendingUploads[0];
  if (!failed) throw new Error("Missing failed upload");
  workspace.retryUpload(failed.id);
  expect(calls).toHaveLength(3);
  calls[2]?.done.resolve(stored("a"));
  calls[1]?.done.resolve(stored("b"));
  await settle();
  expect(workspace.draft.attachments.map((attachment) => attachment.name).sort()).toEqual(["a", "b"]);
});

test("removing a pending tile aborts its upload and never attaches it", async () => {
  const { workspace, calls } = await uploading();
  workspace.attachFiles([file("a")]);
  const pending = workspace.pendingUploads[0];
  if (!pending) throw new Error("Missing pending upload");
  workspace.removeUpload(pending.id);
  expect(calls[0]?.signal.aborted).toBe(true);
  calls[0]?.done.resolve(stored("a"));
  await settle();
  expect(workspace.pendingUploads).toHaveLength(0);
  expect(workspace.draft.attachments).toHaveLength(0);
});

test("attachments are capped at eight including pending uploads", async () => {
  const { workspace } = await uploading();
  workspace.attachFiles(["a", "b", "c", "d", "e", "f"].map(file));
  expect(() => workspace.attachFiles(["g", "h", "i"].map(file))).toThrow(
    "Attach up to eight files per message",
  );
  expect(workspace.pendingUploads).toHaveLength(6);
});
