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
- The Myers search itself runs in a tiny embedded WebAssembly module
  (`myers.wat`, 1231 bytes compiled) over `Int32Array` V rows, keeping the
  full trace for one backtracking pass. The WASM carries the previous row's
  value forward instead of re-loading it, merges runs during backtracking,
  sizes its out region from the inputs and bounds-checks the backtrack
  against it (returning an error instead of overflowing into the trace),
  and grows its memory in 16 MiB chunks instead of reserving 64 MiB up
  front. One WASM instance is reused across calls for speed, but it is
  dropped whenever a call fails or leaves it holding more than 256 MiB:
  WebAssembly memory can never shrink, so a long-lived instance that grew
  toward the 1 GiB cap would otherwise pin that memory underneath the JS
  fallback's own trace (measured peak RSS on a 12,000-line disjoint case:
  1,180 MiB with the drop, 2,205 MiB without it). A fresh instance per
  call was tried and rejected — freeing a grown instance on every call
  cost ~1.5x in GC churn.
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
- Speed on this machine (Node 24.22.1 — see the note below — 1 CPU, median
  of 5 runs per case, re-measured 2026-11-28 after the second revision):
  **4.7–5.5x per case** (mine 56–76 ms vs baseline 284–384 ms CPU) and
  **4.7–4.9x end-to-end** in-process (mine 275–287 ms vs baseline
  1,337–1,347 ms CPU over the 4 practice cases). Cold process wall time
  including Node startup and TS stripping: mine 0.52–0.65 s vs baseline
  1.72–1.75 s (~2.7–3.3x; the gap is the fixed startup cost both pay).

## Honest limits

- **This is still far from the top-10 leaderboard floor.** The top entries
  report 0.00 ms (sub-10 ms tick) while this entry takes ~60 ms per case.
  Closing a 20–60x gap needs a sub-quadratic exact algorithm, and none is
  known that preserves makefun-diff's deletion-preferred tie-break: a
  run-collapsed Pareto-LIS reduction was tested exhaustively and diverges
  from Myers on 3.5% of small cases (and on all 4 practice cases), so it
  cannot be used — the gate is byte-identical. The remaining cost is the
  full O((N+M)D) Myers grid (~7M cells/case); the snake steps are
  negligible (0.02–0.03M) and there are no dead cells, so SIMD snake work
  and dead-diagonal skipping buy nothing, and WASM micro-optimisation
  (carry-forward loads) measured only ~1.02x.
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
- `myers.wat` — the WAT source of the embedded WASM module (compiled
  with wabt), for review.
