#!/usr/bin/env node
/**
 * Ports the subset of tweetnacl-js that Paseo's E2EE needs into ArkTS.
 *
 * Why a generator instead of a hand-written port: the fast implementation is
 * ~1500 lines of unrolled Salsa20 rounds, unrolled field multiplication and
 * Poly1305-donna. Transcribing that by hand is how you get a cipher that is
 * wrong in one limb. This script does mechanical rewrites only, asserts every
 * substitution hit the expected number of times, and pins the source hash, so
 * a new upstream tweetnacl release fails loudly instead of silently porting
 * different code.
 *
 * Rewrites applied:
 *   var          -> let (with `: number = 0` for uninitialised declarators)
 *   poly1305     -> a class with declared fields
 *   truthiness   -> explicit `!== 0` / `!== undefined` (ArkTS rejects the rest)
 *   signatures   -> explicit parameter and return types
 *
 * Not ported: ed25519 signing, SHA-512, crypto_box_keypair (its randombytes
 * dependency lives in the ArkTS wrapper, backed by CryptoArchitectureKit).
 */

import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const SOURCE_PATH = resolve(HERE, "node_modules/tweetnacl/nacl-fast.js");
const OUTPUT_PATH = resolve(HERE, "../entry/src/main/ets/core/crypto/NaclLowLevel.ets");

/** tweetnacl 1.0.3. Bump deliberately: re-read the diff before changing this. */
const EXPECTED_SHA256 = "6bcd37a3b20dce913f82d4b23e4e2b661058b4b953df8a3f8c45d56ac4f72447";
const EXPECTED_VERSION = "1.0.3";

// ---------------------------------------------------------------------------
// Source slicing
// ---------------------------------------------------------------------------

/** Scans from `openIndex` (a `{`) to its matching `}`, skipping strings and comments. */
function matchBrace(src, openIndex) {
  let depth = 0;
  let i = openIndex;
  while (i < src.length) {
    const ch = src[i];
    const next = src[i + 1];
    if (ch === "/" && next === "/") {
      i = src.indexOf("\n", i);
      if (i < 0) break;
      continue;
    }
    if (ch === "/" && next === "*") {
      i = src.indexOf("*/", i + 2) + 2;
      continue;
    }
    if (ch === '"' || ch === "'") {
      i += 1;
      while (i < src.length && src[i] !== ch) i += src[i] === "\\" ? 2 : 1;
      i += 1;
      continue;
    }
    if (ch === "{") depth += 1;
    if (ch === "}") {
      depth -= 1;
      if (depth === 0) return i;
    }
    i += 1;
  }
  throw new Error(`Unbalanced braces starting at ${openIndex}`);
}

function sliceBlock(src, marker, what) {
  const start = src.indexOf(marker);
  if (start < 0) throw new Error(`Could not find ${what} (marker: ${marker.trim()})`);
  if (src.indexOf(marker, start + 1) >= 0) throw new Error(`Marker for ${what} is ambiguous`);
  const open = src.indexOf("{", start);
  const close = matchBrace(src, open);
  return {
    header: src.slice(start, open).trim(),
    body: src.slice(open + 1, close),
  };
}

const extractFunction = (src, name) => sliceBlock(src, `\nfunction ${name}(`, `function ${name}`);
const extractMethod = (src, name) =>
  sliceBlock(src, `\npoly1305.prototype.${name} = function(`, `poly1305.${name}`);

// ---------------------------------------------------------------------------
// var -> let
// ---------------------------------------------------------------------------

/** Splits a declarator list on top-level commas (nested parens/brackets stay put). */
function splitDeclarators(text) {
  const out = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === "(" || ch === "[" || ch === "{") depth += 1;
    else if (ch === ")" || ch === "]" || ch === "}") depth -= 1;
    else if (ch === "," && depth === 0) {
      out.push(text.slice(start, i));
      start = i + 1;
    }
  }
  out.push(text.slice(start));
  return out.map((part) => part.trim()).filter((part) => part.length > 0);
}

