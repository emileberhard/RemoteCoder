import type { Meta, StoryObj } from "@storybook/react-vite";
import { useState } from "react";
import { expect } from "storybook/test";
import { waveformPeaks } from "../src/platform/dictation-playback";
import { pcm16WAV } from "../src/platform/transcription";
import { DraftRecordingPill } from "../src/ui/chat/composer/draft-recording";
import {
  RecordingPlaybackProvider,
  RecordingPlayer,
  RecordingTranscript,
} from "../src/ui/chat/recording-player";
import "../src/styles.css";

const durationMs = 6000;
const rate = 16000;
const samples = Float32Array.from({ length: (rate * durationMs) / 1000 }, (_, index) => {
  const time = index / rate;
  const envelope = Math.abs(Math.sin(time * 4)) * (0.25 + 0.6 * Math.abs(Math.sin(time * 1.8)));
  return Math.sin(time * 220 * 2 * Math.PI) * envelope * Math.min(time, 6 - time, 1);
});
const local = {
  id: "synthetic-tone",
  blob: new Blob([pcm16WAV(samples, rate)], { type: "audio/wav" }),
  durationMs,
  levels: waveformPeaks(samples),
};
const transcript =
  "Replace the title with the shorter version from the introduction. Keep the two examples about the calendar and the timers. Add the opening hours in a second paragraph. Check that the labels fit across the narrow screen before we send the preview.";
const load = async () => local;

const meta = {
  component: RecordingPlayer,
  decorators: [
    (Story) => (
      <RecordingPlaybackProvider scope="story">
        <main style={{ maxWidth: 430, margin: "auto" }}>
          <Story />
        </main>
      </RecordingPlaybackProvider>
    ),
  ],
} satisfies Meta<typeof RecordingPlayer>;
export default meta;
type Story = StoryObj<typeof meta>;

function Draft({ pending = false }: { pending?: boolean }) {
  const [disposition, setDisposition] = useState<"recorded" | "text" | "removed">("recorded");
  return disposition === "recorded" ? (
    <DraftRecordingPill
      playerKey={local.id}
      local={local}
      load={load}
      pending={pending}
      remove={() => setDisposition("removed")}
      convert={pending ? undefined : () => setDisposition("text")}
    />
  ) : (
    <textarea aria-label="Message" defaultValue={disposition === "text" ? transcript : ""} />
  );
}

export const Transcribing: Story = {
  render: () => <Draft pending />,
};

export const DraftReady: Story = {
  render: () => <Draft />,
};

export const ConvertToText: Story = {
  render: () => <Draft />,
  play: async ({ canvas, userEvent }) => {
    await userEvent.click(canvas.getByRole("button", { name: "Convert recording to text" }));
    await expect(canvas.getByRole("textbox", { name: "Message" })).toHaveValue(transcript);
  },
};

export const RemoveDraft: Story = {
  render: () => <Draft />,
  play: async ({ canvas, userEvent }) => {
    await userEvent.click(canvas.getByRole("button", { name: "Remove recording" }));
    await expect(canvas.getByRole("textbox", { name: "Message" })).toHaveValue("");
  },
};

export const Sent: Story = {
  render: () => (
    <article className="user-row">
      <div className="user-bubble">
        <RecordingPlayer sent load={load} durationMs={local.durationMs} levels={local.levels} />
        <RecordingTranscript>{transcript}</RecordingTranscript>
      </div>
    </article>
  ),
  play: async ({ canvas, userEvent }) => {
    const more = await canvas.findByRole("button", { name: "Show more" });
    await expect(more).toHaveAttribute("aria-expanded", "false");
    await userEvent.click(more);
    await expect(canvas.getByRole("button", { name: "Show less" })).toHaveAttribute("aria-expanded", "true");
    await userEvent.click(canvas.getByRole("button", { name: "Show less" }));
    await expect(canvas.getByRole("button", { name: "Show more" })).toHaveAttribute("aria-expanded", "false");
    await userEvent.click(canvas.getByRole("button", { name: "Playback speed 1 times" }));
    await expect(canvas.getByRole("button", { name: "Playback speed 1.5 times" })).toBeVisible();
    await userEvent.click(canvas.getByRole("button", { name: "Play recording" }));
    await userEvent.click(await canvas.findByRole("button", { name: "Pause recording" }));
    await expect(await canvas.findByRole("button", { name: "Play recording" })).toBeEnabled();
  },
};

export const RemovedUpload: Story = {
  render: () => (
    <article className="user-row">
      <div className="user-bubble">
        <RecordingPlayer
          sent
          load={async () => {
            throw new Error("Synthetic expired upload");
          }}
          durationMs={local.durationMs}
          levels={local.levels}
        />
        <RecordingTranscript>{transcript}</RecordingTranscript>
      </div>
    </article>
  ),
  play: async ({ canvas, userEvent }) => {
    await userEvent.click(canvas.getByRole("button", { name: "Play recording" }));
    await expect(await canvas.findByRole("status")).toHaveTextContent("Recording unavailable");
    await userEvent.click(await canvas.findByRole("button", { name: "Show more" }));
    await expect(canvas.getByText(transcript)).toBeVisible();
  },
};
