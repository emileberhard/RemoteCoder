import { expect, spyOn, test } from "bun:test";
import { downloadPlaybackClip, playbackClientIds, readPlaybackClips } from "./dictation-playback";

const example = {
  uploadId: "dd781352-e9ce-478a-a8bc-4b46393eb41c",
  sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  path: "/uploads/test.wav",
  bytes: 3,
};

test("requests ordered exact merged and primary IDs, admitting sparse wire ordinals without reassigning them", async () => {
  const signal = new AbortController().signal;
  expect(playbackClientIds(example.uploadId, [example.uploadId.toUpperCase()])).toEqual([example.uploadId]);
  const clientIds = playbackClientIds("last", ["last", "first", "first"]);
  const transport = {
    request: async (method: string, params: unknown) => {
      expect(method).toBe("dictation/playback/read");
      expect(params).toEqual({ threadId: "thread", clientIds: ["first", "last"] });
      return {
        clips: [
          { ...example, clientId: "first", ordinal: 2 },
          { ...example, clientId: "last", ordinal: 0, standalone: true },
        ],
      };
    },
  };
  const clips = await readPlaybackClips(transport, { threadId: "thread", clientIds }, signal);
  expect(clips.map(({ clientId, ordinal, standalone }) => [clientId, ordinal, standalone])).toEqual([
    ["first", 2, false],
    ["last", 0, true],
  ]);
});

test.each([
  { clientId: "foreign-message", ordinal: 0 },
  { clientId: "", ordinal: 1 },
  { clientId: "", ordinal: 0, sha256: "f".repeat(64) },
])("rejects mismatched draft playback metadata: %j", async (changes) => {
  const { uploadId, sha256 } = example;
  await expect(
    readPlaybackClips(
      { request: async () => ({ clips: [{ ...example, ...changes }] }) },
      { uploadId, sha256 },
      new AbortController().signal,
    ),
  ).rejects.toThrow("Recording details are unavailable");
});

test("downloads on the exact browser host path and rejects even same-size replacement bytes", async () => {
  const received = ["abc", "abd", "ab"];
  const mockFetch = async (url: Parameters<typeof fetch>[0], init?: Parameters<typeof fetch>[1]) => {
    expect(url).toBe("/api/hosts/mini/download");
    expect(JSON.parse(String(init?.body))).toEqual({ path: example.path });
    return new Response(received.shift());
  };
  const fetcher = spyOn(globalThis, "fetch").mockImplementation(
    Object.assign(mockFetch, { preconnect: fetch.preconnect }),
  );
  const signal = new AbortController().signal;
  const clip = { ...example, clientId: "message", ordinal: 0, standalone: true };
  try {
    expect(await (await downloadPlaybackClip("mini", clip, signal)).text()).toBe("abc");
    await expect(downloadPlaybackClip("mini", clip, signal)).rejects.toThrow("contents changed");
    await expect(downloadPlaybackClip("mini", clip, signal)).rejects.toThrow("size changed");
  } finally {
    fetcher.mockRestore();
  }
});
