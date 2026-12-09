#!/usr/bin/env bun
// Collects the string literals from libwimg's parser tests into fuzz seed
// files, so the fuzzer starts from inputs that already reach deep into each
// parser (MT940, CAMT, CSV, FinTS replies). Rerun after adding tests:
//
//   bun scripts/fuzz-seeds.ts
//
// Output: libwimg/src/fuzz_seeds/<name>.seeds, each seed as a little-endian
// u32 length followed by the bytes (the format std.testing.Smith reads).
// Only made-up test data goes in: these are the tests' own inputs.

import { readFileSync, writeFileSync, mkdirSync } from "node:fs";

const root = new URL("../libwimg/src/", import.meta.url).pathname;
const SOURCES: Record<string, string> = { mt940: "mt940.zig", camt: "camt.zig", csv: "parser.zig", fints: "fints.zig" };
const MIN = 16; // shorter literals are labels and expected values, not inputs
const MAX = 4096; // the fuzz tests' input buffer

function decodeEscape(src: string, i: number, out: number[]): number {
  const c = src[i + 1];
  const simple: Record<string, number> = { n: 10, r: 13, t: 9, "\\": 92, "'": 39, '"': 34 };
  if (c in simple) {
    out.push(simple[c]);
    return i + 2;
  }
  if (c === "x") {
    out.push(parseInt(src.slice(i + 2, i + 4), 16));
    return i + 4;
  }
  if (c === "u") {
    const end = src.indexOf("}", i);
    out.push(...Buffer.from(String.fromCodePoint(parseInt(src.slice(i + 3, end), 16)), "utf8"));
    return end + 1;
  }
  out.push(92);
  return i + 1;
}

/** Every string literal expression in the source ("a" ++ "b" and \\ lines joined). */
function literals(src: string): Buffer[] {
  const found: Buffer[] = [];
  let cur: number[] | null = null;
  const flush = () => {
    if (cur) found.push(Buffer.from(cur));
    cur = null;
  };
  let i = 0;
  while (i < src.length) {
    const ch = src[i];
    if (ch === "/" && src[i + 1] === "/") {
      i = src.indexOf("\n", i);
      if (i < 0) break;
      continue;
    }
    if (ch === "\\" && src[i + 1] === "\\") {
      // Multiline literal: this line and the following \\ lines.
      cur ??= [];
      let first = true;
      for (;;) {
        const eol = src.indexOf("\n", i);
        const line = src.slice(i + 2, eol < 0 ? undefined : eol);
        if (!first) cur.push(10);
        cur.push(...Buffer.from(line, "utf8"));
        first = false;
        if (eol < 0) {
          i = src.length;
          break;
        }
        const next = src.slice(eol + 1).match(/^[ \t]*\\\\/);
        if (!next) {
          i = eol + 1;
          break;
        }
        i = eol + 1 + next[0].length - 2;
      }
      continue;
    }
    if (ch === '"') {
      cur ??= [];
      i++;
      while (i < src.length && src[i] !== '"') {
        if (src[i] === "\\") i = decodeEscape(src, i, cur);
        else {
          const cp = src.codePointAt(i)!;
          const s = String.fromCodePoint(cp);
          cur.push(...Buffer.from(s, "utf8"));
          i += s.length;
        }
      }
      i++;
      // Joined with ++ to the next literal? Then keep collecting.
      const rest = src.slice(i).match(/^\s*\+\+\s*/);
      if (rest && (src[i + rest[0].length] === '"' || src.startsWith("\\\\", i + rest[0].length))) {
        i += rest[0].length;
        continue;
      }
      flush();
      continue;
    }
    if (cur && !/\s/.test(ch)) flush();
    i++;
  }
  flush();
  return found;
}

mkdirSync(`${root}fuzz_seeds`, { recursive: true });
for (const [name, file] of Object.entries(SOURCES)) {
  const src = readFileSync(root + file, "utf8");
  // Only inside test blocks and test_ constants, never production strings.
  // A test's first line (its name) is skipped.
  const parts = [...src.matchAll(/^(?:test "[^\n]*\{|const test_\w+ =)[\s\S]*?^(?:\}|;)/gm)].map((m) =>
    m[0].startsWith("test ") ? m[0].slice(m[0].indexOf("\n")) : m[0],
  );
  const seen = new Set<string>();
  const chunks: Buffer[] = [];
  for (const lit of parts.flatMap(literals)) {
    if (lit.length < MIN) continue;
    const seed = lit.subarray(0, MAX);
    const key = seed.toString("latin1");
    if (seen.has(key)) continue;
    seen.add(key);
    const len = Buffer.alloc(4);
    len.writeUInt32LE(seed.length);
    chunks.push(len, seed);
  }
  writeFileSync(`${root}fuzz_seeds/${name}.seeds`, Buffer.concat(chunks));
  console.log(`${name}: ${seen.size} seeds from ${file}`);
}
