const chrome = "[data-placed-visual], .code-toolbar, .diagram-preview, .diagram-status, button";
const blocks = "p, h1, h2, h3, h4, h5, h6, pre, blockquote, table, hr, .code-block, ul, ol";

export function renderedPlainText(root: Element) {
  const clone = root.cloneNode(true) as Element;
  for (const element of clone.querySelectorAll(chrome)) element.remove();
  for (const list of clone.querySelectorAll("ol"))
    for (const [index, item] of [...list.children].entries()) item.prepend(`${index + 1}. `);
  for (const item of clone.querySelectorAll("ul > li")) item.prepend("- ");
  for (const item of clone.querySelectorAll("li, tr")) item.append("\n");
  for (const cell of clone.querySelectorAll("td + td, th + th")) cell.prepend("\t");
  for (const element of clone.querySelectorAll(blocks)) element.append("\n\n");
  return (clone.textContent ?? "")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}
