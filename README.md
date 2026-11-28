[![make.fun](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/jnesarimas-create/diff-speed-20261126/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/jnesarimas-create/diff-speed-20261126/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)

# Diff two texts faster — fast drop-in for makefun-diff 1.0.0

A faster replacement for `makefun-diff 1.0.0` for the
[Diff two texts faster](https://make.fun/bounty/diff-speed-01-run-20261126)
bounty. The entry returns byte-for-byte the same patch `makefun-diff 1.0.0`
returns for `{ old, new }` — same lines, same Myers edit script with
make.fun's deletion-preferred tie-break, same hunks (3 lines of context,
runs at most 6 kept lines apart share a hunk), same `%` handling for a
final line without a newline.

## How it is faster

The reference spends its time allocating one path object per Myers cell
(~7M cells per practice case). This entry removes that cost:

- Lines are interned to integer ids once, so every comparison in the search
  is a single integer compare. The common prefix and suffix are stripped on
  the raw lines first, so lines that never enter the search are never
  interned.
- The search runs in a single fused WebAssembly module (driver.zig,
  compiled with Zig 0.15.1 to a 23,101-byte lean binary, 0 imports, DWARF
  stripped) that does prepare -> solve -> buildPatch in one linear memory.
  Revision 10 ships the lean build compiled with -O ReleaseSmall (37%
  smaller than the ReleaseFast build at 36,775 bytes, same warm and cold
  timings), which exports only memory, processAll,
  solve, beginCase and setLimit (prepare/buildPatch are dropped — the
  export set is selected by the `--export` flags at build time; the full
  module is 25,590 bytes and is kept in the workspace for the differential
  harnesses). Revision 6 ported the revision-4 banded hybrid Theorem-L engine into Zig,
  byte-for-byte: a lower bound from the unique-line LIS plus per-gap exact
  LCS (exact on practice: L_lb == L) bands each row to ~1,800 columns;
  low-frequency rows (cntB <= 128) update a 64-bit tails bitset directly,
  with O(1) two-level popcounts (wordPop/blockPop) for ranks, a maxJ/curL
  fast path for monotonic LIS extensions, monotonic band cursors, and a
  cold-path split so unchanged words skip the popcnt/stores; rows above that
  use a banded CIP bitset update over per-id masks. The WASM merges runs
  during backtracking, sizes its out region from the inputs and
  bounds-checks the backtrack against it (returning an error instead of
  overflowing into the trace), and grows its memory in 16 MiB chunks. One
  WASM instance is reused across calls for speed, but it is dropped whenever
  a call fails or leaves it holding more than 256 MiB. The bump allocator is
  bounded by setLimit() to the I/O buffer base, so the heap can never
  overwrite the inputs.
- Lines are interned in-module by a SIMD128 line splitter (16-byte newline
  scan) and a B-only compact 16-byte Slot table {hash, ptr, len, id} with a
  Murmur finalizer and generation stamps (no 1 MiB re-zero per case); only
  B's middle lines are inserted and A probes read-only. The common prefix
  and suffix are stripped with 16-byte vector comparisons before any
  hashing.
- `run.cjs` feeds the raw input JSON straight into the module's processAll,
  which parses it, diffs every case and writes answers.json in-module — no
  JSON.parse/stringify, no TextEncoder/TextDecoder in the hot path. JSON
  decode, line splitting and line hashing are fused into one pass, counts
  and the zero-match filter are fused into prepare, and buildPatch streams
  JSON-escaped output straight into the answers buffer (no patchBuf, no
  second pass). Revision 9 adds a zero-copy raw-JSON fast path: when a
  string contains only standard escapes (`\n \r \t \" \\ \b \f`), the
  decoder records raw line slices with no decoding and no copyForwards —
  raw equality mirrors decoded equality exactly on those escapes — and
  buildPatch copies the raw line bytes verbatim into the output. A string
  with `\/` or `\u` falls back to the in-place decoder, and the fast path
  is all-or-nothing per case (if exactly one side of a case is raw, the
  raw side is re-decoded so both sides match). On any error it falls back to the per-case `run()` path in
  `fallback.cjs` (lazily required, so the hot path never parses it). Lone
  UTF-16 surrogates are preserved as distinct 3-byte CESU-8 forms (never
  collapsed to U+FFFD), and re-escaped on output, so the diff is byte-exact
  vs makefun-diff even for lone surrogates.
- A pure-JavaScript implementation of the identical recurrence is kept in
  `fallback.cjs` (`editRuns`) as a fallback if WebAssembly is unavailable
  or the WASM call reports an error. Texts containing a lone surrogate skip
  the fused path (TextEncoder would collapse them) and go straight to the
  pure-JS path, which is exact for them.
- Identical texts are answered by one newline-counting loop (no tokenizing
  or interning); a pure insertion or deletion is a single run, with no
  search at all.
- The patch is built with plain array push + join (a slice+replace builder
  was benchmarked and is slower).

## Host (revision 10)

- `main.ts` is a 1-line host: `require('./run.cjs')`.
  `package.json` declares `{"type": "commonjs"}`, so the `.ts` file is
  treated as CommonJS by Node's type stripping (verified on Node 24.22.1;
  the grader runs Node 22.23.4, where the same rule applies) and `require`
  is available. This drops the ESM graph load and the 50 KB Base64 decode
  of the old host.
