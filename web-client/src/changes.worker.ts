import { prepareReviewFiles } from "./ui/chat/changes/change-review-preparation";

self.addEventListener(
  "message",
  ({ data }: MessageEvent<{ id: number; files: { patch: string; path?: string }[] }>) => {
    try {
      self.postMessage({ id: data.id, files: prepareReviewFiles(data.files) });
    } catch (error) {
      self.postMessage({
        id: data.id,
        error: error instanceof Error ? error.message : "The changes could not be prepared",
      });
    }
  },
);
