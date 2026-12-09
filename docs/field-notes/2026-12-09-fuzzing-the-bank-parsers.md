# Fuzzing the bank parsers: three bugs in an afternoon

## What we saw
Nothing, yet. wimg reads bytes from banks (FinTS replies, MT940, CAMT) and from files (CSV), but only Comdirect has ever sent it real data. We wanted to know what a broken or unusual answer from another bank would do.

## How we measured
Zig 0.17's built-in fuzzer (`libwimg/src/fuzz.zig`, `zig build fuzz --fuzz=300K`). Each test feeds random bytes to a parser and checks every booking that comes out: valid UTF-8, no control bytes, a real calendar date. The first run started from two hand-written seeds per parser and covered 4–9 % of the binary. Seeding from the parsers' own test inputs (`scripts/fuzz-seeds.ts`, 148 seeds) lifted the FinTS reply parser to about 10 % within 500,000 runs.

## Cause
1. **Impossible dates were stored.** MT940 (`:61:`) and CAMT (`<Dt>`) took month and day as two digits each without a range check, so `2026-13-40` became a booking.
2. **Control bytes in CSV texts.** The bank parsers strip them; the CSV path didn't. The JSON writer escaped them, so the apps didn't break, but the texts showed garbage.
3. **An overflow in the TAN reply.** `HITAN:5:791…` was read digit by digit into a `u8`: `79 * 10 + 1` overflows. Debug builds panic; the apps' release builds wrap silently and carry on with a wrong version. Five more loops in `fints.zig` read digits the same way, three of them lengths (`@len@`) that later moved a read position.

## Fix
Dates outside 1–12 / 1–31 are rejected; `toUtf8` (used by every import) turns control bytes into spaces (ids hash the raw bytes, so none changed); every digit loop in `fints.zig` saturates (`*|`, `+|`), and a binary length can never move the position past the end of the reply.

## Proof
Each found input is a test now (the CSV one in `fuzz.zig`'s seeds, the FinTS ones in `fints.zig`). After the fixes: 913,335 MT940, 606,394 CAMT, 300,745 CSV and 503,145 FinTS reply runs without a failure. `zig build test` runs every seed, so CI repeats them on each build.

## Lesson
Any number that comes from outside is untrusted, including "the version of this segment". Release builds don't trap overflow, so a fuzzer in Debug mode finds what production would only get wrong quietly. Seeding from the existing tests is the cheap 80 %: the fuzzer starts where the parser does real work instead of at the first rejected byte.