- The lean module ships as the raw binary `diff.wasm` (23,101 bytes, no
  Base64). `run.cjs` reads it once at load and compiles it synchronously.
  `fallback.cjs` uses a 64 MiB base for its I/O buffers (raised from
  16 MiB in revision 9) so a case that overflowed the main path's 12 MiB
  INPUT_OFF does not fail again in the fallback, and `run.cjs` drops its
  WASM instance/memory before calling the fallback so memory is not
  double-pinned. The `processAll` loop is wrapped in try/catch, so any
  WASM trap falls back instead of crashing the process; `mkdirSync` runs
  only if the output write throws ENOENT; the broken `fusedPatch()` was
  deleted in revision 10 (it called the `prepare` export the lean module
  no longer has) and `run()` goes straight to `diffPatch()`.
- Tight pre-sized memory: the input is read straight into WASM memory with
  `fs.readSync` at a 12 MiB offset (no JS Buffer copy of the 8.5 MB input)
  and the bump heap lives below it (measured peak scratch on the practice
  set is ~7 MiB — works at 7, fails at 6.5 — so 12 MiB leaves ~5 MiB
  headroom; revision 10 cut the peak from ~11.2 MiB by popping the
  SlotTable off the bump heap after prepare, shrinking the cap hint,
  and packing Line/Slot to 16 bytes each). Total memory is
  ~22 MiB with zero `memory.grow` on the practice set, vs ~90.5 MiB for
  the revision-6 host. The output cap starts at `inLen/4` and doubles +
  retries on -1 (re-reading the input, which the in-place decode destroyed)
  instead of falling back to slow JS.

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
- Direct-JSON differential: 517 checks, 0 failures (including 100
  lone-surrogate cases); direct-JSON edge suite: 134 checks, 0 failures
  (pretty-printed JSON, swapped keys, control chars `\u0000`–`\u001f`,
  Hangul U+D000–U+D7FF, empty/identical cases, `\u000a`/`\u000A` escapes,
  plus revision-9 cases: `\/` and `\uXXXX` escapes (`\u002f`, `\u005c`,
  `\u0020`, `\u0041`) on one side only with identical and different
  decoded text, mixed canonical/non-canonical escapes, lone surrogates on
  one side only, and lines ending in an escaped backslash + literal `n`
  with no trailing newline). The Zig engine alone was
  verified against the WAT oracle on **243,363 checks, 0 failures**; the
  fused pipeline against the JS reference on **2,011 checks, 0 failures**.
