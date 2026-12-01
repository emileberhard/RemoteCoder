import { expect, test } from "bun:test";
import {
  commandShortcut,
  conflictingCommand,
  recordedKey,
  shortcutMatches,
} from "../src/ui/chat/chat-commands";
import { KeyboardShortcuts } from "../src/workspace/keyboard-shortcuts";
import { MemoryStorage } from "./fixtures/workspace";

test("overrides persist per command, clear to no shortcut and restore defaults", () => {
  const storage = new MemoryStorage();
  const shortcuts = new KeyboardShortcuts(storage, () => {});
  shortcuts.set("commandPalette", { key: "p", shift: true });
  shortcuts.set("settings", null);
  const reloaded = new KeyboardShortcuts(storage, () => {});
  expect(commandShortcut("commandPalette", reloaded.overrides)).toEqual({ key: "p", shift: true });
  expect(commandShortcut("settings", reloaded.overrides)).toBeUndefined();
  expect(commandShortcut("stop", reloaded.overrides)).toEqual({ key: "." });
  reloaded.reset();
  expect(new KeyboardShortcuts(storage, () => {}).overrides).toEqual({});
});

test("a binding conflicts with another command's effective shortcut, not with its own or a cleared default", () => {
  expect(conflictingCommand({ key: "k" }, "settings", {})).toBe("commandPalette");
  expect(conflictingCommand({ key: "k" }, "commandPalette", {})).toBeUndefined();
  expect(conflictingCommand({ key: "k" }, "settings", { commandPalette: null })).toBeUndefined();
});

test("undecodable saved shortcuts surface a restore error and start from defaults", () => {
  const storage = new MemoryStorage();
  storage.setItem("remotecoder.web.keyboard.chatShortcuts.v1", '{"stop":{"key":7}}');
  const shortcuts = new KeyboardShortcuts(storage, () => {});
  expect(shortcuts.restoreError).toBe("Invalid saved shortcut key");
  expect(shortcuts.overrides).toEqual({});
});

test("a recorded shortcut matches the same key event, including shifted and option digits", () => {
  for (const event of [
    { key: "!", code: "Digit1", metaKey: true, ctrlKey: true, altKey: false, shiftKey: true },
    { key: "¡", code: "Digit1", metaKey: true, ctrlKey: true, altKey: true, shiftKey: false },
    { key: "π", code: "KeyP", metaKey: true, ctrlKey: true, altKey: true, shiftKey: false },
    { key: "Enter", code: "Enter", metaKey: true, ctrlKey: true, altKey: false, shiftKey: false },
  ]) {
    const recorded = recordedKey(event);
    if (!recorded || !("shortcut" in recorded)) throw new Error(`Not recorded: ${event.key}`);
    expect(shortcutMatches(event, recorded.shortcut)).toBe(true);
    expect(shortcutMatches({ ...event, shiftKey: !event.shiftKey }, recorded.shortcut)).toBe(false);
  }
});
