;; Myers greedy search + backtrack, exact makefun-diff tie-breaking.
;; solve(aPtr, bPtr, n, m, outPtr, tracePtr) -> run count (reversed runs), or negative on error.
;;   aPtr/bPtr: Int32Array line ids in memory. outPtr: runs written as (kind i32, count i32)
;;   pairs, KEEP=0 DELETE=1 INSERT=2, in REVERSE order. tracePtr: V trace region (grown as needed).
;;   Returns: run count >= 0, -2 memory grow failed, -3 search ended without reaching both ends.
(module
  (memory (export "memory") 16 16384)
  (func (export "solve")
    (param $a i32) (param $b i32) (param $n i32) (param $m i32) (param $out i32) (param $trace i32)
    (result i32)
    (local $x i32) (local $d i32) (local $j i32) (local $k i32)
    (local $rem i32) (local $add i32) (local $canR i32) (local $canA i32)
    (local $byDel i32) (local $byIns i32) (local $nx i32)
    (local $rowOff i32) (local $prevOff i32)
    (local $winD i32) (local $winJ i32) (local $winOff i32)
    (local $cx i32) (local $isDel i32) (local $pre i32) (local $snake i32)
    (local $rc i32) (local $need i32) (local $pages i32) (local $tmp i32)

    ;; ---- initial snake from (oldPos -1, k 0)
    (local.set $x (i32.const 0))
    (block $sn0
      (loop $s0
        (br_if $sn0 (i32.ge_s (local.get $x) (local.get $n)))
        (br_if $sn0 (i32.ge_s (local.get $x) (local.get $m)))
        (br_if $sn0 (i32.ne
          (i32.load (i32.add (local.get $a) (i32.shl (local.get $x) (i32.const 2))))
          (i32.load (i32.add (local.get $b) (i32.shl (local.get $x) (i32.const 2))))))
        (local.set $x (i32.add (local.get $x) (i32.const 1)))
        (br $s0)
      )
    )
    ;; trace[0] = x
    (i32.store (local.get $trace) (local.get $x))
    ;; identical (or both empty): one keep run, or none
    (if (i32.and (i32.ge_s (local.get $x) (local.get $n)) (i32.ge_s (local.get $x) (local.get $m)))
      (then
        (if (i32.gt_s (local.get $x) (i32.const 0))
          (then
            (i32.store (local.get $out) (i32.const 0))
            (i32.store (i32.add (local.get $out) (i32.const 4)) (local.get $x))
            (return (i32.const 1))
          )
        )
        (return (i32.const 0))
      )
    )
    (local.set $winD (i32.const -1))
    (local.set $winJ (i32.const -1))
    (local.set $rowOff (i32.const 0))
    (local.set $d (i32.const 1))
    (block $done
      (loop $dloop
        (br_if $done (i32.gt_s (local.get $d) (i32.add (local.get $n) (local.get $m))))
        ;; prevOff = off[d-1] = rowOff; rowOff = off[d] = prevOff + d
        (local.set $prevOff (local.get $rowOff))
        (local.set $rowOff (i32.add (local.get $rowOff) (local.get $d)))
        ;; ensure memory covers trace + 4*(rowOff + d + 1) bytes
        (local.set $need (i32.add (local.get $trace)
          (i32.shl (i32.add (local.get $rowOff) (i32.add (local.get $d) (i32.const 1))) (i32.const 2))))
        (local.set $pages (i32.div_u (i32.add (local.get $need) (i32.const 65535)) (i32.const 65536)))
        (if (i32.gt_u (local.get $pages) (memory.size))
          (then
            (local.set $tmp (memory.grow (i32.sub (local.get $pages) (memory.size))))
            (if (i32.eq (local.get $tmp) (i32.const -1)) (then (return (i32.const -2))))
          )
        )
        (local.set $j (i32.const 0))
        (block $jdone
          (loop $jloop
            (br_if $jdone (i32.gt_s (local.get $j) (local.get $d)))
            (local.set $k (i32.sub (i32.shl (local.get $j) (i32.const 1)) (local.get $d)))
            (local.set $rem (i32.const -1))
            (if (i32.ge_s (local.get $j) (i32.const 1))
              (then (local.set $rem (i32.load (i32.add (local.get $trace)
                (i32.shl (i32.add (local.get $prevOff) (i32.sub (local.get $j) (i32.const 1))) (i32.const 2)))))))
            (local.set $add (i32.const -1))
            (if (i32.le_s (local.get $j) (i32.sub (local.get $d) (i32.const 1)))
              (then (local.set $add (i32.load (i32.add (local.get $trace)
                (i32.shl (i32.add (local.get $prevOff) (local.get $j)) (i32.const 2)))))))
            (local.set $canR (i32.and
              (i32.ne (local.get $rem) (i32.const -1))
              (i32.lt_s (local.get $rem) (local.get $n))))
            (local.set $canA (i32.and
              (i32.ne (local.get $add) (i32.const -1))
              (i32.lt_s (i32.sub (i32.sub (local.get $add) (local.get $k)) (i32.const 1)) (local.get $m))))
            (if (i32.or (local.get $canR) (local.get $canA))
              (then
                (local.set $byDel (select (local.get $rem) (i32.const -2) (local.get $canR)))
                (local.set $byIns (select (i32.sub (local.get $add) (i32.const 1)) (i32.const -2) (local.get $canA)))
                (local.set $nx (select
                  (i32.add (local.get $rem) (i32.const 1))
                  (local.get $add)
                  (i32.ge_s (local.get $byDel) (local.get $byIns))))
                (block $snk
                  (loop $sl
                    (br_if $snk (i32.ge_s (local.get $nx) (local.get $n)))
                    (br_if $snk (i32.ge_s (i32.sub (local.get $nx) (local.get $k)) (local.get $m)))
                    (br_if $snk (i32.ne
                      (i32.load (i32.add (local.get $a) (i32.shl (local.get $nx) (i32.const 2))))
                      (i32.load (i32.add (local.get $b) (i32.shl (i32.sub (local.get $nx) (local.get $k)) (i32.const 2))))))
                    (local.set $nx (i32.add (local.get $nx) (i32.const 1)))
                    (br $sl)
                  )
                )
                (i32.store (i32.add (local.get $trace)
                  (i32.shl (i32.add (local.get $rowOff) (local.get $j)) (i32.const 2))) (local.get $nx))
                (if (i32.and
                    (i32.ge_s (local.get $nx) (local.get $n))
                    (i32.ge_s (i32.sub (local.get $nx) (local.get $k)) (local.get $m)))
                  (then
                    (local.set $winD (local.get $d))
                    (local.set $winJ (local.get $j))
                    (local.set $winOff (local.get $rowOff))
                    (br $done)
                  )
                )
              )
              (else
                (i32.store (i32.add (local.get $trace)
                  (i32.shl (i32.add (local.get $rowOff) (local.get $j)) (i32.const 2))) (i32.const -1))
              )
            )
            (local.set $j (i32.add (local.get $j) (i32.const 1)))
            (br $jloop)
          )
        )
        (local.set $d (i32.add (local.get $d) (i32.const 1)))
        (br $dloop)
      )
    )
    (if (i32.eq (local.get $winD) (i32.const -1)) (then (return (i32.const -3))))
    ;; ---- backtrack the winning path, emitting runs in reverse into out
    (local.set $rc (i32.const 0))
    (local.set $d (local.get $winD))
    (local.set $j (local.get $winJ))
    (local.set $rowOff (local.get $winOff))
    (local.set $cx (i32.load (i32.add (local.get $trace)
      (i32.shl (i32.add (local.get $rowOff) (local.get $j)) (i32.const 2)))))
    (block $bdone
      (loop $bloop
        (br_if $bdone (i32.le_s (local.get $d) (i32.const 0)))
        ;; prevOff = off[d-1] = rowOff - d
        (local.set $prevOff (i32.sub (local.get $rowOff) (local.get $d)))
        (local.set $rem (i32.const -1))
        (if (i32.ge_s (local.get $j) (i32.const 1))
          (then (local.set $rem (i32.load (i32.add (local.get $trace)
            (i32.shl (i32.add (local.get $prevOff) (i32.sub (local.get $j) (i32.const 1))) (i32.const 2)))))))
        (local.set $add (i32.const -1))
        (if (i32.le_s (local.get $j) (i32.sub (local.get $d) (i32.const 1)))
          (then (local.set $add (i32.load (i32.add (local.get $trace)
            (i32.shl (i32.add (local.get $prevOff) (local.get $j)) (i32.const 2)))))))
        (local.set $k (i32.sub (i32.shl (local.get $j) (i32.const 1)) (local.get $d)))
        (local.set $canR (i32.and
          (i32.ne (local.get $rem) (i32.const -1))
          (i32.lt_s (local.get $rem) (local.get $n))))
        (local.set $canA (i32.and
          (i32.ne (local.get $add) (i32.const -1))
          (i32.lt_s (i32.sub (i32.sub (local.get $add) (local.get $k)) (i32.const 1)) (local.get $m))))
        (local.set $byDel (select (local.get $rem) (i32.const -2) (local.get $canR)))
        (local.set $byIns (select (i32.sub (local.get $add) (i32.const 1)) (i32.const -2) (local.get $canA)))
        (local.set $isDel (i32.ge_s (local.get $byDel) (local.get $byIns)))
        (local.set $pre (select (i32.add (local.get $rem) (i32.const 1)) (local.get $add) (local.get $isDel)))
        (local.set $snake (i32.sub (local.get $cx) (local.get $pre)))
        (if (i32.gt_s (local.get $snake) (i32.const 0))
          (then
            (i32.store (i32.add (local.get $out) (i32.shl (local.get $rc) (i32.const 3))) (i32.const 0))
            (i32.store (i32.add (local.get $out) (i32.add (i32.shl (local.get $rc) (i32.const 3)) (i32.const 4))) (local.get $snake))
            (local.set $rc (i32.add (local.get $rc) (i32.const 1)))
          )
        )
        (i32.store (i32.add (local.get $out) (i32.shl (local.get $rc) (i32.const 3)))
          (select (i32.const 1) (i32.const 2) (local.get $isDel)))
        (i32.store (i32.add (local.get $out) (i32.add (i32.shl (local.get $rc) (i32.const 3)) (i32.const 4))) (i32.const 1))
        (local.set $rc (i32.add (local.get $rc) (i32.const 1)))
        (if (local.get $isDel)
          (then
            (local.set $j (i32.sub (local.get $j) (i32.const 1)))
            (local.set $cx (local.get $rem))
          )
          (else (local.set $cx (local.get $add)))
        )
        (local.set $rowOff (local.get $prevOff))
        (local.set $d (i32.sub (local.get $d) (i32.const 1)))
        (br $bloop)
      )
    )
    (if (i32.gt_s (local.get $cx) (i32.const 0))
      (then
        (i32.store (i32.add (local.get $out) (i32.shl (local.get $rc) (i32.const 3))) (i32.const 0))
        (i32.store (i32.add (local.get $out) (i32.add (i32.shl (local.get $rc) (i32.const 3)) (i32.const 4))) (local.get $cx))
        (local.set $rc (i32.add (local.get $rc) (i32.const 1)))
      )
    )
    (local.get $rc)
  )
)
