;; Revision 4, Step 1: Exact Banded Hybrid Bitset Theorem-L in WebAssembly.
;;
;; Same export ABI as myers.wat so entry/solve.js needs only a new WASM_B64:
;;   solve(aPtr, bPtr, n, m, outPtr, scratchPtr, outPairs) -> i32  (same ABI)
;;   a, b: Int32Array id arrays (JS-interned middle lines), n, m > 0.
;;   Returns the run count (>= 0) with (kind, count) pairs written REVERSED
;;   (last run first) into outPtr, already merged — exactly as myers.wat did.
;;   Negative returns mean "fall back to the JS engine":
;;     -2  memory could not grow (or the >16384-page guard fired)
;;     -4  the out region would overflow (should not happen: runs <= 2*(n+m)+1)
;;     -5  the frontier arena overflowed its cap
;;
;; Algorithm (proven byte-identical to makefun-diff 1.0.0 by the pure-JS
;; prototype rev3/theorem-l.mjs: 1,513,735 differential checks, 0 failures):
;;   1. Zero-match filter: keep only ids present in both texts (orig index maps).
;;   2. Sparse Direct-j Pareto-LIS over the compacted arrays: CSR occurrence
;;      lists of B' per id (descending j), tails[1..L] strictly increasing,
;;      full frontier arena (nodeI, nodeJ, nodePrev; head[r] = latest node).
;;      Same-row same-rank keeps the SMALLEST j (overwrite nodeJ).
;;   3. Min-i backtracking: for r = L..1, walk head[r] via nodePrev while
;;      nodeJ < jBound, remembering the last valid node; emit its pair.
;;   4. Pairs -> merged runs (KEEP/DELETE/INSERT), written reversed to out.
;;
;; Scratch layout (bump-allocated from scratchPtr, all i32 words unless noted):
;;   cntB   (maxId+1)  counts of each id in b
;;   cntA   (maxId+1)  counts of each id in a
;;   ap     n          compacted A ids
;;   origA  n          A' index -> original a index
;;   bp     m          compacted B ids
;;   origB  m          B' index -> original b index
;;   cntBp  (maxId+1)  counts of each id in bp (reused for CSR offsets)
;;   occOff (maxId+2)  CSR offsets (prefix sums of cntBp)
;;   occCur (maxId+2)  CSR write cursors
;;   occ    m2         CSR occurrence lists (descending j per id; one slot per bp index)
;;   tails  (min+2)    tails[0] = -1 sentinel; tails[1..L]
;;   head   (min+2)    head[r] = latest arena node of rank r, or -1
;;   nodeI  ARENA_CAP  frontier arena
;;   nodeJ  ARENA_CAP
;;   nodePrev ARENA_CAP
;;   pairs  2*(min+1)  backtracked (i, j) pairs, ascending after reversal
;; where min = min(n2, m2), ARENA_CAP = 1048576 nodes.
;;
;; Memory: the module starts at 16 pages and grows itself in 16 MiB chunks
;; (never past 16384 pages = 1 GiB). The caller only has to cover the inputs
;; and the out region; the WASM grows for the scratch it needs.

