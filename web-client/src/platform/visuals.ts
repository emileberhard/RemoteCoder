import type { LiveCommand } from "./live-command";
import { type VisualCommand, type VisualRequest, visualRequest } from "./visual-requests";

export type VisualTheme = Readonly<Record<string, string>>;
export type VisualPageHandler = Readonly<{
  send(text: string): Promise<void>;
  load(): Promise<string | null>;
  save(json: string): Promise<void>;
  run(command: VisualCommand): Promise<unknown>;
  start(command: VisualCommand): LiveCommand;
  reportError(message: string): void;
  pin?(label: string, selector: string): void;
  unpin?(selector: string): void;
  place?(place: VisualPlace): void;
}>;
export type VisualScroll = Readonly<{ x: number; y: number }>;
export type VisualPlace = VisualScroll & Readonly<{ typing: boolean }>;
export type VisualPointState = Readonly<{ point: boolean; pins: readonly { n: number; selector: string }[] }>;
type Bridge = { port: MessagePort; running: number; sending: boolean; live: Map<number, LiveCommand> };
type Visual = {
  block: HTMLElement;
  root: Element | null;
  url: string;
  title: string;
  height: number;
  near: boolean;
  onscreen: boolean;
  page: VisualPageHandler;
  tall?: () => void;
  pointState?: VisualPointState;
  scroll?: VisualScroll;
  frame?: HTMLIFrameElement;
  handshake?: "awaiting" | "done";
  bridge?: Bridge;
};
type Watch = { root: Element | null; near: IntersectionObserver; onscreen: IntersectionObserver };

const liveLimit = 8;
const transcriptHeights = 3;
const tallMemory = 256;

export class BrowserVisualFrames {
  private readonly visuals = new Set<Visual>();
  private readonly viewers = new Set<Visual>();
  private readonly tallVisuals = new Set<string>();
  private watch?: Watch;
  private theme: VisualTheme = {};
  private listening = false;
  private reconciling?: ReturnType<typeof setTimeout>;

  mount(
    block: HTMLElement,
    url: string,
    title: string,
    page: VisualPageHandler,
    tall: () => void,
  ): { dispose(): void; deliverState(json: string | null): void } {
    const root = block.closest(".transcript");
    const visual: Visual = { block, root, url, title, height: 160, near: false, onscreen: false, page, tall };
    this.visuals.add(visual);
    block.style.height = `${visual.height}px`;
    const watch = this.observe(root);
    watch.near.observe(block);
    watch.onscreen.observe(block);
    this.listen();
    return {
      dispose: () => {
        if (!this.visuals.delete(visual)) return;
        watch.near.unobserve(block);
        watch.onscreen.unobserve(block);
        if (!this.visuals.size && this.watch === watch) {
          watch.near.disconnect();
          watch.onscreen.disconnect();
          this.watch = undefined;
        }
        this.release(visual);
        block.style.height = "";
        this.schedule();
      },
      deliverState: (json) => visual.bridge?.port.postMessage({ state: json }),
    };
  }

  present(
    block: HTMLElement,
    url: string,
    title: string,
    page: VisualPageHandler,
    scroll?: VisualScroll,
  ): { dispose(): void; deliverState(json: string | null): void; point(state: VisualPointState): void } {
    const visual: Visual = {
      block,
      root: null,
      url,
      title,
      height: 0,
      near: true,
      onscreen: true,
      page,
      scroll,
    };
    this.viewers.add(visual);
    this.listen();
    this.create(visual);
    return {
      dispose: () => {
        if (!this.viewers.delete(visual)) return;
        this.release(visual);
        block.style.height = "";
      },
      deliverState: (json) => visual.bridge?.port.postMessage({ state: json }),
      point: (state) => {
        visual.pointState = state;
        visual.bridge?.port.postMessage(state);
      },
    };
  }

  isTall(url: string): boolean {
    return this.tallVisuals.has(url);
  }

  exportURL(url: string): string {
    const source = new URL(url, location.href);
    source.searchParams.set("export", "1");
    source.searchParams.set("theme", JSON.stringify(this.theme));
    return `${source.pathname}${source.search}`;
  }

  setTheme(theme: VisualTheme): void {
    this.theme = theme;
    for (const visual of [...this.visuals, ...this.viewers]) {
      if (!visual.frame) continue;
      visual.frame.style.colorScheme = theme["--rc-color-scheme"] ?? "light";
      visual.frame.contentWindow?.postMessage({ rcVisualTheme: theme }, "*");
    }
  }

  private observe(root: Element | null): Watch {
    if (this.watch?.root === root) return this.watch;
    this.watch?.near.disconnect();
    this.watch?.onscreen.disconnect();
    const observer = (key: "near" | "onscreen", rootMargin: string) =>
      new IntersectionObserver(
        (entries) => {
          for (const entry of entries)
            for (const visual of this.visuals)
              if (visual.block === entry.target) visual[key] = entry.isIntersecting;
          this.schedule();
        },
        { root, rootMargin },
      );
    this.watch = { root, near: observer("near", "100% 0px"), onscreen: observer("onscreen", "0px") };
    return this.watch;
  }

  private schedule(): void {
    if (this.reconciling !== undefined) return;
    this.reconciling = setTimeout(() => {
      this.reconciling = undefined;
      this.reconcile();
    });
  }

  private reconcile(): void {
    const all = [...this.visuals];
    const wanted = new Set(
      [
        ...all.filter((visual) => visual.onscreen),
        ...all.filter((visual) => visual.near && !visual.onscreen),
      ].slice(0, liveLimit),
    );
    for (const visual of all) if (!wanted.has(visual)) this.release(visual);
    for (const visual of wanted) if (!visual.frame) this.create(visual);
  }

