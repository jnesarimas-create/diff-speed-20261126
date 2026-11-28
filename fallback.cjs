// Per-case fallback for the diff-speed entry (CommonJS, lazily required).
//
// Only loaded when the direct-JSON processAll path in run.cjs cannot run.
// Contains the per-case fused pipeline (prepare -> solve -> buildPatch) plus
// the pure-JS Myers pipeline (diffPatch/editRuns) used when WASM cannot run.
// The WASM module is the raw diff.wasm next to this file (no Base64).
//
// Lone-surrogate note: fusedPatch encodes texts with TextEncoder, which
// collapses a lone UTF-16 surrogate to U+FFFD. run() therefore skips the
// fused path for texts containing a lone surrogate and uses the pure-JS
// diffPatch instead, which operates on the original JS strings and is exact
// (verified against processAll on the 100-case lone-surrogate differential).
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const FORMAT = 'makefun-diff/1';
const CONTEXT = 3;

const KEEP = 0;
const DELETE = 1;
const INSERT = 2;

/** The compiled WASM module, cached once, and one instance reused across calls for
    speed. WebAssembly linear memory can never shrink, so an instance that grew
    toward the 1 GiB cap must not stay cached: it is dropped whenever a call fails
    (so the JS fallback allocates without ~1 GiB pinned underneath it) and whenever
    a successful call leaves it holding more than 256 MiB (so one large case does
    not pin memory for all later cases). The next call then starts from a fresh
    16-page instance built from the cached module. */
let fusedMod = null;
let fused = null;
let fusedTried = false;
function fusedInstance() {
  if (fused !== null) return fused;
  if (fusedMod === null) {
    if (fusedTried) return null;
    fusedTried = true;
    try {
      fusedMod = new WebAssembly.Module(fs.readFileSync(path.join(__dirname, 'diff.wasm')));
    } catch {
      fusedMod = null;
      return null;
    }
  }
  try {
    fused = new WebAssembly.Instance(fusedMod, {}).exports;
  } catch {
    fused = null;
  }
  return fused;
}

/** Drop the cached instance so its linear memory can be reclaimed. */
function dropFusedInstance() {
  fused = null;
}

/** The runs of the edit script via the fused Zig engine (same recurrence as editRuns), or null to fall back. */
function wasmRuns(a, b, inst = fusedInstance()) {
  if (inst === null) return null;
  try {
    const mem = inst.memory;
    const n = a.length;
    const m = b.length;
    const outPairs = 2 * (n + m) + 16;
    // The Zig module's static data and bump heap live at the low end, so
    // the id arrays go at a 64 MiB base (Rev 9: raised from 16 MiB so a
    // case that overflowed the main path's 16 MiB INPUT_OFF does not fail
    // again here); setLimit bounds the bump allocator there so the engine
    // scratch can never overwrite them. (The engine ignores the scratch
    // pointer and allocates from the bump heap.)
    const BASE = 64 * 1024 * 1024;
    const aPtr = BASE;
    const bPtr = aPtr + 4 * n;
    const outPtr = bPtr + 4 * m;
    if (!growMem(mem, outPtr + outPairs * 8 + 1024 * 1024)) { dropFusedInstance(); return null; }
    const view = new Int32Array(mem.buffer);
    view.set(a, aPtr / 4);
    view.set(b, bPtr / 4);
    inst.beginCase();
    inst.setLimit(BASE);
    const rc = inst.solve(aPtr, bPtr, n, m, outPtr, 0, outPairs);
    if (rc < 0) { dropFusedInstance(); return null; }
    const raw = new Int32Array(mem.buffer, outPtr, rc * 2);
    const runs = [];
    for (let i = rc - 1; i >= 0; i--) {
      runs.push({ kind: raw[i * 2], count: raw[i * 2 + 1] });
    }
    if (mem.buffer.byteLength > 256 * 1024 * 1024) dropFusedInstance();
    return runs;
  } catch {
    dropFusedInstance();
    return null;
  }
}

function growMem(mem, bytes) {
  const need = Math.ceil(bytes / 65536);
  const cur = mem.buffer.byteLength / 65536;
  if (need > cur) {
    try { mem.grow(need - cur); } catch { return false; }
  }
  return true;
}

/** The full patch via the fused single Zig module (prepare -> solve ->
 * buildPatch, one module, one memory), or null to fall back to the JS pipeline. */
