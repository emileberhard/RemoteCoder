import { type VisualRequest, visualRequest } from "./visual-requests";

export type VisualTheme = Readonly<Record<string, string>>;
export type VisualPageHandler = Readonly<{
  send(text: string): Promise<void>;
  load(): Promise<string | null>;
  save(json: string): Promise<void>;
  run(command: Readonly<{ argv: readonly string[]; cwd?: string; timeoutMs: number }>): Promise<unknown>;
  reportError(message: string): void;
}>;
type Bridge = { port: MessagePort; running: number; sending: boolean };
type Visual = {
  block: HTMLElement;
  root: Element | null;
  url: string;
  title: string;
  height: number;
  near: boolean;
  onscreen: boolean;
  page: VisualPageHandler;
  frame?: HTMLIFrameElement;
  handshake?: "awaiting" | "done";
  bridge?: Bridge;
};
type Watch = { root: Element | null; near: IntersectionObserver; onscreen: IntersectionObserver };

const liveLimit = 8;

export class BrowserVisualFrames {
  private readonly visuals = new Set<Visual>();
  private watch?: Watch;
  private theme: VisualTheme = {};
  private listening = false;
  private reconciling?: ReturnType<typeof setTimeout>;

  mount(
    block: HTMLElement,
    url: string,
    title: string,
    page: VisualPageHandler,
  ): { dispose(): void; deliverState(json: string | null): void } {
    const root = block.closest(".transcript");
    const visual: Visual = { block, root, url, title, height: 160, near: false, onscreen: false, page };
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

  setTheme(theme: VisualTheme): void {
    this.theme = theme;
    for (const visual of this.visuals) {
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
    frame.style.height = `${visual.height}px`;
    frame.style.colorScheme = this.theme["--rc-color-scheme"] ?? "light";
    frame.setAttribute("sandbox", "allow-scripts allow-popups allow-popups-to-escape-sandbox");
    const source = new URL(visual.url, location.href);
    source.searchParams.set("theme", JSON.stringify(this.theme));
    frame.src = `${source.pathname}${source.search}`;
    visual.frame = frame;
    visual.handshake = "awaiting";
    visual.block.replaceChildren(frame);
    visual.block.style.height = "";
  }

  private release(visual: Visual): void {
    if (!visual.frame) return;
    visual.bridge?.port.close();
    visual.bridge = undefined;
    visual.handshake = undefined;
    visual.frame = undefined;
    visual.block.replaceChildren();
    visual.block.style.height = `${visual.height}px`;
  }

  private listen(): void {
    if (this.listening) return;
    this.listening = true;
    addEventListener("message", (event) => {
      for (const visual of this.visuals) {
        if (!visual.frame || visual.frame.contentWindow !== event.source) continue;
        if (event.data?.rcVisualReady === true) {
          if (event.origin === "null") this.connect(visual, visual.frame);
          return;
        }
        const height = Number(event.data?.rcVisualHeight);
        if (!Number.isFinite(height)) return;
        visual.height = Math.min(Math.max(Math.ceil(height), 24), 20000);
        visual.frame.style.height = `${visual.height}px`;
        return;
      }
    });
  }

  private connect(visual: Visual, frame: HTMLIFrameElement): void {
    if (visual.handshake !== "awaiting" || !frame.contentWindow) return;
    visual.handshake = "done";
    const channel = new MessageChannel();
    const bridge: Bridge = { port: channel.port1, running: 0, sending: false };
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
        if (bridge.running >= 4) throw new Error("This page already has four commands running.");
        bridge.running++;
        try {
          return await page.run(request);
        } finally {
          bridge.running--;
        }
      case "error":
        return page.reportError(request.message);
    }
  }
}

export const browserVisuals = new BrowserVisualFrames();
