// Writes the privacy policy and the terms as web pages, from the same text the app shows:
// AppGallery's review compares the two.
//
//   node scripts/legal-html.mjs <out-dir>
import fs from "node:fs";
import path from "node:path";

const out = process.argv[2];
if (!out) {
  console.error("usage: node scripts/legal-html.mjs <out-dir>");
  process.exit(2);
}
const source = path.join(import.meta.dirname, "../entry/src/main/resources/rawfile/legal");
const escape = (text) => text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const inline = (text) =>
  escape(text).replace(/https?:\/\/[\w./?#=%&;~:-]*[\w/]/g, (url) => `<a href="${url}">${url}</a>`);

// The same marks Legal.ets reads.
function render(line) {
  if (line.startsWith("## ")) return `<h2>${inline(line.slice(3))}</h2>`;
  if (line.startsWith("# ")) return `<h1>${inline(line.slice(2))}</h1>`;
  if (line.startsWith("! ")) return `<p><strong>${inline(line.slice(2))}</strong></p>`;
  return `<p>${inline(line)}</p>`;
}

fs.mkdirSync(out, { recursive: true });
for (const name of ["privacy", "terms"]) {
  const lines = fs
    .readFileSync(path.join(source, `${name}.txt`), "utf8")
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean);
  const title = escape(lines[0].replace(/^# /, ""));
  fs.writeFileSync(
    path.join(out, `${name}.html`),
    `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>${title}</title>
<style>
body { max-width: 720px; margin: 0 auto; padding: 32px 24px 64px; font: 16px/1.8 -apple-system, "HarmonyOS Sans SC", "PingFang SC", "Microsoft YaHei", sans-serif; overflow-wrap: anywhere; }
h1 { font-size: 26px; line-height: 1.4; }
h2 { font-size: 19px; margin-top: 32px; }
p { margin: 12px 0; }
</style>
</head>
<body>
${lines.map(render).join("\n")}
</body>
</html>
`,
  );
}