function fusedPatch(oldText, newText, inst = fusedInstance()) {
  if (inst === null) return null;
  try {
    const enc = new TextEncoder();
    const dec = new TextDecoder();
    const a = enc.encode(oldText);
    const b = enc.encode(newText);
    // Layout in the fused memory (high fixed base: the module's own bump
    // allocator and static data live at the low end). Spacing is sized from
    // the actual inputs so a large case can never overlap a neighbour.
    const BASE = 64 * 1024 * 1024;
    const align = (x) => (x + 63) & ~63;
    const oldPtr = BASE;
    const newPtr = oldPtr + align(a.length + 64);
    const hdrPtr = newPtr + align(b.length + 64);
    const idsPtr = hdrPtr + 64;
    // The patch is at most both texts plus a header per hunk; reserve both
    // lengths plus 1 MiB. The runs buffer sits just past the id arrays.
    const outCap = a.length + b.length + 1024 * 1024;
    const outPtr = idsPtr + align((a.length + b.length) * 4 + 64) + align(16 * 1024 * 1024);
    if (!growMem(inst.memory, outPtr + outCap)) { dropFusedInstance(); return null; }
    const zU8 = new Uint8Array(inst.memory.buffer);
    zU8.set(a, oldPtr);
    zU8.set(b, newPtr);
    inst.beginCase();
    inst.setLimit(BASE);
    const rc = inst.prepare(oldPtr, a.length, newPtr, b.length, hdrPtr, idsPtr);
    if (rc !== 0) { dropFusedInstance(); return null; }
    const hdr = new Int32Array(inst.memory.buffer, hdrPtr, 6);
    const n2 = hdr[4];
    const m2 = hdr[5];
    // The engine runs in-module on the id arrays (no copying between modules).
    const outPairs = 2 * (n2 + m2) + 16;
    const runsPtr = idsPtr + align((n2 + m2) * 4 + 64);
    if (!growMem(inst.memory, runsPtr + outPairs * 8 + 1024 * 1024)) { dropFusedInstance(); return null; }
    const wrc = inst.solve(idsPtr, idsPtr + n2 * 4, n2, m2, runsPtr, 0, outPairs);
    if (wrc < 0) { dropFusedInstance(); return null; }
    const plen = inst.buildPatch(runsPtr, wrc, outPtr, outCap);
    if (plen < 0) { dropFusedInstance(); return null; }
    if (inst.memory.buffer.byteLength > 256 * 1024 * 1024) dropFusedInstance();
    return dec.decode(new Uint8Array(inst.memory.buffer, outPtr, plen));
  } catch {
    dropFusedInstance();
    return null;
  }
}

/** Split a text into lines, each with its "\n" (the last one without, when the text does not end in one). */
function tokenize(text) {
  const lines = [];
  let start = 0;
  for (;;) {
    const idx = text.indexOf('\n', start);
    if (idx === -1) break;
    lines.push(text.slice(start, idx + 1));
    start = idx + 1;
  }
  if (start < text.length) lines.push(text.slice(start));
  return lines;
}

