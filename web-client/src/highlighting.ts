import hljs from "highlight.js/lib/core";
import bash from "highlight.js/lib/languages/bash";
import csharp from "highlight.js/lib/languages/csharp";
import css from "highlight.js/lib/languages/css";
import diff from "highlight.js/lib/languages/diff";
import go from "highlight.js/lib/languages/go";
import java from "highlight.js/lib/languages/java";
import json from "highlight.js/lib/languages/json";
import kotlin from "highlight.js/lib/languages/kotlin";
import python from "highlight.js/lib/languages/python";
import rust from "highlight.js/lib/languages/rust";
import sql from "highlight.js/lib/languages/sql";
import swift from "highlight.js/lib/languages/swift";
import typescript from "highlight.js/lib/languages/typescript";
import xml from "highlight.js/lib/languages/xml";
import yaml from "highlight.js/lib/languages/yaml";

for (const [name, grammar] of Object.entries({
  typescript,
  swift,
  python,
  bash,
  json,
  diff,
  rust,
  csharp,
  go,
  sql,
  xml,
  css,
  yaml,
  kotlin,
  java,
}))
  hljs.registerLanguage(name, grammar);

export const escapeHtml = (text: string) =>
  text
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");

const aliases: Record<string, string> = {
  ts: "typescript",
  tsx: "typescript",
  js: "typescript",
  jsx: "typescript",
  mjs: "typescript",
  cjs: "typescript",
  javascript: "typescript",
  sh: "bash",
  shell: "bash",
  zsh: "bash",
  py: "python",
  rs: "rust",
  cs: "csharp",
  kt: "kotlin",
  kts: "kotlin",
  yml: "yaml",
  html: "xml",
  htm: "xml",
  svg: "xml",
  plist: "xml",
  scss: "css",
  patch: "diff",
};

export function highlightLanguage(name: string): string | undefined {
  const language = aliases[name] ?? name;
  return language && hljs.getLanguage(language) ? language : undefined;
}

export function pathLanguage(path: string): string | undefined {
  const name = path.split("/").at(-1) ?? "";
  const dot = name.lastIndexOf(".");
  return dot > 0 ? highlightLanguage(name.slice(dot + 1).toLowerCase()) : undefined;
}

export function highlightedHTML(text: string, language: string | undefined): string {
  return language ? hljs.highlight(text, { language, ignoreIllegals: true }).value : escapeHtml(text);
}
