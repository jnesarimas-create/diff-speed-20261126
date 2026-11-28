// Hot path for the diff-speed entry (CommonJS).
//
// The fused Zig module's processAll parses the input JSON, diffs every case
// and writes answers.json in-module (no JSON.parse/stringify, no
// TextEncoder/TextDecoder in the hot path). The module ships as the raw
// diff.wasm next to this file (no Base64), and the input is read straight
// into WASM memory with fs.readSync (no JS Buffer copy of the 8.5 MB input).
//
// Memory layout (tight, pre-sized, zero memory.grow on the practice set):
//   [__heap_base, INPUT_OFF)  bump heap for prepare/solve scratch. Measured
//     peak use on the practice set is ~7 MiB (works at 7, fails at 6.5),
//     so INPUT_OFF = 12 MiB leaves ~5 MiB headroom for larger hidden
//     cases. Rev 10 cut the peak from ~11.2 MiB (SlotTable pop, smaller
//     capHint, 16-byte Line/Slot, m2+2 counts), which is what makes 12 MiB
//     safe now — rev 9 measured 11.2 MiB and correctly kept 16 MiB then.
//     Untouched headroom pages cost nothing (V8 demand-pages WASM memory),
//     so a lower INPUT_OFF saves no measurable time by itself; the win is
//     the smaller total footprint (~22 MiB vs ~27 MiB).
//     processAll bounds the heap at inPtr itself, so scratch can never
//     overwrite the input.
//   [INPUT_OFF, ...)          the raw input JSON (read in place; the decoder
//     destroys it, so the fallback re-reads the file from disk).
//   [outPtr, outPtr+outCap)   the answers.json bytes. outCap starts at
//     inLen/4 (practice answers are ~2 MB for 8.5 MB in); processAll returns
//     -1 when it runs out, and we double + retry (re-reading the input)
//     instead of falling back to slow JS.
// On -2 (alloc) or -3 (malformed JSON) we fall back to the per-case path in
// fallback.cjs (lazily required, so the hot path never parses it).
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { setFlagsFromString } = require('node:v8');

setFlagsFromString('--no-incremental-marking');

const INPUT_DIR = process.env.MAKEFUN_INPUT_DIR ?? '/input';
const OUTPUT_DIR = process.env.MAKEFUN_OUTPUT_DIR ?? '/output';

// Raw fused module, compiled once at load inside main() — NOT at top
// level: a corrupted diff.wasm must fall back to the per-case path,
// not crash the process before main() runs.
let inst = null;
let mem = null;

function loadWasm() {
  const fusedMod = new WebAssembly.Module(fs.readFileSync(path.join(__dirname, 'diff.wasm')));
  inst = new WebAssembly.Instance(fusedMod, {}).exports;
  mem = inst.memory;
}

const INPUT_OFF = 12 * 1024 * 1024;
const align = (x) => (x + 63) & ~63;

function growMem(bytes) {
  const need = Math.ceil(bytes / 65536);
  const cur = mem.buffer.byteLength / 65536;
  if (need > cur) {
    try { mem.grow(need - cur); } catch { return false; }
  }
  return true;
}

/** Writes answers.json, creating the output dir only if it is missing
    (Rev 10: mkdirSync ran unconditionally on every run before). */
function writeAnswers(bytes) {
  const outPath = path.join(OUTPUT_DIR, 'answers.json');
  try {
    fs.writeFileSync(outPath, bytes);
  } catch (e) {
    if (e.code !== 'ENOENT') throw e;
    fs.mkdirSync(OUTPUT_DIR, { recursive: true });
    fs.writeFileSync(outPath, bytes);
  }
}

/** Per-case fallback: parse the JSON in JS and diff each case. */
function fallback(inPath) {
  // Drop the WASM instance/memory first so the fallback does not
  // double-pin it while it instantiates its own module (Rev 9).
  inst = null;
  mem = null;
  const { run } = require('./fallback.cjs');
  const cases = JSON.parse(fs.readFileSync(inPath, 'utf8'));
  const answers = cases.map((c) => run(c.input));
  writeAnswers(JSON.stringify(answers));
}

function main() {
  const inPath = path.join(INPUT_DIR, 'cases.json');
  // A corrupted diff.wasm (bad bytes, truncated file) throws here — fall
  // back to the per-case path instead of crashing at load.
  try {
    loadWasm();
  } catch {
    return fallback(inPath);
  }
  const fd = fs.openSync(inPath, 'r');
  try {
    const { size: inLen } = fs.fstatSync(fd);
    const inPtr = INPUT_OFF;
    const outPtr = inPtr + align(inLen + 64);
    let outCap = Math.max(1024 * 1024, Math.floor(inLen / 4));
    const maxOutCap = 4 * inLen + 1024 * 1024;
    // Rev 10: any WASM trap (or short read) inside the loop falls back
    // to the per-case path instead of crashing the process.
    try {
      for (;;) {
        if (!growMem(outPtr + outCap)) return fallback(inPath);
        // Read the input straight into WASM memory (pread-style: the position
        // argument leaves the fd offset alone, so a retry re-reads from 0).
        let read = 0;
        while (read < inLen) {
          const n = fs.readSync(fd, new Uint8Array(mem.buffer, inPtr + read, inLen - read), 0, inLen - read, read);
          if (n === 0) throw new Error('diff-speed: short read on cases.json');
          read += n;
        }
        const ret = inst.processAll(inPtr, inLen, outPtr, outCap);
        if (ret >= 0) {
          writeAnswers(new Uint8Array(mem.buffer, outPtr, ret));
          return;
        }
        // -1: output too small — double the cap and retry (the in-place decode
        // destroyed the input, so the loop re-reads it from the file).
        if (ret === -1 && outCap < maxOutCap) {
          outCap = Math.min(maxOutCap, outCap * 2);
          continue;
        }
        // -2 (alloc) / -3 (malformed) / cap exhausted: per-case fallback.
        return fallback(inPath);
      }
    } catch {
      return fallback(inPath);
    }
  } finally {
    fs.closeSync(fd);
  }
}

main();