/** The runs of the edit script of id arrays a (old) into b (new): [{ kind, count }], in order. */
function editRuns(a, b) {
  const n = a.length;
  const m = b.length;
  // Empty side: a single run, no search (also keeps the O(D^2) trace from ever
  // being built for a pure insertion or deletion).
  if (n === 0) return m > 0 ? [{ kind: INSERT, count: m }] : [];
  if (m === 0) return [{ kind: DELETE, count: n }];
  // Row 0: the initial snake from (oldPos -1, k 0).
  let x = 0;
  while (x < n && x < m && a[x] === b[x]) x++;
  const trace = [new Int32Array([x])];
  if (x >= n && x >= m) return x > 0 ? [{ kind: KEEP, count: x }] : [];
  const maxEdit = n + m;
  let winD = -1;
  let winJ = -1;
  outer: for (let d = 1; d <= maxEdit; d++) {
    const prev = trace[d - 1];
    const row = new Int32Array(d + 1);
    row.fill(-1);
    for (let j = 0; j <= d; j++) {
      const k = -d + 2 * j;
      const rem = j >= 1 ? prev[j - 1] : -1; // deletion candidate: (d-1, k-1)
      const add = j <= d - 1 ? prev[j] : -1; // insertion candidate: (d-1, k+1)
      const canRemove = rem !== -1 && rem < n;
      const canAdd = add !== -1 && add - k - 1 < m;
      if (!canRemove && !canAdd) continue;
      // Deletion when it reaches further into the old text, and on ties.
      const byDel = canRemove ? rem : -2;
      const byIns = canAdd ? add - 1 : -2;
      let nx;
      if (byDel >= byIns) nx = rem + 1;
      else nx = add;
      // Follow the snake: new index is nx - k.
      while (nx < n && nx - k < m && a[nx] === b[nx - k]) nx++;
      row[j] = nx;
      if (nx >= n && nx - k >= m) {
        winD = d;
        winJ = j;
        trace.push(row);
        break outer;
      }
    }
    trace.push(row);
  }
  if (winD === -1) throw new Error('makefun-diff: the search ended without reaching both ends');
  // Backtrack the winning path, emitting runs in reverse.
  const rev = [];
  let d = winD;
  let j = winJ;
  let cx = trace[d][j];
  while (d > 0) {
    const prev = trace[d - 1];
    const rem = j >= 1 ? prev[j - 1] : -1;
    const add = j <= d - 1 ? prev[j] : -1;
    const k = -d + 2 * j;
    const canRemove = rem !== -1 && rem < n;
    const canAdd = add !== -1 && add - k - 1 < m;
    const byDel = canRemove ? rem : -2;
    const byIns = canAdd ? add - 1 : -2;
    const isDel = byDel >= byIns;
    const preSnake = isDel ? rem + 1 : add;
    const snake = cx - preSnake;
    if (snake > 0) rev.push({ kind: KEEP, count: snake });
    rev.push({ kind: isDel ? DELETE : INSERT, count: 1 });
    if (isDel) {
      j = j - 1;
      cx = rem;
    } else {
      cx = add;
    }
    d--;
  }
  if (cx > 0) rev.push({ kind: KEEP, count: cx });
  // Reverse and merge adjacent runs of the same kind.
  const runs = [];
  for (let i = rev.length - 1; i >= 0; i--) {
    const r = rev[i];
    const last = runs[runs.length - 1];
    if (last !== undefined && last.kind === r.kind) last.count += r.count;
    else runs.push({ kind: r.kind, count: r.count });
  }
  return runs;
}

/** A line as the patch writes it: its op, the line, a newline, and "%" on a line of its own when it had none. */
function written(op, line) {
  return line.charCodeAt(line.length - 1) === 10 ? op + line : op + line + '\n%\n';
}

/** Count lines the way tokenize() does: one per "\n", plus one more when a non-empty
    text does not end in one. */
function countLines(text) {
  let n = 0;
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) n++;
  if (text.length > 0 && text.charCodeAt(text.length - 1) !== 10) n++;
  return n;
}

