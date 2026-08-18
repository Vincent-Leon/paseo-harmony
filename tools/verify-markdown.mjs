#!/usr/bin/env node
/**
 * Exercises the markdown parser on Node.
 *
 * The parser is pure logic in an .ets file, so it compiles and runs outside
 * HarmonyOS. Iterating here rather than on a device matters because markdown has
 * a long tail of edge cases, and one of them — partially streamed text — has to
 * be checked at every prefix length, which is thousands of parses.
 */

import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const SOURCE = resolve(HERE, "../entry/src/main/ets/core/markdown/Markdown.ets");
const BUILD = resolve(HERE, ".markdown-build");

function compile() {
  rmSync(BUILD, { recursive: true, force: true });
  mkdirSync(resolve(BUILD, "src"), { recursive: true });
  copyFileSync(SOURCE, resolve(BUILD, "src", "Markdown.ts"));
  execFileSync(
    resolve(HERE, "node_modules/.bin/tsc"),
    ["--strict", "--target", "es2021", "--module", "commonjs", "--outDir", resolve(BUILD, "out"),
     resolve(BUILD, "src", "Markdown.ts")],
    { stdio: "inherit" },
  );
  writeFileSync(resolve(BUILD, "out", "package.json"), '{"type":"commonjs"}\n');
  return createRequire(import.meta.url)(resolve(BUILD, "out", "Markdown.js"));
}

let checks = 0;
const failures = [];

function check(name, condition, detail = "") {
  checks += 1;
  if (!condition) failures.push(`${name}${detail ? ` — ${detail}` : ""}`);
}

const md = compile();
const { parseMarkdown, parseInline } = md;

// --- blocks ---------------------------------------------------------------

const blocks = parseMarkdown(`# Title

Some **bold** and \`code\` text.

## Second

- one
- two

1. first
2. second

| a | b |
|---|---|
| 1 | 2 |

> quoted line

---

\`\`\`ts
const x: number = 1;
\`\`\`
`);

const kinds = blocks.map((b) => b.kind);
check("block sequence", JSON.stringify(kinds) === JSON.stringify([
  "heading", "paragraph", "heading", "bullet", "ordered", "table", "quote", "divider", "code",
]), JSON.stringify(kinds));

check("heading level", blocks[0].level === 1);
check("bullet items", blocks[3].items.length === 2);
check("ordered items", blocks[4].items.length === 2);
check("table rows", blocks[5].rows.length === 2 && blocks[5].rows[0][0] === "a" && blocks[5].rows[1][1] === "2",
  JSON.stringify(blocks[5].rows));
check("code language", blocks[8].language === "ts");
check("code body", blocks[8].text === "const x: number = 1;", JSON.stringify(blocks[8].text));

// --- inline ---------------------------------------------------------------

const spans = parseInline("plain **bold** and *italic* and `code` and [link](https://x.test)");
check("bold span", spans.some((s) => s.bold && s.text === "bold"));
check("italic span", spans.some((s) => s.italic && s.text === "italic"));
check("code span", spans.some((s) => s.code && s.text === "code"));
check("link span", spans.some((s) => s.link === "https://x.test" && s.text === "link"));

const literal = parseInline("2 * 3 * 4 and a lone ** here");
check("bare asterisks stay literal", literal.every((s) => !s.bold && !s.italic),
  JSON.stringify(literal.map((s) => [s.text, s.bold, s.italic])));

const nested = parseInline("**bold with `code` inside**");
check("nested code inside bold", nested.some((s) => s.bold && s.code && s.text === "code"),
  JSON.stringify(nested.map((s) => [s.text, s.bold, s.code])));

// --- streaming ------------------------------------------------------------

/**
 * Every prefix of a real message must parse without throwing, and must never
 * render a delimiter's own characters as content — that is what makes text
 * appear to flicker as tokens arrive.
 */
const streamed = `## Result

The **transport** works. Run \`npm run verify\` to check.

\`\`\`bash
node relay-probe.mjs --hold 60
\`\`\`

| check | state |
|---|---|
| crypto | ok |
`;

let streamFailures = 0;
for (let i = 1; i <= streamed.length; i += 1) {
  const prefix = streamed.slice(0, i);
  try {
    const parsed = parseMarkdown(prefix);
    // An unterminated `**` must not produce a bold span: that is the flicker.
    const openBold = (prefix.match(/\*\*/g) ?? []).length % 2 === 1;
    if (openBold) {
      const lastBlock = parsed[parsed.length - 1];
      const bolds = (lastBlock?.spans ?? []).filter((s) => s.bold);
      const tail = prefix.slice(prefix.lastIndexOf("**"));
      // Any bold must come from an earlier, closed pair, not the open one.
      if (bolds.some((s) => tail.includes(s.text) && s.text.length > 0)) streamFailures += 1;
    }
  } catch (error) {
    streamFailures += 1;
  }
}
check("streaming prefixes are stable", streamFailures === 0, `${streamFailures} bad prefixes`);

// --- adversarial ----------------------------------------------------------

const hostile = [
  "", "   ", "\n\n\n", "```", "```\n", "**", "***", "`", "|", "|---|", "> ", "#", "#no space",
  "- ", "1. ", "[", "[x](", "a".repeat(20000), "**".repeat(500), "|a|".repeat(500),
];
let hostileFailures = 0;
for (const input of hostile) {
  try {
    parseMarkdown(input);
  } catch (error) {
    hostileFailures += 1;
    failures.push(`hostile input threw: ${JSON.stringify(input.slice(0, 20))} — ${error.message}`);
  }
}
check("hostile inputs do not throw", hostileFailures === 0);

// Unterminated fence still yields a code block, so it does not restyle on close.
const openFence = parseMarkdown("```ts\nconst a = 1;");
check("unterminated fence is code", openFence.length === 1 && openFence[0].kind === "code",
  JSON.stringify(openFence.map((b) => b.kind)));

// A table row streaming in before its delimiter must not hang the parser.
for (const partial of ["| a |", "| a |\n", "| a |\n|--", "| a |\n|---|\n| 1"]) {
  const started = Date.now();
  parseMarkdown(partial);
  check(`partial table terminates: ${JSON.stringify(partial)}`, Date.now() - started < 500);
}

// Pipes without a delimiter row are prose, not a table.
const notTable = parseMarkdown("| this | is | not a table");
check("pipes without delimiter are a paragraph", notTable[0].kind === "paragraph", notTable[0].kind);

rmSync(BUILD, { recursive: true, force: true });

if (failures.length > 0) {
  console.error(`FAIL  ${failures.length} of ${checks} checks:`);
  for (const failure of failures.slice(0, 15)) console.error(`  - ${failure}`);
  process.exit(1);
}
console.log(`PASS  ${checks} checks (markdown parser)`);
