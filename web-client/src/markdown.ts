import { Marked, Renderer, type TokensList } from "marked";
import { escapeHtml, highlightedHTML, highlightLanguage } from "./highlighting";
import { hostFileReference } from "./platform/host-file-reference";

export function safeLink(value: string): string | undefined {
  const file = hostFileReference(value);
  if (file) return file.path;
  try {
    const url = new URL(value);
    return ["https:", "http:", "mailto:"].includes(url.protocol) ? url.href : undefined;
  } catch {
    return undefined;
  }
}
const renderer = new Renderer();
renderer.html = ({ text }) => escapeHtml(text);
renderer.link = function ({ href, tokens }) {
  const label = this.parser.parseInline(tokens);
  const file = hostFileReference(href);
  if (file)
    return `<a href="#" data-host-path="${escapeHtml(file.path)}"${file.line ? ` data-host-line="${file.line}"` : ""}>${label}</a>`;
  const safe = safeLink(href);
  if (!safe) return label;
  return `<a href="${escapeHtml(safe)}" target="_blank" rel="noopener noreferrer">${label}</a>`;
};
renderer.image = ({ href, text }) => {
  const file = hostFileReference(href);
  if (file)
    return `<span class="host-image" data-host-image="${escapeHtml(file.path)}" data-host-caption="${escapeHtml(text)}">${escapeHtml(text || "Image")}</span>`;
  if (/^data:image\/(png|jpeg|gif|webp);base64,[a-zA-Z0-9+/=]+$/.test(href))
    return `<img src="${escapeHtml(href)}" alt="${escapeHtml(text)}" loading="lazy">`;
  return `<span class="markdown-image">${escapeHtml(text || "Image")}</span>`;
};
export function closedCodeFence(raw: string): boolean {
  const lines = raw.split("\n");
  const opening = /^ {0,3}(`{3,}|~{3,})/.exec(lines[0] ?? "");
  const fence = opening?.[1];
  if (!fence) return false;
  const closing = new RegExp(`^ {0,3}${fence[0]}{${fence.length},}[ \\t]*\\r?$`);
  return lines.slice(1).some((line) => closing.test(line));
}
export const foldedCodeThreshold = 40;
export const foldedCodePreview = 24;
renderer.code = ({ text, lang, raw }) => {
  const requested = lang?.split(/\s/)[0]?.toLowerCase() ?? "";
  if (requested === "mermaid")
    return `<div class="code-block mermaid-diagram" data-code-language="mermaid" data-mermaid-source="${escapeHtml(text)}" data-mermaid-complete="${closedCodeFence(raw)}"><div class="code-toolbar"><span>Diagram</span><span class="code-actions"><button type="button" data-open-diagram="true" hidden>Open</button><button type="button" data-save-code="true">Save As…</button><button type="button" data-copy-code="true">Copy source</button><button type="button" data-retry-diagram="true" hidden>Try again</button></span></div><div class="diagram-preview"></div><p class="diagram-status" role="status"></p><details class="diagram-source" open><summary>View source</summary><pre><code>${escapeHtml(text)}</code></pre></details></div>`;
  const content = highlightedHTML(text, highlightLanguage(requested));
  const lines = text.split("\n").length;
  const streaming = !closedCodeFence(raw);
  const fold =
    lines > foldedCodeThreshold
      ? streaming
        ? ` data-code-tail="true"`
        : ` data-code-folded="true" data-code-lines="${lines}"`
      : "";
  const footer =
    lines <= foldedCodeThreshold
      ? ""
      : streaming
        ? `<button type="button" class="code-fold" disabled>↑ ${lines - foldedCodePreview} earlier lines</button>`
        : `<button type="button" class="code-fold" data-toggle-code="true">Show all ${lines} lines</button>`;
  return `<div class="code-block" data-code-language="${escapeHtml(requested)}"${fold}><div class="code-toolbar"><span>${escapeHtml(requested || "Code")}</span><span class="code-actions"><button type="button" data-save-code="true">Save As…</button><button type="button" data-copy-code="true">Copy</button></span></div><pre><code>${content}</code></pre>${footer}</div>`;
};
const parser = new Marked({ renderer, gfm: true, breaks: false });
const visualLine = /^ {0,3}!\[((?:\\.|[^\\\]\n])*)\]\((rc-visual:[0-9a-f]{64})\)[ \t]*(?:\n+|$)/;
parser.use({
  extensions: [
    {
      name: "htmlVisual",
      level: "block",
      start(source) {
        const match = /(?:^|\n) {0,3}!\[(?:\\.|[^\\\]\n])*\]\(rc-visual:/.exec(source);
        return match ? match.index + (match[0].startsWith("\n") ? 1 : 0) : undefined;
      },
      tokenizer(source) {
        const match = visualLine.exec(source);
        return match
          ? {
              type: "htmlVisual",
              raw: match[0],
              title: (match[1] ?? "").replace(/\\([!-/:-@[-`{-~])/g, "$1"),
              href: match[2] ?? "",
            }
          : undefined;
      },
      renderer() {
        return "";
      },
    },
  ],
});
export function renderMarkdown(text: string): string {
  return parser.parse(text, { async: false });
}
export class IncrementalMarkdown {
  private source = "";
  private tail = "";
  private settled = 0;
  append(delta: string) {
    this.source += delta;
    this.tail += delta;
    if (this.source.length > 2 * 1024 * 1024) throw new Error("Message exceeds the 2 MiB rendering limit");
  }
  flush() {
    const tokens = parser.lexer(this.tail);
    const contentIndices = tokens
      .map((token, index) => (token.type === "space" ? -1 : index))
      .filter((index) => index >= 0);
    const boundary = contentIndices.length > 2 ? (contentIndices[contentIndices.length - 2] ?? 0) : 0;
    const newlySettled = tokens.slice(0, boundary);
    const consumed = newlySettled.reduce((length, token) => length + token.raw.length, 0);
    this.tail = this.tail.slice(consumed);
    const added = newlySettled
      .filter((token) => token.type !== "space")
      .map((token) =>
        token.type === "htmlVisual" ? { marker: token.raw.trim() } : renderMarkdown(token.raw),
      );
    const offset = this.settled;
    this.settled += added.length;
    const trailing = tokens
      .slice(boundary)
      .filter((token) => token.type !== "space")
      .map((token) =>
        token.type === "htmlVisual" ? { marker: token.raw.trim() } : renderMarkdown(token.raw),
      );
    return { offset, added, tail: trailing };
  }
  finish() {
    const tokens = parser.lexer(this.source);
    const blocks = tokens
      .filter((token) => token.type !== "space")
      .map((token) => {
        if (token.type === "htmlVisual") return { marker: token.raw.trim() };
        const block = [token] as TokensList;
        block.links = tokens.links;
        return parser.parser(block);
      });
    const visualProse = tokens.some((token) => token.type === "htmlVisual")
      ? tokens
          .map((token) => (token.type === "htmlVisual" ? "\n\n" : token.raw))
          .join("")
          .trim()
      : undefined;
    return { blocks, visualProse };
  }
}