(module
  (memory (export "memory") 16 16384)

  (global $ARENA_MAX i32 (i32.const 16777216))
  (global $dbgUub (mut i32) (i32.const 0))
  (global $dbgVub (mut i32) (i32.const 0))
  (global $dbgLlb (mut i32) (i32.const 0))
  (global $dbgCipW (mut i32) (i32.const 0))
  (global $dbgExitW (mut i32) (i32.const 0))
  (global $dbgP1 (mut i32) (i32.const 0))
  (global $dbgExitChg (mut i32) (i32.const 0))
  (global $dbgExitSteady (mut i32) (i32.const 0))
  (func (export "dbgBand") (result i32 i32 i32) (global.get $dbgUub) (global.get $dbgVub) (global.get $dbgLlb))
  (func (export "dbgCounts") (result i32 i32 i32) (global.get $dbgCipW) (global.get $dbgExitW) (global.get $dbgP1))
  (func (export "dbgExit") (result i32 i32) (global.get $dbgExitChg) (global.get $dbgExitSteady))
  (global $INF i32 (i32.const 2147483647))

  ;; Grow linear memory to at least $needBytes bytes (16 MiB chunks).
  ;; Returns 0 on success, -2 on failure (including the >16384-page guard).
  (func $ensure (param $needBytes i32) (result i32)
    (local $needPages i32)
    (local $curPages i32)
    (local $growBy i32)
    ;; Guard the +65535 below against 32-bit wraparound on hostile input.
    (if (i32.gt_u (local.get $needBytes) (i32.const 4294901760))
      (then (return (i32.const -2))))
    (local.set $needPages
      (i32.div_u (i32.add (local.get $needBytes) (i32.const 65535)) (i32.const 65536)))
    (if (i32.gt_u (local.get $needPages) (i32.const 16384))
      (then (return (i32.const -2))))
    (local.set $curPages (memory.size))
    (if (i32.le_u (local.get $needPages) (local.get $curPages))
      (then (return (i32.const 0))))
    (local.set $growBy (i32.sub (local.get $needPages) (local.get $curPages)))
    ;; Round the growth up to 16 MiB chunks (256 pages) to amortise grows.
    (local.set $growBy
      (i32.mul
        (i32.div_u (i32.add (local.get $growBy) (i32.const 255)) (i32.const 256))
        (i32.const 256)))
    (if (i32.gt_u (i32.add (local.get $curPages) (local.get $growBy)) (i32.const 16384))
      (then (local.set $growBy (i32.sub (i32.const 16384) (local.get $curPages)))))
    (if (i32.eqz (local.get $growBy))
      (then (return (i32.const -2))))
    (if (i32.lt_s (memory.grow (local.get $growBy)) (i32.const 0))
      (then (return (i32.const -2))))
    (return (i32.const 0)))

  ;; Fenwick tree over per-word popcounts (base = byte offset, n = word count).
  ;; $fAdd adds delta to word i (0-based); $fSum returns popcount of words [0..i).
  (func $fAdd (param $base i32) (param $n i32) (param $i i32) (param $delta i32)
    (local $x i32)
    (local.set $x (i32.add (local.get $i) (i32.const 1)))
    (block $done
      (loop $loop
        (br_if $done (i32.gt_u (local.get $x) (local.get $n)))
        (i32.store (i32.add (local.get $base) (i32.shl (local.get $x) (i32.const 2)))
          (i32.add (i32.load (i32.add (local.get $base) (i32.shl (local.get $x) (i32.const 2)))) (local.get $delta)))
        (local.set $x (i32.add (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $loop))))
  (func $fSum (param $base i32) (param $i i32) (result i32)
    (local $s i32) (local $x i32)
    (local.set $s (i32.const 0))
    (local.set $x (local.get $i))
    (block $done
      (loop $loop
        (br_if $done (i32.eqz (local.get $x)))
        (local.set $s (i32.add (local.get $s)
          (i32.load (i32.add (local.get $base) (i32.shl (local.get $x) (i32.const 2))))))
        (local.set $x (i32.sub (local.get $x) (i32.and (local.get $x) (i32.sub (i32.const 0) (local.get $x)))))
        (br $loop)))
    (return (local.get $s)))

  (func (export "solve")
    (param $aPtr i32) (param $bPtr i32) (param $n i32) (param $m i32)
    (param $outPtr i32) (param $scratchPtr i32) (param $outPairs i32)
    (result i32)
    ;; Scratch pointers (byte offsets, bump-allocated).
    (local $maxId i32)
    (local $cntB i32) (local $cntA i32)
    (local $ap i32) (local $origA i32) (local $bp i32) (local $origB i32)
    (local $cntBp i32) (local $occOff i32) (local $occCur i32) (local $occ i32)
    (local $tails i32) (local $head i32)
    (local $nodeI i32) (local $nodeJ i32) (local $nodePrev i32)
    (local $pairs i32)
    (local $n2 i32) (local $m2 i32) (local $minNM i32)
    (local $arenaCap i32)
    ;; Banded hybrid scratch pointers.
    (local $S i32) (local $fenwick i32) (local $maskIdx i32) (local $masks i32)
    (local $deltaArr i32) (local $posB i32)
    (local $lisTails i32) (local $lisTailIdx i32) (local $lisPrev i32)
    (local $anchorI i32) (local $anchorJ i32)
    (local $dpPrev i32) (local $dpCur i32)
    (local $W i32) (local $uUb i32) (local $vUb i32) (local $Llb i32)
    (local $numHigh i32) (local $slot i32)
    ;; Lower-bound temps.
    (local $lisLen i32) (local $U i32) (local $k2 i32)
    (local $iNext i32) (local $jNext i32) (local $ga i32) (local $gb i32)
    (local $x i32) (local $y i32)
    ;; Banded engine temps.
    (local $wLo i32) (local $wHi i32) (local $jLo i32) (local $jHi i32)
    (local $basePop i32) (local $exitEnd i32) (local $w i32) (local $bit i32)
    (local $delta i32) (local $b i32)
    (local $carry i64) (local $borrow i64) (local $carryOut i64) (local $borrowOut i64)
    (local $s i64) (local $sNew i64) (local $mm i64) (local $uu i64)
    (local $shifted i64) (local $sub i64) (local $added i64) (local $lsb i64)
    (local $i i32) (local $j i32) (local $k i32) (local $id i32)
    (local $L i32) (local $nodes i32)
    (local $lo i32) (local $hi i32) (local $mid i32) (local $t i32) (local $r i32)
    (local $jBound i32) (local $cur i32) (local $best i32)
    (local $runCount i32) (local $oi i32) (local $ni i32)
    (local $need i32)

    ;; --- maxId over a and b ---
    (local.set $maxId (i32.const -1))
    (local.set $i (i32.const 0))
    (block $doneA
      (loop $loopA
        (br_if $doneA (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $id (i32.load (i32.add (local.get $aPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (if (i32.gt_s (local.get $id) (local.get $maxId)) (then (local.set $maxId (local.get $id))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $loopA)))
    (local.set $i (i32.const 0))
    (block $doneB
      (loop $loopB
        (br_if $doneB (i32.ge_u (local.get $i) (local.get $m)))
        (local.set $id (i32.load (i32.add (local.get $bPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (if (i32.gt_s (local.get $id) (local.get $maxId)) (then (local.set $maxId (local.get $id))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $loopB)))

    ;; --- scratch layout (words) ---
    ;; cntB/cntA/cntBp/occOff/occCur: maxId+2 words each (occOff needs +2).
    (local.set $cntB (local.get $scratchPtr))
    (local.set $cntA (i32.add (local.get $cntB) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (local.set $ap (i32.add (local.get $cntA) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (local.set $origA (i32.add (local.get $ap) (i32.shl (local.get $n) (i32.const 2))))
    (local.set $bp (i32.add (local.get $origA) (i32.shl (local.get $n) (i32.const 2))))
    (local.set $origB (i32.add (local.get $bp) (i32.shl (local.get $m) (i32.const 2))))
    (local.set $cntBp (i32.add (local.get $origB) (i32.shl (local.get $m) (i32.const 2))))
    (local.set $occOff (i32.add (local.get $cntBp) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (local.set $occCur (i32.add (local.get $occOff) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    ;; occ (R words) starts after occCur; its address is fixed once R is known.
    ;; tails/head: min(n,m)+2 words each; arena: 3 * ARENA_CAP words; pairs: 2*(min+1).
    ;; We grow memory in two steps: first for everything except occ/arena,
    ;; then (after R is known) for occ + arena.

    ;; Ensure memory covers through occCur BEFORE zeroing anything
    ;; (Gemini re-check #3: $zLoop wrote before $ensure and trapped OOB on
    ;; hidden inputs with 3*(maxId+2)+2*(n+m) > 262144).
    (local.set $need (i32.add (local.get $occCur) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (if (i32.ne (call $ensure (local.get $need)) (i32.const 0))
      (then (return (i32.const -2))))

    ;; Zero the count arrays.
    (local.set $i (i32.const 0))
    (block $zDone
      (loop $zLoop
        (br_if $zDone (i32.ge_u (local.get $i) (i32.add (local.get $maxId) (i32.const 2))))
        (i32.store (i32.add (local.get $cntB) (i32.shl (local.get $i) (i32.const 2))) (i32.const 0))
        (i32.store (i32.add (local.get $cntA) (i32.shl (local.get $i) (i32.const 2))) (i32.const 0))
        (i32.store (i32.add (local.get $cntBp) (i32.shl (local.get $i) (i32.const 2))) (i32.const 0))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $zLoop)))

    ;; cntB[id]++ for b; cntA[id]++ for a.
    (local.set $i (i32.const 0))
    (block $cbDone
      (loop $cbLoop
        (br_if $cbDone (i32.ge_u (local.get $i) (local.get $m)))
        (local.set $id (i32.load (i32.add (local.get $bPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (i32.store (i32.add (local.get $cntB) (i32.shl (local.get $id) (i32.const 2)))
          (i32.add (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $cbLoop)))
    (local.set $i (i32.const 0))
    (block $caDone
      (loop $caLoop
        (br_if $caDone (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $id (i32.load (i32.add (local.get $aPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (i32.store (i32.add (local.get $cntA) (i32.shl (local.get $id) (i32.const 2)))
          (i32.add (i32.load (i32.add (local.get $cntA) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $caLoop)))

    ;; Zero-match filter: ap/origA (a lines present in b), bp/origB likewise.
    (local.set $n2 (i32.const 0))
    (local.set $i (i32.const 0))
    (block $faDone
      (loop $faLoop
        (br_if $faDone (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $id (i32.load (i32.add (local.get $aPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (if (i32.gt_u (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $ap) (i32.shl (local.get $n2) (i32.const 2))) (local.get $id))
            (i32.store (i32.add (local.get $origA) (i32.shl (local.get $n2) (i32.const 2))) (local.get $i))
            (local.set $n2 (i32.add (local.get $n2) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $faLoop)))
    (local.set $m2 (i32.const 0))
    (local.set $i (i32.const 0))
    (block $fbDone
      (loop $fbLoop
        (br_if $fbDone (i32.ge_u (local.get $i) (local.get $m)))
        (local.set $id (i32.load (i32.add (local.get $bPtr) (i32.shl (local.get $i) (i32.const 2)))))
        (if (i32.gt_u (i32.load (i32.add (local.get $cntA) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $bp) (i32.shl (local.get $m2) (i32.const 2))) (local.get $id))
            (i32.store (i32.add (local.get $origB) (i32.shl (local.get $m2) (i32.const 2))) (local.get $i))
            (local.set $m2 (i32.add (local.get $m2) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $fbLoop)))

    ;; No matches at all: runs are DELETE n, INSERT m (chronological order;
    ;; the out region holds them reversed, so INSERT m goes first).
    ;; Only write runs with count > 0, and only if the out region fits them.
    (if (i32.or (i32.eqz (local.get $n2)) (i32.eqz (local.get $m2)))
      (then
        (if (i32.lt_u (local.get $outPairs) (i32.const 2)) (then (return (i32.const -4))))
        (local.set $runCount (i32.const 0))
        (if (i32.gt_u (local.get $m) (i32.const 0))
          (then
            (i32.store (local.get $outPtr) (i32.const 2)) ;; INSERT
            (i32.store (i32.add (local.get $outPtr) (i32.const 4)) (local.get $m))
            (local.set $runCount (i32.const 1))))
        (if (i32.gt_u (local.get $n) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 1)) ;; DELETE
            (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4))) (local.get $n))
            (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))
        (return (local.get $runCount))))

    ;; --- scratch layout, part 2 ---
    ;; occ holds one slot per bp index (m2 words), NOT R words: the CSR
    ;; stores each bp index exactly once (Gemini re-check #3: occ was sized
    ;; to R*4 bytes, a 300x over-allocation with a false -6 cap).
    (local.set $minNM (local.get $n2))
    (if (i32.lt_u (local.get $m2) (local.get $n2)) (then (local.set $minNM (local.get $m2))))
    ;; Frontier arena: (n2+m2)*8 + 131072 nodes, capped at ARENA_MAX.
    ;; Overflow returns -5 and the JS fallback handles the case.
    (local.set $arenaCap (i32.add (i32.shl (i32.add (local.get $n2) (local.get $m2)) (i32.const 3)) (i32.const 131072)))
    (if (i32.gt_u (local.get $arenaCap) (global.get $ARENA_MAX))
      (then (local.set $arenaCap (global.get $ARENA_MAX))))
    ;; W = ceil(m2/64) bitset words; numHigh = ids with cntB>4 present in a.
    (local.set $W (i32.shr_u (i32.add (local.get $m2) (i32.const 63)) (i32.const 6)))
    (local.set $numHigh (i32.const 0))
    (local.set $i (i32.const 0))
    (block $nhDone
      (loop $nhLoop
        (br_if $nhDone (i32.gt_u (local.get $i) (local.get $maxId)))
        (if (i32.and
              (i32.gt_u (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $i) (i32.const 2)))) (i32.const 128))
              (i32.gt_u (i32.load (i32.add (local.get $cntA) (i32.shl (local.get $i) (i32.const 2)))) (i32.const 0)))
          (then (local.set $numHigh (i32.add (local.get $numHigh) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $nhLoop)))
    (local.set $occ (i32.add (local.get $occCur) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    ;; Banded engine regions (all i32 words unless noted i64):
    ;;   S (W i64), fenwick (W+2), deltaArr (W), maskIdx (maxId+2),
    ;;   masks (numHigh*W i64), posB (maxId+2),
    ;;   lisTails/lisTailIdx (minNM+2 each), lisPrev (minNM+1),
    ;;   anchorI/anchorJ (minNM+1 each), dpPrev/dpCur (m2+1 each).
    (local.set $S (i32.add (local.get $occ) (i32.shl (local.get $m2) (i32.const 2))))
    (local.set $fenwick (i32.add (local.get $S) (i32.shl (local.get $W) (i32.const 3))))
    (local.set $deltaArr (i32.add (local.get $fenwick) (i32.shl (i32.add (local.get $W) (i32.const 2)) (i32.const 2))))
    (local.set $maskIdx (i32.add (local.get $deltaArr) (i32.shl (local.get $W) (i32.const 2))))
    (local.set $masks (i32.add (local.get $maskIdx) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (local.set $posB (i32.add (local.get $masks) (i32.shl (i32.mul (local.get $numHigh) (local.get $W)) (i32.const 3))))
    (local.set $lisTails (i32.add (local.get $posB) (i32.shl (i32.add (local.get $maxId) (i32.const 2)) (i32.const 2))))
    (local.set $lisTailIdx (i32.add (local.get $lisTails) (i32.shl (i32.add (local.get $minNM) (i32.const 2)) (i32.const 2))))
    (local.set $lisPrev (i32.add (local.get $lisTailIdx) (i32.shl (i32.add (local.get $minNM) (i32.const 2)) (i32.const 2))))
    (local.set $anchorI (i32.add (local.get $lisPrev) (i32.shl (i32.add (local.get $minNM) (i32.const 1)) (i32.const 2))))
    (local.set $anchorJ (i32.add (local.get $anchorI) (i32.shl (i32.add (local.get $minNM) (i32.const 1)) (i32.const 2))))
    (local.set $dpPrev (i32.add (local.get $anchorJ) (i32.shl (i32.add (local.get $minNM) (i32.const 1)) (i32.const 2))))
    (local.set $dpCur (i32.add (local.get $dpPrev) (i32.shl (i32.add (local.get $m2) (i32.const 1)) (i32.const 2))))
    (local.set $tails (i32.add (local.get $dpCur) (i32.shl (i32.add (local.get $m2) (i32.const 1)) (i32.const 2))))
    (local.set $head (i32.add (local.get $tails) (i32.shl (i32.add (local.get $minNM) (i32.const 2)) (i32.const 2))))
    (local.set $nodeI (i32.add (local.get $head) (i32.shl (i32.add (local.get $minNM) (i32.const 2)) (i32.const 2))))
    (local.set $nodeJ (i32.add (local.get $nodeI) (i32.shl (local.get $arenaCap) (i32.const 2))))
    (local.set $nodePrev (i32.add (local.get $nodeJ) (i32.shl (local.get $arenaCap) (i32.const 2))))
    (local.set $pairs (i32.add (local.get $nodePrev) (i32.shl (local.get $arenaCap) (i32.const 2))))
    ;; Grow for occ + banded regions + tails/head + arena + pairs.
    (local.set $need (i32.add (local.get $pairs) (i32.shl (i32.add (local.get $minNM) (i32.const 1)) (i32.const 3))))
    (if (i32.ne (call $ensure (local.get $need)) (i32.const 0))
      (then (return (i32.const -2))))

    ;; cntBp[id]++ for bp.
    (local.set $i (i32.const 0))
    (block $cbpDone
      (loop $cbpLoop
        (br_if $cbpDone (i32.ge_u (local.get $i) (local.get $m2)))
        (local.set $id (i32.load (i32.add (local.get $bp) (i32.shl (local.get $i) (i32.const 2)))))
        (i32.store (i32.add (local.get $cntBp) (i32.shl (local.get $id) (i32.const 2)))
          (i32.add (i32.load (i32.add (local.get $cntBp) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $cbpLoop)))
    ;; occOff: prefix sums of cntBp; occOff[0] = 0.
    (i32.store (local.get $occOff) (i32.const 0))
    (local.set $i (i32.const 0))
    (block $psDone
      (loop $psLoop
        (br_if $psDone (i32.gt_u (local.get $i) (local.get $maxId)))
        (i32.store
          (i32.add (local.get $occOff) (i32.shl (i32.add (local.get $i) (i32.const 1)) (i32.const 2)))
          (i32.add
            (i32.load (i32.add (local.get $occOff) (i32.shl (local.get $i) (i32.const 2))))
            (i32.load (i32.add (local.get $cntBp) (i32.shl (local.get $i) (i32.const 2))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $psLoop)))
    ;; occCur = occOff (copy).
    (local.set $i (i32.const 0))
    (block $cpDone
      (loop $cpLoop
        (br_if $cpDone (i32.gt_u (local.get $i) (i32.add (local.get $maxId) (i32.const 1))))
        (i32.store (i32.add (local.get $occCur) (i32.shl (local.get $i) (i32.const 2)))
          (i32.load (i32.add (local.get $occOff) (i32.shl (local.get $i) (i32.const 2)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $cpLoop)))
    ;; Fill occ by scanning j from m2-1 down to 0: each id's list is descending.
    (local.set $j (i32.sub (local.get $m2) (i32.const 1)))
    (block $fillDone
      (loop $fillLoop
        (br_if $fillDone (i32.lt_s (local.get $j) (i32.const 0)))
        (local.set $id (i32.load (i32.add (local.get $bp) (i32.shl (local.get $j) (i32.const 2)))))
        (local.set $k (i32.load (i32.add (local.get $occCur) (i32.shl (local.get $id) (i32.const 2)))))
        (i32.store (i32.add (local.get $occ) (i32.shl (local.get $k) (i32.const 2))) (local.get $j))
        (i32.store (i32.add (local.get $occCur) (i32.shl (local.get $id) (i32.const 2)))
          (i32.add (local.get $k) (i32.const 1)))
        (local.set $j (i32.sub (local.get $j) (i32.const 1)))
        (br $fillLoop)))

    ;; --- Lower bound L_lb: LIS over unique-in-both + per-gap exact LCS ---
    ;; posB[id] = j for ids unique in bp (cntB==1), else -1.
    (local.set $i (i32.const 0))
    (block $pbzDone
      (loop $pbzLoop
        (br_if $pbzDone (i32.gt_u (local.get $i) (i32.add (local.get $maxId) (i32.const 1))))
        (i32.store (i32.add (local.get $posB) (i32.shl (local.get $i) (i32.const 2))) (i32.const -1))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $pbzLoop)))
    (local.set $j (i32.const 0))
    (block $pbfDone
      (loop $pbfLoop
        (br_if $pbfDone (i32.ge_u (local.get $j) (local.get $m2)))
        (local.set $id (i32.load (i32.add (local.get $bp) (i32.shl (local.get $j) (i32.const 2)))))
        (if (i32.eq (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 1))
          (then (i32.store (i32.add (local.get $posB) (i32.shl (local.get $id) (i32.const 2))) (local.get $j))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $pbfLoop)))
    ;; Anchors: unique-in-both lines, in A' order.
    (local.set $U (i32.const 0))
    (local.set $i (i32.const 0))
    (block $ancDone
      (loop $ancLoop
        (br_if $ancDone (i32.ge_u (local.get $i) (local.get $n2)))
        (local.set $id (i32.load (i32.add (local.get $ap) (i32.shl (local.get $i) (i32.const 2)))))
        (if (i32.eq (i32.load (i32.add (local.get $cntA) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 1))
          (then
            (local.set $j (i32.load (i32.add (local.get $posB) (i32.shl (local.get $id) (i32.const 2)))))
            (if (i32.ne (local.get $j) (i32.const -1))
              (then
                (i32.store (i32.add (local.get $anchorI) (i32.shl (local.get $U) (i32.const 2))) (local.get $i))
                (i32.store (i32.add (local.get $anchorJ) (i32.shl (local.get $U) (i32.const 2))) (local.get $j))
                (local.set $U (i32.add (local.get $U) (i32.const 1)))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $ancLoop)))
    ;; Patience LIS on anchor j (strictly increasing), 0-based tails.
    (local.set $lisLen (i32.const 0))
    (local.set $k2 (i32.const 0))
    (block $lisDone
      (loop $lisLoop
        (br_if $lisDone (i32.ge_u (local.get $k2) (local.get $U)))
        (local.set $j (i32.load (i32.add (local.get $anchorJ) (i32.shl (local.get $k2) (i32.const 2)))))
        (local.set $lo (i32.const 0))
        (local.set $hi (local.get $lisLen))
        (block $lbsDone
          (loop $lbsLoop
            (br_if $lbsDone (i32.ge_u (local.get $lo) (local.get $hi)))
            (local.set $mid (i32.shr_u (i32.add (local.get $lo) (local.get $hi)) (i32.const 1)))
            (if (i32.lt_s (i32.load (i32.add (local.get $lisTails) (i32.shl (local.get $mid) (i32.const 2)))) (local.get $j))
              (then (local.set $lo (i32.add (local.get $mid) (i32.const 1))))
              (else (local.set $hi (local.get $mid))))
            (br $lbsLoop)))
        (if (i32.gt_u (local.get $lo) (i32.const 0))
          (then (i32.store (i32.add (local.get $lisPrev) (i32.shl (local.get $k2) (i32.const 2)))
            (i32.load (i32.add (local.get $lisTailIdx) (i32.shl (i32.sub (local.get $lo) (i32.const 1)) (i32.const 2))))))
          (else (i32.store (i32.add (local.get $lisPrev) (i32.shl (local.get $k2) (i32.const 2))) (i32.const -1))))
        (i32.store (i32.add (local.get $lisTails) (i32.shl (local.get $lo) (i32.const 2))) (local.get $j))
        (i32.store (i32.add (local.get $lisTailIdx) (i32.shl (local.get $lo) (i32.const 2))) (local.get $k2))
        (if (i32.eq (local.get $lo) (local.get $lisLen))
          (then (local.set $lisLen (i32.add (local.get $lisLen) (i32.const 1)))))
        (local.set $k2 (i32.add (local.get $k2) (i32.const 1)))
        (br $lisLoop)))
    ;; L_lb = lisLen + per-gap exact LCS. Walk the LIS backward; each gap
    ;; (i1,j1)->(iNext,jNext) contributes its LCS length (two-row DP),
    ;; skipped (0) when ga*gb > 100000. The leading gap uses (-1,-1).
    (local.set $Llb (local.get $lisLen))
    (local.set $iNext (local.get $n2))
    (local.set $jNext (local.get $m2))
    (if (i32.gt_u (local.get $lisLen) (i32.const 0))
      (then (local.set $k2 (i32.load (i32.add (local.get $lisTailIdx) (i32.shl (i32.sub (local.get $lisLen) (i32.const 1)) (i32.const 2))))))
      (else (local.set $k2 (i32.const -1))))
    (block $gapDone
      (loop $gapLoop
        (br_if $gapDone (i32.eq (local.get $k2) (i32.const -1)))
        ;; gap from anchor k2 to (iNext, jNext)
        (local.set $i (i32.load (i32.add (local.get $anchorI) (i32.shl (local.get $k2) (i32.const 2)))))
        (local.set $j (i32.load (i32.add (local.get $anchorJ) (i32.shl (local.get $k2) (i32.const 2)))))
        (local.set $ga (i32.sub (i32.sub (local.get $iNext) (local.get $i)) (i32.const 1)))
        (local.set $gb (i32.sub (i32.sub (local.get $jNext) (local.get $j)) (i32.const 1)))
        (if (i32.and (i32.gt_s (local.get $ga) (i32.const 0)) (i32.gt_s (local.get $gb) (i32.const 0)))
          (then
            (if (i32.le_u (i32.mul (local.get $ga) (local.get $gb)) (i32.const 100000))
              (then
                ;; zero dpPrev[0..gb]
                (local.set $y (i32.const 0))
                (block $dpzDone
                  (loop $dpzLoop
                    (br_if $dpzDone (i32.gt_u (local.get $y) (local.get $gb)))
                    (i32.store (i32.add (local.get $dpPrev) (i32.shl (local.get $y) (i32.const 2))) (i32.const 0))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $dpzLoop)))
                (local.set $x (i32.const 1))
                (block $dpxDone
                  (loop $dpxLoop
                    (br_if $dpxDone (i32.gt_u (local.get $x) (local.get $ga)))
                    (i32.store (local.get $dpCur) (i32.const 0))
                    (local.set $y (i32.const 1))
                    (block $dpyDone
                      (loop $dpyLoop
                        (br_if $dpyDone (i32.gt_u (local.get $y) (local.get $gb)))
                        (if (i32.eq
                              (i32.load (i32.add (local.get $ap) (i32.shl (i32.add (local.get $i) (local.get $x)) (i32.const 2))))
                              (i32.load (i32.add (local.get $bp) (i32.shl (i32.add (local.get $j) (local.get $y)) (i32.const 2)))))
                          (then
                            (i32.store (i32.add (local.get $dpCur) (i32.shl (local.get $y) (i32.const 2)))
                              (i32.add (i32.load (i32.add (local.get $dpPrev) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))) (i32.const 1))))
                          (else
                            (local.set $t (i32.load (i32.add (local.get $dpPrev) (i32.shl (local.get $y) (i32.const 2)))))
                            (if (i32.lt_s (local.get $t) (i32.load (i32.add (local.get $dpCur) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))))
                              (then (local.set $t (i32.load (i32.add (local.get $dpCur) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))))))
                            (i32.store (i32.add (local.get $dpCur) (i32.shl (local.get $y) (i32.const 2))) (local.get $t))))
                        (local.set $y (i32.add (local.get $y) (i32.const 1)))
                        (br $dpyLoop)))
                    ;; swap dpPrev/dpCur
                    (local.set $t (local.get $dpPrev))
                    (local.set $dpPrev (local.get $dpCur))
                    (local.set $dpCur (local.get $t))
                    (local.set $x (i32.add (local.get $x) (i32.const 1)))
                    (br $dpxLoop)))
                (local.set $Llb (i32.add (local.get $Llb)
                  (i32.load (i32.add (local.get $dpPrev) (i32.shl (local.get $gb) (i32.const 2))))))))))
        (local.set $iNext (local.get $i))
        (local.set $jNext (local.get $j))
        (local.set $k2 (i32.load (i32.add (local.get $lisPrev) (i32.shl (local.get $k2) (i32.const 2)))))
        (br $gapLoop)))
    ;; Leading gap (-1,-1) -> (iNext, jNext): same DP with i=j=-1.
    (local.set $i (i32.const -1))
    (local.set $j (i32.const -1))
    (local.set $ga (local.get $iNext))
    (local.set $gb (local.get $jNext))
    (if (i32.and (i32.gt_s (local.get $ga) (i32.const 0)) (i32.gt_s (local.get $gb) (i32.const 0)))
      (then
        (if (i32.le_u (i32.mul (local.get $ga) (local.get $gb)) (i32.const 100000))
          (then
            (local.set $y (i32.const 0))
            (block $lpzDone
              (loop $lpzLoop
                (br_if $lpzDone (i32.gt_u (local.get $y) (local.get $gb)))
                (i32.store (i32.add (local.get $dpPrev) (i32.shl (local.get $y) (i32.const 2))) (i32.const 0))
                (local.set $y (i32.add (local.get $y) (i32.const 1)))
                (br $lpzLoop)))
            (local.set $x (i32.const 1))
            (block $lpxDone
              (loop $lpxLoop
                (br_if $lpxDone (i32.gt_u (local.get $x) (local.get $ga)))
                (i32.store (local.get $dpCur) (i32.const 0))
                (local.set $y (i32.const 1))
                (block $lpyDone
                  (loop $lpyLoop
                    (br_if $lpyDone (i32.gt_u (local.get $y) (local.get $gb)))
                    (if (i32.eq
                          (i32.load (i32.add (local.get $ap) (i32.shl (i32.sub (local.get $x) (i32.const 1)) (i32.const 2))))
                          (i32.load (i32.add (local.get $bp) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))))
                      (then
                        (i32.store (i32.add (local.get $dpCur) (i32.shl (local.get $y) (i32.const 2)))
                          (i32.add (i32.load (i32.add (local.get $dpPrev) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))) (i32.const 1))))
                      (else
                        (local.set $t (i32.load (i32.add (local.get $dpPrev) (i32.shl (local.get $y) (i32.const 2)))))
                        (if (i32.lt_s (local.get $t) (i32.load (i32.add (local.get $dpCur) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))))
                          (then (local.set $t (i32.load (i32.add (local.get $dpCur) (i32.shl (i32.sub (local.get $y) (i32.const 1)) (i32.const 2)))))))
                        (i32.store (i32.add (local.get $dpCur) (i32.shl (local.get $y) (i32.const 2))) (local.get $t))))
                    (local.set $y (i32.add (local.get $y) (i32.const 1)))
                    (br $lpyLoop)))
                (local.set $t (local.get $dpPrev))
                (local.set $dpPrev (local.get $dpCur))
                (local.set $dpCur (local.get $t))
                (local.set $x (i32.add (local.get $x) (i32.const 1)))
                (br $lpxLoop)))
            (local.set $Llb (i32.add (local.get $Llb)
              (i32.load (i32.add (local.get $dpPrev) (i32.shl (local.get $gb) (i32.const 2))))))))))
    (local.set $uUb (i32.sub (local.get $n2) (local.get $Llb)))
    (local.set $vUb (i32.sub (local.get $m2) (local.get $Llb)))
    (global.set $dbgUub (local.get $uUb))
    (global.set $dbgVub (local.get $vUb))
    (global.set $dbgLlb (local.get $Llb))

    ;; --- Masks for high-frequency ids (cntB > 4) ---
    (local.set $i (i32.const 0))
    (block $mizDone
      (loop $mizLoop
        (br_if $mizDone (i32.gt_u (local.get $i) (i32.add (local.get $maxId) (i32.const 1))))
        (i32.store (i32.add (local.get $maskIdx) (i32.shl (local.get $i) (i32.const 2))) (i32.const -1))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $mizLoop)))
    (local.set $slot (i32.const 0))
    (local.set $i (i32.const 0))
    (block $msaDone
      (loop $msaLoop
        (br_if $msaDone (i32.gt_u (local.get $i) (local.get $maxId)))
        (if (i32.and
              (i32.gt_u (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $i) (i32.const 2)))) (i32.const 128))
              (i32.gt_u (i32.load (i32.add (local.get $cntA) (i32.shl (local.get $i) (i32.const 2)))) (i32.const 0)))
          (then
            (i32.store (i32.add (local.get $maskIdx) (i32.shl (local.get $i) (i32.const 2))) (local.get $slot))
            (local.set $slot (i32.add (local.get $slot) (i32.const 1)))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $msaLoop)))
    ;; Zero the masks region (numHigh*W i64 words).
    (local.set $k (i32.const 0))
    (block $mzeroDone
      (loop $mzeroLoop
        (br_if $mzeroDone (i32.ge_u (local.get $k) (i32.mul (local.get $numHigh) (local.get $W))))
        (i64.store (i32.add (local.get $masks) (i32.shl (local.get $k) (i32.const 3))) (i64.const 0))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))
        (br $mzeroLoop)))
    ;; Fill masks: for each bp[j], OR the bit into its id's mask.
    (local.set $j (i32.const 0))
    (block $mfillDone
      (loop $mfillLoop
        (br_if $mfillDone (i32.ge_u (local.get $j) (local.get $m2)))
        (local.set $id (i32.load (i32.add (local.get $bp) (i32.shl (local.get $j) (i32.const 2)))))
        (local.set $slot (i32.load (i32.add (local.get $maskIdx) (i32.shl (local.get $id) (i32.const 2)))))
        (if (i32.ne (local.get $slot) (i32.const -1))
          (then
            (local.set $k (i32.add (i32.mul (local.get $slot) (local.get $W)) (i32.shr_u (local.get $j) (i32.const 6))))
            (i64.store (i32.add (local.get $masks) (i32.shl (local.get $k) (i32.const 3)))
              (i64.or
                (i64.load (i32.add (local.get $masks) (i32.shl (local.get $k) (i32.const 3))))
                (i64.shl (i64.const 1) (i64.extend_i32_u (i32.and (local.get $j) (i32.const 63))))))))
        (local.set $j (i32.add (local.get $j) (i32.const 1)))
        (br $mfillLoop)))
    ;; Zero S (W i64 words) and the Fenwick tree (W+2 i32 words).
    (local.set $w (i32.const 0))
    (block $szDone
      (loop $szLoop
        (br_if $szDone (i32.ge_u (local.get $w) (local.get $W)))
        (i64.store (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3))) (i64.const 0))
        (local.set $w (i32.add (local.get $w) (i32.const 1)))
        (br $szLoop)))
    (local.set $x (i32.const 0))
    (block $fzDone
      (loop $fzLoop
        (br_if $fzDone (i32.gt_u (local.get $x) (i32.add (local.get $W) (i32.const 1))))
        (i32.store (i32.add (local.get $fenwick) (i32.shl (local.get $x) (i32.const 2))) (i32.const 0))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $fzLoop)))

    ;; tails[0] = -1; head[*] = -1.
    (i32.store (local.get $tails) (i32.const -1))
    (local.set $i (i32.const 0))
    (block $hDone
      (loop $hLoop
        (br_if $hDone (i32.gt_u (local.get $i) (i32.add (local.get $minNM) (i32.const 1))))
        (i32.store (i32.add (local.get $head) (i32.shl (local.get $i) (i32.const 2))) (i32.const -1))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $hLoop)))
    ;; --- Banded Hybrid Bitset Theorem-L ---
    (local.set $nodes (i32.const 0))
    (local.set $i (i32.const 0))
    (block $rowsDone
      (loop $rowsLoop
        (br_if $rowsDone (i32.ge_u (local.get $i) (local.get $n2)))
        (local.set $id (i32.load (i32.add (local.get $ap) (i32.shl (local.get $i) (i32.const 2)))))
        ;; Band for this row: J in [I-uUb, I+vUb], clamped to [0, m2-1].
        (local.set $jLo (i32.sub (local.get $i) (local.get $uUb)))
        (if (i32.lt_s (local.get $jLo) (i32.const 0)) (then (local.set $jLo (i32.const 0))))
        (local.set $jHi (i32.add (local.get $i) (local.get $vUb)))
        (if (i32.gt_s (local.get $jHi) (i32.sub (local.get $m2) (i32.const 1)))
          (then (local.set $jHi (i32.sub (local.get $m2) (i32.const 1)))))
        (if (i32.le_s (local.get $jLo) (local.get $jHi))
          (then
            (if (i32.le_u (i32.load (i32.add (local.get $cntB) (i32.shl (local.get $id) (i32.const 2)))) (i32.const 128))
              (then
                ;; ---- Path 1: low-frequency rows, direct bitset ops ----
                (local.set $j (i32.load (i32.add (local.get $occOff) (i32.shl (local.get $id) (i32.const 2)))))
                (block $jsDone
                  (loop $jsLoop
                    (br_if $jsDone (i32.ge_u (local.get $j)
                      (i32.load (i32.add (local.get $occOff) (i32.shl (i32.add (local.get $id) (i32.const 1)) (i32.const 2))))))
                    (local.set $k (i32.load (i32.add (local.get $occ) (i32.shl (local.get $j) (i32.const 2)))))
                    (if (i32.gt_s (local.get $k) (local.get $jHi))
                      (then (local.set $j (i32.add (local.get $j) (i32.const 1))) (br $jsLoop)))
                    (if (i32.lt_s (local.get $k) (local.get $jLo))
                      (then (br $jsDone)))
                    (local.set $w (i32.shr_u (local.get $k) (i32.const 6)))
                    (local.set $bit (i32.and (local.get $k) (i32.const 63)))
                    (local.set $mm (i64.shl (i64.const 1) (i64.extend_i32_u (local.get $bit))))
                    (if (i64.ne (i64.and (i64.load (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))) (local.get $mm)) (i64.const 0))
                      (then (local.set $j (i32.add (local.get $j) (i32.const 1))) (br $jsLoop)))
                    (global.set $dbgP1 (i32.add (global.get $dbgP1) (i32.const 1)))
                    (local.set $r (i32.add
                      (i32.add (call $fSum (local.get $fenwick) (local.get $w))
                        (i32.wrap_i64 (i64.popcnt (i64.and (i64.load (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))) (i64.sub (local.get $mm) (i64.const 1))))))
                      (i32.const 1)))
                    (i64.store (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))
                      (i64.or (i64.load (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))) (local.get $mm)))
                    (local.set $s (i64.load (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))))
                    ;; hiBits = S[w] & ~((1<<(bit+1))-1); bit==63 has no higher bits.
                    (if (i32.eq (local.get $bit) (i32.const 63))
                      (then (local.set $added (i64.const 0)))
                      (else (local.set $added (i64.and (local.get $s)
                        (i64.xor (i64.sub (i64.shl (i64.const 1) (i64.extend_i32_u (i32.add (local.get $bit) (i32.const 1)))) (i64.const 1)) (i64.const -1))))))
                    (if (i64.ne (local.get $added) (i64.const 0))
                      (then
                        (i64.store (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))
                          (i64.xor (local.get $s) (i64.and (local.get $added) (i64.sub (i64.const 0) (local.get $added))))))
                      (else
                        (local.set $x (i32.add (local.get $w) (i32.const 1)))
                        (block $scanDone
                          (loop $scanLoop
                            (br_if $scanDone (i32.ge_u (local.get $x) (local.get $W)))
                            (br_if $scanDone (i64.ne (i64.load (i32.add (local.get $S) (i32.shl (local.get $x) (i32.const 3)))) (i64.const 0)))
                            (local.set $x (i32.add (local.get $x) (i32.const 1)))
                            (br $scanLoop)))
                        (if (i32.ge_u (local.get $x) (local.get $W))
                          (then (call $fAdd (local.get $fenwick) (local.get $W) (local.get $w) (i32.const 1)))
                          (else
                            (local.set $s (i64.load (i32.add (local.get $S) (i32.shl (local.get $x) (i32.const 3)))))
                            (i64.store (i32.add (local.get $S) (i32.shl (local.get $x) (i32.const 3)))
                              (i64.xor (local.get $s) (i64.and (local.get $s) (i64.sub (i64.const 0) (local.get $s)))))
                            (call $fAdd (local.get $fenwick) (local.get $W) (local.get $w) (i32.const 1))
                            (call $fAdd (local.get $fenwick) (local.get $W) (local.get $x) (i32.const -1))))))
                    ;; Record node: same row keeps the smallest j (overwrite).
                    (if (i32.and
                          (i32.ne (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))) (i32.const -1))
                          (i32.eq (i32.load (i32.add (local.get $nodeI)
                            (i32.shl (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))) (i32.const 2)))) (local.get $i)))
                      (then
                        (i32.store (i32.add (local.get $nodeJ)
                          (i32.shl (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))) (i32.const 2))) (local.get $k)))
                      (else
                        (if (i32.ge_u (local.get $nodes) (local.get $arenaCap))
                          (then (return (i32.const -5))))
                        (i32.store (i32.add (local.get $nodeI) (i32.shl (local.get $nodes) (i32.const 2))) (local.get $i))
                        (i32.store (i32.add (local.get $nodeJ) (i32.shl (local.get $nodes) (i32.const 2))) (local.get $k))
                        (i32.store (i32.add (local.get $nodePrev) (i32.shl (local.get $nodes) (i32.const 2)))
                          (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))))
                        (i32.store (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2))) (local.get $nodes))
                        (local.set $nodes (i32.add (local.get $nodes) (i32.const 1)))))
                    (local.set $j (i32.add (local.get $j) (i32.const 1)))
                    (br $jsLoop)))
              )
              (else
                ;; ---- Path 2: high-frequency rows, banded CIP ----
                (local.set $slot (i32.load (i32.add (local.get $maskIdx) (i32.shl (local.get $id) (i32.const 2)))))
                (local.set $wLo (i32.shr_u (local.get $jLo) (i32.const 6)))
                (local.set $wHi (i32.shr_u (local.get $jHi) (i32.const 6)))
                (if (i32.eqz (local.get $wLo))
                  (then (local.set $carry (i64.const 1)) (local.set $borrow (i64.const 0)))
                  (else
                    (local.set $carry (i64.and (i64.shr_u (i64.load (i32.add (local.get $S) (i32.shl (i32.sub (local.get $wLo) (i32.const 1)) (i32.const 3)))) (i64.const 63)) (i64.const 1)))
                    (local.set $borrow (i64.xor (i64.const 1) (local.get $carry)))))
                (local.set $basePop (call $fSum (local.get $fenwick) (local.get $wLo)))
                (local.set $w (local.get $wLo))
                (block $cipDone
                  (loop $cipLoop
                    (br_if $cipDone (i32.gt_u (local.get $w) (local.get $wHi)))
                    (global.set $dbgCipW (i32.add (global.get $dbgCipW) (i32.const 1)))
                    (local.set $mm (i64.load (i32.add (local.get $masks)
                      (i32.shl (i32.add (i32.mul (local.get $slot) (local.get $W)) (local.get $w)) (i32.const 3)))))
                    (if (i32.eq (local.get $w) (local.get $wLo))
                      (then (local.set $mm (i64.and (local.get $mm)
                        (i64.shl (i64.const -1) (i64.extend_i32_u (i32.and (local.get $jLo) (i32.const 63))))))))
                    (if (i32.eq (local.get $w) (local.get $wHi))
                      (then
                        (if (i32.ne (i32.and (local.get $jHi) (i32.const 63)) (i32.const 63))
                          (then (local.set $mm (i64.and (local.get $mm)
                            (i64.sub (i64.shl (i64.const 1) (i64.extend_i32_u (i32.add (i32.and (local.get $jHi) (i32.const 63)) (i32.const 1)))) (i64.const 1))))))))
                    (local.set $s (i64.load (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3)))))
                    (local.set $uu (i64.or (local.get $s) (local.get $mm)))
                    (local.set $shifted (i64.or (i64.shl (local.get $s) (i64.const 1)) (local.get $carry)))
                    (local.set $borrowOut (i64.extend_i32_u (i64.lt_u (local.get $uu) (local.get $shifted))))
                    (local.set $sub (i64.sub (local.get $uu) (local.get $shifted)))
                    (if (i64.lt_u (local.get $sub) (local.get $borrow))
                      (then (local.set $borrowOut (i64.const 1))))
                    (local.set $sub (i64.sub (local.get $sub) (local.get $borrow)))
                    (local.set $sNew (i64.and (local.get $uu) (i64.xor (local.get $sub) (i64.const -1))))
                    (local.set $carryOut (i64.and (i64.shr_u (local.get $s) (i64.const 63)) (i64.const 1)))
                    (local.set $added (i64.and (local.get $sNew) (i64.xor (local.get $s) (i64.const -1))))
                    (if (i64.ne (local.get $added) (i64.const 0))
                      (then
                        (block $bitsDone
                          (loop $bitsLoop
                            (br_if $bitsDone (i64.eqz (local.get $added)))
                            (local.set $lsb (i64.and (local.get $added) (i64.sub (i64.const 0) (local.get $added))))
                            (local.set $b (i32.wrap_i64 (i64.ctz (local.get $lsb))))
                            (local.set $j (i32.add (i32.shl (local.get $w) (i32.const 6)) (local.get $b)))
                            (local.set $r (i32.add
                              (i32.add (local.get $basePop)
                                (i32.wrap_i64 (i64.popcnt (i64.and (local.get $s)
                                  (i64.sub (i64.shl (i64.const 1) (i64.extend_i32_u (local.get $b))) (i64.const 1))))))
                              (i32.const 1)))
                            (if (i32.and
                                  (i32.ne (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))) (i32.const -1))
                                  (i32.eq (i32.load (i32.add (local.get $nodeI)
                                    (i32.shl (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))) (i32.const 2)))) (local.get $i)))
                              (then (nop))
                              (else
                                (if (i32.ge_u (local.get $nodes) (local.get $arenaCap))
                                  (then (return (i32.const -5))))
                                (i32.store (i32.add (local.get $nodeI) (i32.shl (local.get $nodes) (i32.const 2))) (local.get $i))
                                (i32.store (i32.add (local.get $nodeJ) (i32.shl (local.get $nodes) (i32.const 2))) (local.get $j))
                                (i32.store (i32.add (local.get $nodePrev) (i32.shl (local.get $nodes) (i32.const 2)))
                                  (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))))
                                (i32.store (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2))) (local.get $nodes))
                                (local.set $nodes (i32.add (local.get $nodes) (i32.const 1)))))
                            (local.set $added (i64.xor (local.get $added) (local.get $lsb)))
                            (br $bitsLoop)))))
                    (local.set $delta (i32.sub
                      (i32.wrap_i64 (i64.popcnt (local.get $sNew)))
                      (i32.wrap_i64 (i64.popcnt (local.get $s)))))
                    (i32.store (i32.add (local.get $deltaArr) (i32.shl (local.get $w) (i32.const 2))) (local.get $delta))
                    (i64.store (i32.add (local.get $S) (i32.shl (local.get $w) (i32.const 3))) (local.get $sNew))
                    (local.set $basePop (i32.add (local.get $basePop) (i32.wrap_i64 (i64.popcnt (local.get $s)))))
                    (local.set $carry (local.get $carryOut))
                    (local.set $borrow (local.get $borrowOut))
                    (local.set $w (i32.add (local.get $w) (i32.const 1)))
                    (br $cipLoop)))
                ;; No band-exit needed: no S bit exists above wHi. Every
                ;; frontier bit is created inside a row band, and band tops
                ;; only rise with i, so all words above wHi are zero; the
                ;; M=0 CIP leaves a zero word zero in every (carry,borrow)
                ;; state and its Fenwick delta is 0. (Measured: the exit loop
                ;; processed ~330 words/row and changed none of them.)
                (local.set $exitEnd (local.get $wHi))
                ;; Apply deferred Fenwick updates for words [wLo..exitEnd].
                (local.set $w (local.get $wLo))
                (block $applyDone
                  (loop $applyLoop
                    (br_if $applyDone (i32.gt_u (local.get $w) (local.get $exitEnd)))
                    (local.set $delta (i32.load (i32.add (local.get $deltaArr) (i32.shl (local.get $w) (i32.const 2)))))
                    (if (i32.ne (local.get $delta) (i32.const 0))
                      (then (call $fAdd (local.get $fenwick) (local.get $W) (local.get $w) (local.get $delta))))
                    (local.set $w (i32.add (local.get $w) (i32.const 1)))
                    (br $applyLoop)))
              ))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $rowsLoop)))
    ;; L = popcount(S) = number of ranks.
    (local.set $L (call $fSum (local.get $fenwick) (local.get $W)))

    ;; --- Min-i backtracking: pairs into $pairs (descending r, then reverse) ---
    (local.set $jBound (local.get $m2))
    (local.set $r (local.get $L))
    (local.set $k (i32.const 0)) ;; pair count written
    (block $btDone
      (loop $btLoop
        (br_if $btDone (i32.eqz (local.get $r)))
        (local.set $cur (i32.load (i32.add (local.get $head) (i32.shl (local.get $r) (i32.const 2)))))
        (local.set $best (i32.const -1))
        (block $walkDone
          (loop $walkLoop
            (br_if $walkDone (i32.eq (local.get $cur) (i32.const -1)))
            (br_if $walkDone (i32.ge_s
              (i32.load (i32.add (local.get $nodeJ) (i32.shl (local.get $cur) (i32.const 2))))
              (local.get $jBound)))
            (local.set $best (local.get $cur))
            (local.set $cur (i32.load (i32.add (local.get $nodePrev) (i32.shl (local.get $cur) (i32.const 2)))))
            (br $walkLoop)))
        (if (i32.eq (local.get $best) (i32.const -1))
          (then (return (i32.const -5)))) ;; should not happen; treat as fatal
        (i32.store (i32.add (local.get $pairs) (i32.shl (local.get $k) (i32.const 3)))
          (i32.load (i32.add (local.get $origA)
            (i32.shl (i32.load (i32.add (local.get $nodeI) (i32.shl (local.get $best) (i32.const 2)))) (i32.const 2)))))
        (i32.store (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $k) (i32.const 3)) (i32.const 4)))
          (i32.load (i32.add (local.get $origB)
            (i32.shl (i32.load (i32.add (local.get $nodeJ) (i32.shl (local.get $best) (i32.const 2)))) (i32.const 2)))))
        (local.set $jBound (i32.load (i32.add (local.get $nodeJ) (i32.shl (local.get $best) (i32.const 2)))))
        (local.set $k (i32.add (local.get $k) (i32.const 1)))
        (local.set $r (i32.sub (local.get $r) (i32.const 1)))
        (br $btLoop)))
    ;; $pairs[0..k) holds (origA, origB) in DESCENDING rank order; reverse in place.
    (local.set $i (i32.const 0))
    (block $revDone
      (loop $revLoop
        (br_if $revDone (i32.ge_u (local.get $i) (i32.div_u (local.get $k) (i32.const 2))))
        (local.set $j (i32.sub (i32.sub (local.get $k) (i32.const 1)) (local.get $i)))
        ;; swap pair i and pair j (two i32s each)
        (local.set $id (i32.load (i32.add (local.get $pairs) (i32.shl (local.get $i) (i32.const 3)))))
        (local.set $mid (i32.load (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $i) (i32.const 3)) (i32.const 4)))))
        (i32.store (i32.add (local.get $pairs) (i32.shl (local.get $i) (i32.const 3)))
          (i32.load (i32.add (local.get $pairs) (i32.shl (local.get $j) (i32.const 3)))))
        (i32.store (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $i) (i32.const 3)) (i32.const 4)))
          (i32.load (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $j) (i32.const 3)) (i32.const 4)))))
        (i32.store (i32.add (local.get $pairs) (i32.shl (local.get $j) (i32.const 3))) (local.get $id))
        (i32.store (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $j) (i32.const 3)) (i32.const 4))) (local.get $mid))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $revLoop)))

    ;; --- Pairs -> merged runs, written REVERSED into outPtr ---
    ;; Walk pairs in ascending order, building chronological runs in a small
    ;; stack in the pairs area is awkward; instead emit runs directly into a
    ;; temporary buffer: reuse $pairs as run storage is unsafe (pairs still
    ;; needed). Use the out region itself, writing runs FORWARD into a temp
    ;; area right after the out region? The out region has outPairs*8 bytes;
    ;; chronological runs are at most 2*(n+m)+1 <= outPairs, so write them
    ;; forward into outPtr, then reverse the (kind,count) pairs in place.
    (local.set $runCount (i32.const 0))
    (local.set $oi (i32.const 0))
    (local.set $ni (i32.const 0))
    (local.set $i (i32.const 0))
    (block $prDone
      (loop $prLoop
        (br_if $prDone (i32.ge_u (local.get $i) (local.get $k)))
        (local.set $id (i32.load (i32.add (local.get $pairs) (i32.shl (local.get $i) (i32.const 3))))) ;; origA
        (local.set $mid (i32.load (i32.add (local.get $pairs) (i32.add (i32.shl (local.get $i) (i32.const 3)) (i32.const 4))))) ;; origB
        ;; DELETE gap in a
        (if (i32.gt_u (local.get $id) (local.get $oi))
          (then
            (if (i32.ge_u (local.get $runCount) (local.get $outPairs)) (then (return (i32.const -4))))
            ;; merge with previous run if also DELETE
            (if (i32.and (i32.gt_u (local.get $runCount) (i32.const 0))
                    (i32.eq (i32.load (i32.add (local.get $outPtr)
                      (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)))) (i32.const 1)))
              (then
                (i32.store (i32.add (local.get $outPtr)
                  (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4)))
                  (i32.add (i32.load (i32.add (local.get $outPtr)
                    (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4))))
                    (i32.sub (local.get $id) (local.get $oi)))))
              (else
                (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 1))
                (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4)))
                  (i32.sub (local.get $id) (local.get $oi)))
                (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))))
        ;; INSERT gap in b
        (if (i32.gt_u (local.get $mid) (local.get $ni))
          (then
            (if (i32.ge_u (local.get $runCount) (local.get $outPairs)) (then (return (i32.const -4))))
            (if (i32.and (i32.gt_u (local.get $runCount) (i32.const 0))
                    (i32.eq (i32.load (i32.add (local.get $outPtr)
                      (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)))) (i32.const 2)))
              (then
                (i32.store (i32.add (local.get $outPtr)
                  (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4)))
                  (i32.add (i32.load (i32.add (local.get $outPtr)
                    (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4))))
                    (i32.sub (local.get $mid) (local.get $ni)))))
              (else
                (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 2))
                (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4)))
                  (i32.sub (local.get $mid) (local.get $ni)))
                (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))))
        ;; KEEP 1
        (if (i32.ge_u (local.get $runCount) (local.get $outPairs)) (then (return (i32.const -4))))
        (if (i32.and (i32.gt_u (local.get $runCount) (i32.const 0))
                (i32.eq (i32.load (i32.add (local.get $outPtr)
                  (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)))) (i32.const 0)))
          (then
            (i32.store (i32.add (local.get $outPtr)
              (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4)))
              (i32.add (i32.load (i32.add (local.get $outPtr)
                (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4))))
                (i32.const 1))))
          (else
            (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 0))
            (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4)))
              (i32.const 1))
            (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))
        (local.set $oi (i32.add (local.get $id) (i32.const 1)))
        (local.set $ni (i32.add (local.get $mid) (i32.const 1)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $prLoop)))
    ;; Tail gaps.
    (if (i32.gt_u (local.get $n) (local.get $oi))
      (then
        (if (i32.ge_u (local.get $runCount) (local.get $outPairs)) (then (return (i32.const -4))))
        (if (i32.and (i32.gt_u (local.get $runCount) (i32.const 0))
                (i32.eq (i32.load (i32.add (local.get $outPtr)
                  (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)))) (i32.const 1)))
          (then
            (i32.store (i32.add (local.get $outPtr)
              (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4)))
              (i32.add (i32.load (i32.add (local.get $outPtr)
                (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4))))
                (i32.sub (local.get $n) (local.get $oi)))))
          (else
            (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 1))
            (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4)))
              (i32.sub (local.get $n) (local.get $oi)))
            (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))))
    (if (i32.gt_u (local.get $m) (local.get $ni))
      (then
        (if (i32.ge_u (local.get $runCount) (local.get $outPairs)) (then (return (i32.const -4))))
        (if (i32.and (i32.gt_u (local.get $runCount) (i32.const 0))
                (i32.eq (i32.load (i32.add (local.get $outPtr)
                  (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)))) (i32.const 2)))
          (then
            (i32.store (i32.add (local.get $outPtr)
              (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4)))
              (i32.add (i32.load (i32.add (local.get $outPtr)
                (i32.add (i32.shl (i32.sub (local.get $runCount) (i32.const 1)) (i32.const 3)) (i32.const 4))))
                (i32.sub (local.get $m) (local.get $ni)))))
          (else
            (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $runCount) (i32.const 3))) (i32.const 2))
            (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $runCount) (i32.const 3)) (i32.const 4)))
              (i32.sub (local.get $m) (local.get $ni)))
            (local.set $runCount (i32.add (local.get $runCount) (i32.const 1)))))))
    ;; Reverse the runs in place so the caller (which reverses again) gets
    ;; chronological order — same convention as myers.wat.
    (local.set $i (i32.const 0))
    (block $rrDone
      (loop $rrLoop
        (br_if $rrDone (i32.ge_u (local.get $i) (i32.div_u (local.get $runCount) (i32.const 2))))
        (local.set $j (i32.sub (i32.sub (local.get $runCount) (i32.const 1)) (local.get $i)))
        (local.set $id (i32.load (i32.add (local.get $outPtr) (i32.shl (local.get $i) (i32.const 3)))))
        (local.set $mid (i32.load (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $i) (i32.const 3)) (i32.const 4)))))
        (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $i) (i32.const 3)))
          (i32.load (i32.add (local.get $outPtr) (i32.shl (local.get $j) (i32.const 3)))))
        (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $i) (i32.const 3)) (i32.const 4)))
          (i32.load (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $j) (i32.const 3)) (i32.const 4)))))
        (i32.store (i32.add (local.get $outPtr) (i32.shl (local.get $j) (i32.const 3))) (local.get $id))
        (i32.store (i32.add (local.get $outPtr) (i32.add (i32.shl (local.get $j) (i32.const 3)) (i32.const 4))) (local.get $mid))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $rrLoop)))
    (return (local.get $runCount)))
)
