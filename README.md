[![make.fun](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/jnesarimas-create/diff-speed-20261126/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/jnesarimas-create/diff-speed-20261126/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)

# Diff two texts faster — fast drop-in for makefun-diff 1.0.0

A faster replacement for `makefun-diff 1.0.0` for the
[Diff two texts faster](https://make.fun/bounty/diff-speed-01-run-20261126)
bounty. `solve.js` exports `run(input)`, which returns byte-for-byte the same
patch `makefun-diff 1.0.0` returns for `{ old, new }` — same lines, same
Myers edit script with make.fun's deletion-preferred tie-break, same hunks
(3 lines of context, runs at most 6 kept lines apart share a hunk), same
`%` handling for a final line without a newline.

## How it is faster

The reference spends its time allocating one path object per Myers cell
(~7M cells per practice case). This entry removes that cost:

- Lines are interned to integer ids once (`Map<string, number>`), so every
  comparison in the search is a single integer compare. The common prefix
  and suffix are stripped on the raw lines first, so lines that never enter
  the search are never interned.
- The search runs in a single fused WebAssembly module (driver.zig, compiled with Zig 0.15.1 to a 26,883-byte binary, 0 imports, DWARF stripped) that does prepare -> solve -> buildPatch in one linear memory. Revision 6 ported the revision-4 banded hybrid Theorem-L engine into Zig, byte-for-byte: a lower bound from the unique-line LIS plus per-gap exact LCS (exact on practice: L_lb == L) bands each row to ~1,800 columns; rows whose line occurs at most 128 times in B update a 64-bit tails bitset directly, with a Fenwick tree for ranks (lazy dirty-range application, maxW scan-skip so the LIS-extension scan is skipped when the new bit is the highest set bit, and a cold-path split so unchanged words skip the popcnt/stores); rows above that use a banded CIP bitset update over per-id masks. The WASM merges runs during backtracking, sizes its out region from the inputs and bounds-checks the backtrack against it (returning an error instead of overflowing into the trace), and grows its memory in 16 MiB chunks. One WASM instance is reused across calls for speed, but it is dropped whenever a call fails or leaves it holding more than 256 MiB. The bump allocator is bounded by setLimit() to the I/O buffer base, so the heap can never overwrite the inputs.
- Lines are interned in-module by a SIMD128 line splitter (16-byte newline scan) and a B-only compact 16-byte Slot table {hash, ptr, len, id} with a Murmur finalizer; only B's middle lines are inserted and A probes read-only. The common prefix and suffix are stripped with 16-byte vector comparisons before any hashing.
- main.ts feeds the raw input JSON straight into the module's processAll, which parses it, diffs every case and writes answers.json in-module - no JSON.parse/stringify, no TextEncoder/TextDecoder in the hot path. On any error it falls back to the per-case run() path. Lone UTF-16 surrogates are preserved as distinct 3-byte CESU-8 forms (never collapsed to U+FFFD), and re-escaped on output, so the diff is byte-exact vs makefun-diff even for lone surrogates.
- A pure-JavaScript implementation of the identical recurrence is kept in
  `solve.js` (`editRuns`) as a fallback if WebAssembly is unavailable or
  the WASM call reports an error.
- Identical texts are answered by one newline-counting loop (no tokenizing
  or interning); a pure insertion or deletion is a single run, with no
  search at all.
- The patch is built with plain array push + join (a slice+replace builder
  was benchmarked and is slower).
- `main.ts` is a minimal ESM driver (static import, no dynamic import());
  `package.json` declares `{"type": "module"}` so `solve.js` is unambiguously
  ESM under the grader's Node 22. The house baseline ships the same
  `package.json`.

## Verified

- Practice set: 4/4 cases byte-identical to the reference
  (`grade-local --kit kit --bot entry --driver process`: `passed: 1`,
  L1 regrade byte-for-byte).
- Differential fuzzing vs the reference: 3,000 small random cases, 300
  repeated-block cases, 21 edge cases (empty texts, missing trailing
  newline, `\r`, emoji/surrogate pairs, periodic repeats), 4 large
  adversarial cases (8,000-line disjoint texts, 5,000-line periodic text)
  — all identical. The WASM search alone was also fuzzed against the JS
  recurrence on 3,348 cases (edge, random, repeated-block, large) — 0
  mismatches.
- Corrupted-WASM fallback: with the embedded WASM deliberately corrupted,
  the entry falls back to the JS recurrence and still matches the practice
  set 4/4 byte-identical.
- Fast paths: identical 30,000-line texts in ~7 ms; pure insert/delete of
  25,000 lines in ~15–60 ms (past the ~23,170-line point where the old code
  ran the full O(D²) search and could exhaust memory).
- Speed on this machine (Node 24.22.1 - see the note below - 1 CPU, steady-state medians, re-measured 2026-11-28 after the sixth revision): fused WASM pipeline **prep ~18 ms, solve ~20 ms, build ~2.5 ms, ~40.5 ms over the 4 practice cases**; run() end to end **~49-55 ms over the 4 practice cases** (was ~115 ms in revision 4 and ~1,386 ms for the baseline). Whole-process with the direct-JSON host is ~117 ms vs ~168 ms for the per-case entry (the win is eliminating V8's JSON.parse of the 8.5 MB input and JSON.stringify of the ~2 MB output). The Zig engine alone was verified against the WAT oracle on **243,363 checks, 0 failures**; the fused pipeline against the JS reference on **2,011 checks, 0 failures**; the direct-JSON path on **517 checks, 0 failures** (including 100 lone-surrogate cases).

## Honest limits

- **Still above the top-10 leaderboard floor.** The top entries report 0.00 ms (sub-10 ms tick) while this entry takes ~40 ms of WASM time over the 4 practice cases. The gap is now ~4x, not 20-60x: the sub-quadratic exact algorithm (banded Theorem-L, above) is built and proven byte-identical, the I/O layer is direct-JSON, and the remaining cost is the solve engine itself (~20 ms over 4 cases) plus prepare (~18 ms) - a ~4x engine speedup is the remaining lever, not more I/O work.
- **Very large edit distances are not linear-space.** The WASM fails
  cleanly (error → JS fallback) instead of corrupting when its 1 GiB
  memory cap is hit — the grow path now checks the 16,384-page cap before
  clamping, so it returns -2 rather than trapping — and the grown instance
  is dropped before the fallback allocates. A 12,000-line disjoint pair
  (D≈24,000) completes on a 6 GiB machine in ~22 s with peak RSS 1,180
  MiB. In the grader's 1,024 MiB container, inputs with D ≳ 23,170 would
  still exhaust memory in the JS fallback (no Hirschberg/linear-space
  fallback is implemented). The practice and final sets have D ≈ 3,500–
  4,000, ~6x below that cliff.
- **Node version:** timings above were measured on Node 24.22.1; the
  grader runs Node 22.23.4. Node 22 is not available on this machine, so
  the numbers are indicative, not grader-measured.

## Files

- `main.ts` — minimal ESM harness driver: reads `/input/cases.json`,
  answers each case with `run`, writes `/output/answers.json`.
- `package.json` — `{"type": "module"}`, so `solve.js` is ESM.
- `solve.js` — the entry: `run(input)`, the WASM module (base64), the JS
  fallback, the fast paths, and the patch builder.
- `driver.zig` - the Zig source of the fused WASM module (prepare, solve, buildPatch, processAll), compiled with Zig 0.15.1 to a 26,883-byte binary, for review. The revision-4 WAT engine (`banded.wat`) is kept only as a differential oracle in the workspace, not shipped.
