const imageTypes: Record<string, string> = {
  png: "png",
  jpg: "jpeg",
  jpeg: "jpeg",
  gif: "gif",
  webp: "webp",
  avif: "avif",
  svg: "svg+xml",
  heic: "heic",
  tiff: "tiff",
  bmp: "bmp",
};
export function imageMimeType(path: string) {
  const type = imageTypes[path.split(".").at(-1)?.toLowerCase() ?? ""];
  return type ? `image/${type}` : undefined;
}
export type FilePreviewKind = "image" | "pdf" | "markdown" | "html" | "text" | "file";
export function filePreviewKind(path: string): FilePreviewKind {
  if (imageMimeType(path)) return "image";
  const extension = path.split(".").at(-1)?.toLowerCase() ?? "";
  if (extension === "pdf") return "pdf";
  if (/^(md|markdown)$/.test(extension)) return "markdown";
  if (/^(html?|xhtml)$/.test(extension)) return "html";
  if (
    /^(txt|json|jsonl|csv|tsv|log|yaml|yml|xml|css|js|jsx|ts|tsx|py|rs|swift|c|h|cpp|cs|sh|toml|sql)$/.test(
      extension,
    )
  )
    return "text";
  return "file";
}

const decimalBytes = ["kB", "MB", "GB", "TB"];
export function byteCount(bytes: number) {
  if (bytes < 1000) return `${bytes} ${bytes === 1 ? "byte" : "bytes"}`;
  let value = bytes;
  let unit = -1;
  while (value >= 1000 && unit < decimalBytes.length - 1) {
    value /= 1000;
    unit++;
  }
  return `${value.toLocaleString(undefined, { maximumFractionDigits: value < 10 ? 1 : 0 })} ${decimalBytes[unit]}`;
}

const snippetExtensions: Record<string, string> = {
  bash: "sh",
  c: "c",
  "c#": "cs",
  "c++": "cpp",
  cpp: "cpp",
  cs: "cs",
  csharp: "cs",
  css: "css",
  diff: "diff",
  dockerfile: "dockerfile",
  go: "go",
  golang: "go",
  h: "h",
  html: "html",
  java: "java",
  javascript: "js",
  js: "js",
  json: "json",
  jsx: "jsx",
  kotlin: "kt",
  kt: "kt",
  lua: "lua",
  markdown: "md",
  md: "md",
  mermaid: "mmd",
  objc: "m",
  "objective-c": "m",
  patch: "diff",
  php: "php",
  py: "py",
  python: "py",
  rb: "rb",
  ruby: "rb",
  rs: "rs",
  rust: "rs",
  scss: "scss",
  sh: "sh",
  shell: "sh",
  sql: "sql",
  svelte: "svelte",
  swift: "swift",
  toml: "toml",
  ts: "ts",
  tsx: "tsx",
  typescript: "ts",
  xml: "xml",
  yaml: "yaml",
  yml: "yaml",
  zsh: "zsh",
};
export function codeSnippetFilename(language: string | undefined) {
  const name = language?.trim().split(/\s/)[0]?.toLowerCase() ?? "";
  return `snippet.${snippetExtensions[name] ?? "txt"}`;
}