/** make.fun's own patch of input.old into input.new. */
function diffPatch(oldText, newText) {
  // Identical texts: the whole text is one keep run and there are no hunks, so the
  // patch is just the header. Count the lines in one pass instead of tokenizing
  // and interning tens of thousands of lines.
  if (oldText === newText) {
    const n = countLines(oldText);
    return `${FORMAT} old=${n} new=${n} hunks=0 deleted=0 inserted=0\n`;
  }
  const a = tokenize(oldText);
  const b = tokenize(newText);
  const n = a.length;
  const m = b.length;
  // The common prefix, then the common suffix of what is left — computed on the
  // raw lines first, so lines that never enter the search are never interned.
  let prefix = 0;
  while (prefix < n && prefix < m && a[prefix] === b[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && a[n - 1 - suffix] === b[m - 1 - suffix]) suffix++;
  const n2 = n - prefix - suffix;
  const m2 = m - prefix - suffix;
  const runs = [];
  if (prefix > 0) runs.push({ kind: KEEP, count: prefix });
  // An empty side is a single run, no search: a pure insertion or deletion.
  // Check before interning, so lines that never enter the search are never interned.
  let mid;
  if (n2 === 0 && m2 === 0) mid = [];
  else if (n2 === 0) mid = [{ kind: INSERT, count: m2 }];
  else if (m2 === 0) mid = [{ kind: DELETE, count: n2 }];
  else {
    // Intern only the middle lines to integer ids (one map for both texts, so equal
    // lines share an id). Id equality is string equality, so stripping first changes
    // nothing about the result.
    const ids = new Map();
    const midIdsA = new Int32Array(n2);
    const midIdsB = new Int32Array(m2);
    let nextId = 0;
    for (let i = prefix; i < n - suffix; i++) {
      const s = a[i];
      let id = ids.get(s);
      if (id === undefined) {
        id = nextId++;
        ids.set(s, id);
      }
      midIdsA[i - prefix] = id;
    }
    for (let i = prefix; i < m - suffix; i++) {
      const s = b[i];
      let id = ids.get(s);
      if (id === undefined) {
        id = nextId++;
        ids.set(s, id);
      }
      midIdsB[i - prefix] = id;
    }
    mid = wasmRuns(midIdsA, midIdsB) ?? editRuns(midIdsA, midIdsB);
  }
  for (const r of mid) runs.push(r);
  if (suffix > 0) runs.push({ kind: KEEP, count: suffix });

  // The change runs: each a stretch of deletions and insertions between two kept lines.
  const changes = [];
  let o = 0;
  let p = 0;
  let deleted = 0;
  let inserted = 0;
  for (const r of runs) {
    if (r.kind === KEEP) {
      o += r.count;
      p += r.count;
      continue;
    }
    let c = changes[changes.length - 1];
    if (c === undefined || c.o + c.dels !== o || c.p + c.ins !== p) {
      c = { o, p, dels: 0, ins: 0 };
      changes.push(c);
    }
    if (r.kind === DELETE) {
      c.dels += r.count;
      o += r.count;
      deleted += r.count;
    } else {
      c.ins += r.count;
      p += r.count;
      inserted += r.count;
    }
  }

  // The hunks: change runs at most 2 * CONTEXT kept lines apart share one.
  const hunks = [];
  for (const c of changes) {
    const h = hunks[hunks.length - 1];
    const prev = h !== undefined ? h[h.length - 1] : undefined;
    if (prev !== undefined && c.o - (prev.o + prev.dels) <= 2 * CONTEXT) h.push(c);
    else hunks.push([c]);
  }
  const out = [`${FORMAT} old=${n} new=${m} hunks=${hunks.length} deleted=${deleted} inserted=${inserted}\n`];
  for (const h of hunks) {
    const first = h[0];
    const last = h[h.length - 1];
    const oldStart = Math.max(0, first.o - CONTEXT);
    const newStart = first.p - (first.o - oldStart);
    const after = Math.min(CONTEXT, n - (last.o + last.dels));
    const oldEnd = last.o + last.dels + after;
    const newEnd = last.p + last.ins + after;
    out.push(`@ ${oldStart + 1} ${oldEnd - oldStart} ${newStart + 1} ${newEnd - newStart}\n`);
    let at = oldStart;
    for (const c of h) {
      for (; at < c.o; at++) out.push(written('=', a[at]));
      for (let i = 0; i < c.dels; i++) out.push(written('-', a[c.o + i]));
      for (let i = 0; i < c.ins; i++) out.push(written('+', b[c.p + i]));
      at = c.o + c.dels;
    }
    for (; at < oldEnd; at++) out.push(written('=', a[at]));
  }
  return out.join('');
}

/** makefun-diff 1.0.0's answer for one case's input. */
/** Direct-JSON path: feed the raw input JSON bytes straight into the fused
 * module's processAll, which parses, diffs every case and writes the
 * complete answers.json bytes. Returns a Uint8Array of the output, or null
 * if processAll cannot run (the caller falls back to per-case run()).
 * The in-place decode destroys the input inside WASM memory, so the caller
 * must keep its own copy (the file buffer) for the fallback path. */

// A lone UTF-16 surrogate: a high surrogate not followed by a low one, or a
// low surrogate not preceded by a high one. Valid pairs are fine for
// TextEncoder; only lone ones collapse to U+FFFD.
const LONE_SURROGATE = /(?:[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF])/;
function hasLoneSurrogate(s) {
  return LONE_SURROGATE.test(s);
}


function run(input, inst) {
  if (input === null || typeof input !== 'object' || typeof input.old !== 'string' || typeof input.new !== 'string') {
    throw new TypeError('makefun-diff: the input is { old, new }, two strings');
  }
  // Revision 6: the fused single Zig module does prepare -> solve ->
  // buildPatch in one memory; the JS pipeline below is the fallback if it
  // cannot run.
  // A lone surrogate collapses to U+FFFD under TextEncoder, so the fused
  // path is lossy for such texts; the pure-JS path is exact for them.
  const lossy = hasLoneSurrogate(input.old) || hasLoneSurrogate(input.new);
  return (lossy ? null : fusedPatch(input.old, input.new, inst)) ?? diffPatch(input.old, input.new);
}
module.exports = { FORMAT, CONTEXT, diffPatch, run };
