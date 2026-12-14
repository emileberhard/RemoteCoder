import { expect, test } from "bun:test";
import { closedCodeFence, IncrementalMarkdown, renderMarkdown } from "../src/markdown";
import { codeSnippetFilename } from "../src/ui/files/file-kind";

const examples = [
  "A **settled** paragraph.\n\nAnother paragraph with `inline code`.\n\nLast paragraph.",
  '# Title\n\n- First\n- Second\n  - Nested\n\n```typescript\nconst value = "<script>";\n```\n\nDone.',
  "| Column | Value |\n| --- | --- |\n| One | Two |\n\n> A quote\n> on two lines\n\nAfter.",
  'A [reference][key].\n\nA second paragraph.\n\n[key]: https://example.com "Title"\n',
  "```mermaid\nflowchart LR\nA-->B\n```\n\nAfter.\n\nStill streaming.",
];
for (const example of examples)
  test(`chunk boundaries preserve Markdown: ${example.slice(0, 30)}`, () => {
    for (const size of [1, 3, 17]) {
      const parser = new IncrementalMarkdown();
      let settled: ReturnType<IncrementalMarkdown["finish"]>["blocks"] = [];
      for (let offset = 0; offset < example.length; offset += size) {
        parser.append(example.slice(offset, offset + size));
        const update = parser.flush();
        settled = [...settled.slice(0, update.offset), ...update.added];
      }
      const final = parser.finish().blocks;
      expect(final.join("")).toBe(renderMarkdown(example));
      if (!example.includes("[key]")) expect(final.slice(0, settled.length)).toEqual(settled);
    }
  });
test("raw HTML and unsafe links cannot execute in transcript markup", () => {
  const html = renderMarkdown(
    '<img src=x onerror="alert(1)">\n\n[bad](javascript:alert%281%29)\n\n[good](https://example.com)\n\n```html\n<script>alert(1)</script>\n```',
  );
  expect(html).not.toContain("<img src=x");
  expect(html).not.toContain('href="javascript:');
  expect(html).not.toContain("<script");
  expect(html).toContain('&lt;<span class="hljs-name">script</span>&gt;');
  expect(html).toContain('rel="noopener noreferrer"');
});
test("streaming settles old blocks without changing their markup", () => {
  const parser = new IncrementalMarkdown();
  parser.append("One.\n\nTwo.\n\nThree.\n\nFour.");
  const first = parser.flush();
  expect(first.added).toEqual(["<p>One.</p>\n", "<p>Two.</p>\n"]);
  parser.append(" Continued.\n\nFive.");
  const second = parser.flush();
  expect(second.offset).toBe(2);
  expect(second.added).toEqual(["<p>Three.</p>\n"]);
  expect(parser.finish().blocks.slice(0, 2)).toEqual(first.added);
});
test("Mermaid fence completion respects indentation, delimiter and length while source stays escaped", () => {
  expect(closedCodeFence("````mermaid\nA-->B\n```\n")).toBe(false);
  expect(closedCodeFence("~~~MERMAID\nA-->B\n```\n")).toBe(false);
  expect(closedCodeFence("  ~~~MERMAID\nA-->B\n  ~~~~  \n")).toBe(true);
  const pending = renderMarkdown("```mermaid\nflowchart LR\nA-->");
  expect(pending).toContain('data-mermaid-complete="false"');
  const complete = renderMarkdown('```mermaid\nflowchart LR\nA["<script>"]-->B\n```');
  expect(complete).toContain('data-mermaid-complete="true"');
  expect(complete).not.toContain("<script>");
  expect(complete).toContain("&lt;script&gt;");
});
test("old standalone visual embeds are omitted from rendered Markdown", () => {
  const embed = `![Chart](rc-visual:${"a".repeat(64)})`;
  expect(renderMarkdown(embed)).toBe("");
  expect(renderMarkdown(`Before\n${embed}\nAfter`)).toContain("After");
  expect(renderMarkdown(` \`${embed}\``)).toContain("rc-visual:");
});

test("local file URLs retain host paths, escaped filenames, line targets and image references", () => {
  const html = renderMarkdown(
    "[source](file:///Users/test/A%20File.ts#L12)\n\n![shot](file:///tmp/screen%20shot.png)\n\n[foreign](file://another-host/tmp/private.txt)",
  );
  expect(html).toContain('data-host-path="/Users/test/A File.ts" data-host-line="12"');
  expect(html).toContain('data-host-image="/tmp/screen shot.png"');
  expect(html).not.toContain('data-host-path="/tmp/private.txt"');
  expect(html).not.toContain('src="file:');
});

test("common languages and their fence aliases are highlighted", () => {
  const code = 'fn main() { let x = "a"; }';
  const markup = '<div class="a">x</div>';
  for (const [fence, sample] of Object.entries({
    rust: code,
    rs: code,
    csharp: code,
    cs: code,
    go: code,
    golang: code,
    sql: "SELECT 'a' FROM t;",
    html: markup,
    xml: markup,
    css: ".a { color: red; }",
    yaml: "key: 'a'",
    yml: "key: 'a'",
    kotlin: code,
    java: code,
  }))
    expect(renderMarkdown(`\`\`\`${fence}\n${sample}\n\`\`\``), fence).toContain("hljs-");
  expect(renderMarkdown("```cobol\nDISPLAY 'x'.\n```")).not.toContain("hljs-");
});

test("long code blocks fold at native's 40 lines and streaming ones show their tail", () => {
  const code = Array.from({ length: 41 }, (_, index) => `line ${index}`).join("\n");
  const settled = renderMarkdown(`\`\`\`ts\n${code}\n\`\`\``);
  expect(settled).toContain('data-code-folded="true" data-code-lines="41"');
  expect(settled).toContain("Show all 41 lines");
  expect(settled).toContain('data-code-language="ts"');
  const streaming = renderMarkdown(`\`\`\`ts\n${code}\n`);
  expect(streaming).toContain('data-code-tail="true"');
  expect(streaming).toContain("↑ 17 earlier lines");
  expect(renderMarkdown("```ts\nshort\n```")).not.toContain("data-code-folded");
});

test("saved snippets take native's extension for their language", () => {
  expect(["swift", "Python", "c#", "unknown", undefined].map(codeSnippetFilename)).toEqual([
    "snippet.swift",
    "snippet.py",
    "snippet.cs",
    "snippet.txt",
    "snippet.txt",
  ]);
});

test("visual actions use prose alone and preserve marker examples inside fences", () => {
  const marker = `![Chart](rc-visual:${"a".repeat(64)})`;
  const parser = new IncrementalMarkdown();
  parser.append(marker);
  expect(parser.finish().visualProse).toBe("");
  const example = ["Before", "", "```md", marker, "```"].join("\n");
  const mixed = new IncrementalMarkdown();
  mixed.append([example, marker, "After"].join("\n"));
  const text = mixed.finish().visualProse;
  expect(text?.trimEnd()).toEndWith("After");
  expect(text?.split(marker)).toHaveLength(2);
  expect(text).toStartWith(example);
});
