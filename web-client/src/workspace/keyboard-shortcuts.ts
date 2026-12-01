export type StoredShortcut = Readonly<{ key: string; control?: true; option?: true; shift?: true }>;
export type ShortcutOverrides = Readonly<Record<string, StoredShortcut | null>>;

const storageKey = "remotecoder.web.keyboard.chatShortcuts.v1";
const commandPattern = /^[a-zA-Z0-9]{1,64}$/;

export function shortcutOverrides(value: unknown): ShortcutOverrides {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Invalid saved shortcuts");
  const entries = Object.entries(value);
  if (entries.length > 128) throw new Error("Too many saved shortcuts");
  return Object.fromEntries(
    entries.map(([command, raw]) => {
      if (!commandPattern.test(command)) throw new Error("Invalid saved shortcut command");
      if (raw === null) return [command, null];
      const shortcut = raw as Record<string, unknown>;
      if (typeof shortcut.key !== "string" || !shortcut.key || shortcut.key.length > 16)
        throw new Error("Invalid saved shortcut key");
      return [
        command,
        {
          key: shortcut.key,
          ...(shortcut.control === true ? { control: true } : {}),
          ...(shortcut.option === true ? { option: true } : {}),
          ...(shortcut.shift === true ? { shift: true } : {}),
        },
      ];
    }),
  );
}

export class KeyboardShortcuts {
  private current: ShortcutOverrides = {};
  restoreError?: string;
  constructor(
    private readonly storage: Storage | undefined,
    private readonly publish: () => void,
  ) {
    try {
      const raw = storage?.getItem(storageKey);
      if (raw) this.current = shortcutOverrides(JSON.parse(raw));
    } catch (error) {
      this.restoreError = error instanceof Error ? error.message : "Saved shortcuts could not be read";
    }
  }
  get overrides() {
    return this.current;
  }
  set(command: string, shortcut: StoredShortcut | null) {
    this.save({ ...this.current, [command]: shortcut });
  }
  reset() {
    this.storage?.removeItem(storageKey);
    this.current = {};
    this.restoreError = undefined;
    this.publish();
  }
  private save(next: ShortcutOverrides) {
    const validated = shortcutOverrides(next);
    this.storage?.setItem(storageKey, JSON.stringify(validated));
    this.current = validated;
    this.restoreError = undefined;
    this.publish();
  }
}
