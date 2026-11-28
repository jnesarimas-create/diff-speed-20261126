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
  comparison in the search is a single integer compare.
- The Myers search itself runs in a tiny embedded WebAssembly module
  (`myers.wat`, 960 bytes compiled) over `Int32Array` V rows, keeping the
  full trace for one backtracking pass — about 2x faster than the same
  recurrence in JavaScript.
- A pure-JavaScript implementation of the identical recurrence is kept in
  `solve.js` (`editRuns`) as a fallback if WebAssembly is unavailable or
  the WASM call reports an error.
- The patch is built with plain array push + join.

## Verified

- Practice set: 4/4 cases byte-identical to the reference
  (`grade-local --driver process`: `passed: 1`, L1 regrade byte-for-byte).
- Differential fuzzing vs the reference: 3,000 small random cases, 300
  repeated-block cases, 21 edge cases (empty texts, missing trailing
  newline, `\r`, emoji/surrogate pairs, periodic repeats), 4 large
  adversarial cases (8,000-line disjoint texts, 5,000-line periodic text)
  — all identical.
- Speed on this machine (Node 24, 1 CPU, median of 5 runs per case):
  ~5.0–5.2x end-to-end faster than the house baseline over the 4 practice
  cases (~3.3 s → ~0.65 s); ~5.5–8.4x per case.

## Files

- `main.ts` — the harness driver (the house baseline's driver, unchanged):
  reads `/input/cases.json`, answers each case with `run`, writes
  `/output/answers.json`.
- `solve.js` — the entry: `run(input)`, the WASM module (base64), the JS
  fallback, and the patch builder.
- `myers.wat` — the WAT source of the embedded WASM module (compiled
  with wabt), for review.