- Fallback paths verified: outCap-doubling retry (starting from a 1 KiB
  cap) gives 4/4 MATCH; the per-case `run()` fallback gives 4/4 MATCH.
  Forced -2 fallback (INPUT_OFF shrunk to 1 MiB so processAll returns -2
  on every case) gives 4/4 MATCH with no `inst.prepare` error — the
  revision-9 fusedPatch bug is gone.
- Corrupted-WASM fallback: with the embedded WASM deliberately corrupted,
  the entry falls back to the JS recurrence and still matches the practice
  set 4/4 byte-identical.
- Fast paths: identical 30,000-line texts in ~7 ms; pure insert/delete of
  25,000 lines in ~15–60 ms (past the ~23,170-line point where the old code
  ran the full O(D²) search and could exhaust memory).
- Speed on this machine (Node 24.22.1 — see the note below — 1 CPU, noisy
  shared VM, re-measured 2026-11-28 after revision 10): fused WASM
  pipeline **prep ~21.9 ms, solve ~16.7 ms, build ~2.4 ms, ~41 ms over
  the 4 practice cases**; `processAll` (the direct-JSON path, warm)
  **~43–44 ms**. Whole-process net CPU is **~147 ms** (control total
  CPU best 58.4 ms / median 62.0 ms; entry total CPU best 205.5 ms /
  median 209.4 ms, 5 runs). The breakdown of a cold run is roughly: Node
  startup ~83 ms, WASM load+instantiate ~1 ms, input read + memory grow
  ~7 ms, processAll ~70 ms (cache-cold on the 8.5 MB input), output
  write ~5 ms. The revision-6 host was ~117 ms whole-process under
  lighter load; the difference here is mostly VM noise and the control's
  own startup cost.

## Honest limits

- **Still above the top-10 leaderboard floor.** The top entries report
  0.00 ms (sub-10 ms tick) while this entry takes ~43 ms of WASM time
  over the 4 practice cases. Revision 9's zero-copy path saved ~8–9 ms of
  decode; revision 10 profiled the remainder and fixed the real bugs
  (broken `fusedPatch`, uncaught trap, disabled sync-predictor, 150,000
  total DP-cell budget) and cut peak memory ~11.2 → ~7 MiB, but the
  timings are unchanged: prepare (~21 ms — decode ~15 ms, ~6 ms of it
  `lineHash`, plus B-insert ~3 ms and A-probe ~5.5 ms) and solve (~17 ms
  — the row loop ~12–14 ms, ~12 ms of it Path 2's serial CIP chain) are
  both latency-bound, not branch-bound: an S_nz non-zero-word summary
  and Path-2 edge-mask hoisting were both tried, A/B-measured and
  reverted (exactly neutral). gapLcs is negligible (3,125 DP cells over
  281 calls). The ≤5–7 ms WASM-total target was NOT reached, and revision
  10 is the last revision — the next levers would be an algorithmic intern
  fix (sort-based intern or a cache-resident table) and a fundamentally
  faster Path 2, not more host or fusion work.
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

- `main.ts` — 1-line host: `require('./run.cjs')`.
- `run.cjs` — the hot path: raw `diff.wasm` load, tight memory layout,
  `fs.readSync` input, `processAll`, outCap doubling + retry, lazy
  fallback on error.
- `fallback.cjs` — per-case `run(input)` (straight to the pure-JS
  `diffPatch`/`editRuns` fallback; the fused path was removed in revision
  10), and the lone-surrogate guard. Lazily required only when processAll
  cannot run.
- `diff.wasm` — the lean Zig module (23,101 bytes, 0 imports, stripped;
  exports memory, processAll, solve, beginCase, setLimit). The full
  module (25,590 bytes, also exporting prepare/buildPatch) is kept in the
  workspace for the differential harnesses.
- `driver.zig` — the Zig source of the fused WASM module (prepare, solve,
  buildPatch, processAll), compiled with Zig 0.15.1, for review. The
  revision-4 WAT engine (`banded.wat`) is kept only as a differential
  oracle in the workspace, not shipped.
- `package.json` — `{"type": "commonjs"}`, so `main.ts` runs as CommonJS
  under Node type stripping.