  private create(visual: Visual): void {
    const frame = document.createElement("iframe");
    frame.className = "html-visual-frame";
    frame.title = visual.title;
    frame.referrerPolicy = "no-referrer";
    if (visual.height) frame.style.height = `${visual.height}px`;
    frame.style.colorScheme = this.theme["--rc-color-scheme"] ?? "light";
    frame.setAttribute("sandbox", "allow-scripts allow-popups allow-popups-to-escape-sandbox");
    const source = new URL(visual.url, location.href);
    source.searchParams.set("theme", JSON.stringify(this.theme));
    if (this.viewers.has(visual)) source.searchParams.set("margin", "16");
    frame.src = `${source.pathname}${source.search}`;
    visual.frame = frame;
    visual.handshake = "awaiting";
    visual.block.replaceChildren(frame);
    visual.block.style.height = "";
  }

  private release(visual: Visual): void {
    if (!visual.frame) return;
    if (visual.bridge) this.stopLive(visual.bridge);
    visual.bridge?.port.close();
    visual.bridge = undefined;
    visual.handshake = undefined;
    visual.frame = undefined;
    visual.block.replaceChildren();
    if (visual.height) visual.block.style.height = `${visual.height}px`;
  }

  private stopLive(bridge: Bridge): void {
    for (const command of bridge.live.values()) command.stop();
    bridge.live.clear();
  }

  private listen(): void {
    if (this.listening) return;
    this.listening = true;
    document.addEventListener("visibilitychange", () => {
      if (!document.hidden) return;
      for (const { bridge } of [...this.visuals, ...this.viewers]) if (bridge) this.stopLive(bridge);
    });
    addEventListener("message", (event) => {
      for (const visual of [...this.visuals, ...this.viewers]) {
        if (!visual.frame || visual.frame.contentWindow !== event.source) continue;
        if (event.data?.rcVisualReady === true) {
          if (event.origin === "null") this.connect(visual, visual.frame);
          return;
        }
        const height = Number(event.data?.rcVisualHeight);
        if (!Number.isFinite(height) || this.viewers.has(visual)) return;
        visual.height = Math.min(Math.max(Math.ceil(height), 24), 20000);
        visual.frame.style.height = `${visual.height}px`;
        this.measure(visual);
        return;
      }
    });
  }

  private measure(visual: Visual): void {
    const available = visual.root?.clientHeight ?? 0;
    if (!available || visual.height <= available * transcriptHeights || this.tallVisuals.has(visual.url))
      return;
    this.tallVisuals.add(visual.url);
    for (const url of this.tallVisuals) {
      if (this.tallVisuals.size <= tallMemory) break;
      this.tallVisuals.delete(url);
    }
    visual.tall?.();
  }

  private connect(visual: Visual, frame: HTMLIFrameElement): void {
    if (visual.handshake !== "awaiting" || !frame.contentWindow) return;
    visual.handshake = "done";
    const channel = new MessageChannel();
    const bridge: Bridge = { port: channel.port1, running: 0, sending: false, live: new Map() };
    visual.bridge = bridge;
    bridge.port.onmessage = (event) => {
      const parsed = visualRequest(event.data);
      if (!parsed) return;
      const reply = (value: unknown, error: string | null = null) =>
        bridge.port.postMessage({ id: parsed.id, value: value ?? null, error });
      if ("error" in parsed) return reply(null, parsed.error);
      this.answer(visual.page, bridge, parsed.request).then(
        (value) => reply(value),
        (error: unknown) => reply(null, error instanceof Error ? error.message : String(error)),
      );
    };
    frame.contentWindow.postMessage({ rcVisualBridge: true }, "*", [channel.port2]);
    if (visual.pointState) bridge.port.postMessage(visual.pointState);
    if (visual.scroll) bridge.port.postMessage({ scroll: [visual.scroll.x, visual.scroll.y] });
  }

  private requireCapacity(bridge: Bridge): void {
    if (bridge.running + bridge.live.size >= 4)
      throw new Error("This page already has four commands running.");
  }

  private async answer(page: VisualPageHandler, bridge: Bridge, request: VisualRequest): Promise<unknown> {
    switch (request.kind) {
      case "send":
        if (navigator.userActivation?.isActive !== true) throw new Error("Sending needs a tap.");
        if (bridge.sending) throw new Error("This visual is still sending a message.");
        bridge.sending = true;
        try {
          return await page.send(request.text);
        } finally {
          bridge.sending = false;
        }
      case "load":
        return page.load();
      case "save":
        return page.save(request.json);
      case "run":
        this.requireCapacity(bridge);
        bridge.running++;
        try {
          return await page.run(request);
        } finally {
          bridge.running--;
        }
      case "start":
        this.requireCapacity(bridge);
        if (!document.hidden) bridge.live.set(request.live, page.start(request));
        return;
      case "read":
        return bridge.live.get(request.live)?.next() ?? { stopped: true };
      case "stop":
        bridge.live.get(request.live)?.stop();
        bridge.live.delete(request.live);
        return;
      case "error":
        return page.reportError(request.message);
      case "pin":
        if (!page.pin) throw new Error("Unauthorized visual message.");
        return page.pin(request.label, request.selector);
      case "unpin":
        if (!page.unpin) throw new Error("Unauthorized visual message.");
        return page.unpin(request.selector);
      case "place":
        return page.place?.(request);
    }
  }
}

export const browserVisuals = new BrowserVisualFrames();