/** Finds the `;` that terminates a declaration, ignoring nesting and strings. */
function findStatementEnd(src, from) {
  let depth = 0;
  for (let i = from; i < src.length; i += 1) {
    const ch = src[i];
    if (ch === "(" || ch === "[" || ch === "{") depth += 1;
    else if (ch === ")" || ch === "]" || ch === "}") depth -= 1;
    else if (ch === ";" && depth === 0) return i;
  }
  throw new Error("Unterminated declaration");
}

/**
 * Rewrites `var` declarations to `let`. Declarators without an initialiser get
 * `: number = 0` — in the ported subset every bare `var x;` is a numeric scratch
 * variable, and ArkTS rejects the implicit `any` they would otherwise get.
 */
function rewriteVars(code) {
  let out = code.replace(/for \(var /g, "for (let ");
  let cursor = 0;
  while (true) {
    const match = /(^|[\s{;])var\s/.exec(out.slice(cursor));
    if (!match) break;
    const varStart = cursor + match.index + match[1].length;
    const declStart = varStart + 4;
    const end = findStatementEnd(out, declStart);
    const indent = /[^\n]*$/.exec(out.slice(0, varStart))[0].replace(/\S/g, " ");
    const statements = splitDeclarators(out.slice(declStart, end))
      .map((declarator) =>
        declarator.includes("=")
          ? `let ${declarator.replace(/\s+/g, " ")};`
          : `let ${declarator}: number = 0;`,
      )
      .join(`\n${indent}`);
    out = out.slice(0, varStart) + statements + out.slice(end + 1);
    cursor = varStart + statements.length;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Assertive substitution
// ---------------------------------------------------------------------------

function substitute(code, replacements) {
  let out = code;
  for (const [find, replace, expected] of replacements) {
    const hits = out.split(find).length - 1;
    if (hits !== expected) {
      throw new Error(`Expected ${expected} occurrence(s) of ${JSON.stringify(find)}, found ${hits}`);
    }
    out = out.split(find).join(replace);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Function signatures
// ---------------------------------------------------------------------------

const U8 = "Uint8Array";
const F64 = "Float64Array";

/** name -> [params, returnType, exported] */
const SIGNATURES = new Map([
  ["vn", [`x: ${U8}, xi: number, y: ${U8}, yi: number, n: number`, "number", false]],
  ["crypto_verify_16", [`x: ${U8}, xi: number, y: ${U8}, yi: number`, "number", false]],
  ["core_salsa20", [`o: ${U8}, p: ${U8}, k: ${U8}, c: ${U8}`, "void", false]],
  ["core_hsalsa20", [`o: ${U8}, p: ${U8}, k: ${U8}, c: ${U8}`, "void", false]],
  ["crypto_core_salsa20", [`out: ${U8}, inp: ${U8}, k: ${U8}, c: ${U8}`, "void", false]],
  ["crypto_core_hsalsa20", [`out: ${U8}, inp: ${U8}, k: ${U8}, c: ${U8}`, "void", false]],
  [
    "crypto_stream_salsa20_xor",
    [`c: ${U8}, cpos: number, m: ${U8}, mpos: number, b: number, n: ${U8}, k: ${U8}`, "number", false],
  ],
  ["crypto_stream_salsa20", [`c: ${U8}, cpos: number, b: number, n: ${U8}, k: ${U8}`, "number", false]],
  ["crypto_stream", [`c: ${U8}, cpos: number, d: number, n: ${U8}, k: ${U8}`, "number", false]],
  [
    "crypto_stream_xor",
    [`c: ${U8}, cpos: number, m: ${U8}, mpos: number, d: number, n: ${U8}, k: ${U8}`, "number", false],
  ],
  [
    "crypto_onetimeauth",
    [`out: ${U8}, outpos: number, m: ${U8}, mpos: number, n: number, k: ${U8}`, "number", false],
  ],
  [
    "crypto_onetimeauth_verify",
    [`h: ${U8}, hpos: number, m: ${U8}, mpos: number, n: number, k: ${U8}`, "number", false],
  ],
  ["crypto_secretbox", [`c: ${U8}, m: ${U8}, d: number, n: ${U8}, k: ${U8}`, "number", true]],
  ["crypto_secretbox_open", [`m: ${U8}, c: ${U8}, d: number, n: ${U8}, k: ${U8}`, "number", true]],
  ["car25519", [`o: ${F64}`, "void", false]],
  ["sel25519", [`p: ${F64}, q: ${F64}, b: number`, "void", false]],
  ["pack25519", [`o: ${U8}, n: ${F64}`, "void", false]],
  ["unpack25519", [`o: ${F64}, n: ${U8}`, "void", false]],
  ["A", [`o: ${F64}, a: ${F64}, b: ${F64}`, "void", false]],
  ["Z", [`o: ${F64}, a: ${F64}, b: ${F64}`, "void", false]],
  ["M", [`o: ${F64}, a: ${F64}, b: ${F64}`, "void", false]],
  ["S", [`o: ${F64}, a: ${F64}`, "void", false]],
  ["inv25519", [`o: ${F64}, i: ${F64}`, "void", false]],
  ["crypto_scalarmult", [`q: ${U8}, n: ${U8}, p: ${U8}`, "number", true]],
  ["crypto_scalarmult_base", [`q: ${U8}, n: ${U8}`, "number", true]],
  // Upstream writes `return crypto_core_hsalsa20(...)`, which returns undefined.
  // ArkTS rejects returning a void expression, so the port drops the return.
  ["crypto_box_beforenm", [`k: ${U8}, y: ${U8}, x: ${U8}`, "void", true]],
]);

const POLY_METHODS = new Map([
  ["blocks", [`m: ${U8}, mpos: number, bytes: number`, "void"]],
  ["finish", [`mac: ${U8}, macpos: number`, "void"]],
  ["update", [`m: ${U8}, mpos: number, bytes: number`, "void"]],
]);

function renderFunction(src, name) {
  const signature = SIGNATURES.get(name);
  if (!signature) throw new Error(`No signature declared for ${name}`);
  const [params, returns, exported] = signature;
  const { body } = extractFunction(src, name);
  const prefix = exported ? "export function" : "function";
  return `${prefix} ${name}(${params}): ${returns} {${rewriteVars(body)}}\n`;
}

// ---------------------------------------------------------------------------
// Poly1305 class
// ---------------------------------------------------------------------------

const POLY_FIELD_INITS = [
  ["  this.buffer = new Uint8Array(16);\n", "buffer: Uint8Array = new Uint8Array(16);"],
  ["  this.r = new Uint16Array(10);\n", "r: Uint16Array = new Uint16Array(10);"],
  ["  this.h = new Uint16Array(10);\n", "h: Uint16Array = new Uint16Array(10);"],
  ["  this.pad = new Uint16Array(8);\n", "pad: Uint16Array = new Uint16Array(8);"],
  ["  this.leftover = 0;\n", "leftover: number = 0;"],
  ["  this.fin = 0;\n", "fin: number = 0;"],
];

function renderPoly1305(src) {
  const ctor = sliceBlock(src, "\nvar poly1305 = function(key)", "poly1305 constructor");
  let ctorBody = ctor.body;
  const fields = [];
  for (const [line, declaration] of POLY_FIELD_INITS) {
    if (!ctorBody.includes(line)) throw new Error(`poly1305 field init moved: ${line.trim()}`);
    ctorBody = ctorBody.replace(line, "");
    fields.push(`  ${declaration}`);
  }

  const methods = [];
  for (const [name, [params, returns]] of POLY_METHODS) {
    const { body } = extractMethod(src, name);
    methods.push(`  ${name}(${params}): ${returns} {${indent(rewriteVars(body))}  }\n`);
  }

  return [
    "class Poly1305 {",
    ...fields,
    "",
    `  constructor(key: Uint8Array) {${indent(rewriteVars(ctorBody))}  }`,
    "",
    methods.join("\n"),
    "}",
  ].join("\n");
}

/** Adds two spaces to every non-empty line so extracted bodies sit inside a class. */
function indent(code) {
  return code
    .split("\n")
    .map((line) => (line.trim().length === 0 ? line : `  ${line}`))
    .join("\n");
}

// ---------------------------------------------------------------------------
// ArkTS strictness fixes
// ---------------------------------------------------------------------------

/**
 * ArkTS has no truthiness for numbers or objects: a condition must be boolean.
 * Each entry is asserted, so an upstream edit that removes one of these sites
 * fails the port instead of silently leaving a `if (bytes)` behind.
 */
const ARKTS_FIXES = [
  ["let hibit = this.fin ? 0 : (1 << 11);", "let hibit: number = this.fin !== 0 ? 0 : (1 << 11);", 1],
  ["if (this.leftover) {", "if (this.leftover !== 0) {", 2],
  ["if (bytes) {", "if (bytes !== 0) {", 1],
  [
    "  return crypto_core_hsalsa20(k, _0, s, sigma);",
    "  crypto_core_hsalsa20(k, _0, s, sigma);",
    1,
  ],
];

function applyArktsFixes(code) {
  return substitute(code, ARKTS_FIXES);
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

const raw = readFileSync(SOURCE_PATH, "utf8");
const digest = createHash("sha256").update(raw).digest("hex");
if (digest !== EXPECTED_SHA256) {
  throw new Error(
    `nacl-fast.js hash mismatch.\n  expected ${EXPECTED_SHA256}\n  actual   ${digest}\n` +
      "Review the upstream diff, re-verify the ported subset, then update EXPECTED_SHA256.",
  );
}

const ORDERED_FUNCTIONS = [
  "vn",
  "crypto_verify_16",
  "core_salsa20",
  "core_hsalsa20",
  "crypto_core_salsa20",
  "crypto_core_hsalsa20",
  "crypto_stream_salsa20_xor",
  "crypto_stream_salsa20",
  "crypto_stream",
  "crypto_stream_xor",
  "crypto_onetimeauth",
  "crypto_onetimeauth_verify",
  "crypto_secretbox",
  "crypto_secretbox_open",
  "car25519",
  "sel25519",
  "pack25519",
  "unpack25519",
  "A",
  "Z",
  "M",
  "S",
  "inv25519",
  "crypto_scalarmult",
  "crypto_scalarmult_base",
  "crypto_box_beforenm",
];

const header = `/*
 * Generated by tools/port-tweetnacl.mjs from tweetnacl-js ${EXPECTED_VERSION}
 * (nacl-fast.js, sha256 ${EXPECTED_SHA256}).
 *
 * DO NOT EDIT BY HAND. Run \`npm run port\` in tools/ to regenerate, then
 * \`npm run verify\` to cross-check the result against tweetnacl on Node.
 *
 * tweetnacl-js is public domain (see tools/node_modules/tweetnacl/LICENSE).
 * Ported in 2014 by Dmitry Chestnykh and Devi Mandiri from TweetNaCl 20140427.
 *
 * Scope: Curve25519 (X25519) and XSalsa20-Poly1305 (secretbox) only — exactly
 * what packages/relay/src/crypto.ts uses. Key generation lives in Nacl.ets
 * because the PRNG comes from CryptoArchitectureKit, not from this file.
 */

const sigma: Uint8Array = new Uint8Array([101, 120, 112, 97, 110, 100, 32, 51, 50, 45, 98, 121, 116, 101, 32, 107]);

const _0: Uint8Array = new Uint8Array(16);

const _9: Uint8Array = new Uint8Array([
  9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
]);

function gf(init?: number[]): Float64Array {
  const r: Float64Array = new Float64Array(16);
  if (init !== undefined) {
    for (let i: number = 0; i < init.length; i++) r[i] = init[i];
  }
  return r;
}

const _121665: Float64Array = gf([0xdb41, 1]);
`;

const parts = [header];
parts.push(renderPoly1305(raw));
parts.push("");
for (const name of ORDERED_FUNCTIONS) parts.push(renderFunction(raw, name));

let output = parts.join("\n");
output = applyArktsFixes(output);
output = substitute(output, [
  // The class replaces the constructor-function form.
  ["new poly1305(", "new Poly1305(", 1],
]);

writeFileSync(OUTPUT_PATH, output);
console.log(`Wrote ${OUTPUT_PATH}`);
console.log(`  ${output.split("\n").length} lines, ${ORDERED_FUNCTIONS.length} functions + Poly1305`);
