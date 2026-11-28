// Fast drop-in for makefun-diff 1.0.0 (MIT, derived from jsdiff 9.0.0's Myers line diff).
//
// Returns byte-for-byte the same patch the reference produces, by implementing the
// exact rule in the reference's header: lines cut after every "\n"; longest common
// prefix, then longest common suffix of what is left; between them Myers's greedy
// search (d ascending, k ascending in steps of 2, deletion preferred on ties, no
// edge-diagonal pruning, snakes followed to the end); the first path to reach both
// ends is the script; hunks hold change runs with up to 3 kept lines before/after,
// runs at most 6 kept lines apart share a hunk, deletions before insertions, a
// no-trailing-newline line written with one and followed by "%".
//
// Speed comes from removing the reference's per-cell object allocations: lines are
// interned to integer ids once (Map<string, number>), and the Myers search itself
// runs in a tiny embedded WebAssembly module (myers.wat, 960 bytes, compiled from
// the same recurrence) on Int32Array rows, keeping the full V trace for a single
// backtracking pass. A pure-JavaScript implementation of the identical recurrence
// (editRuns) is kept as a fallback if WebAssembly is unavailable or the WASM call
// reports an error; the patch is built with plain array push + join.

export const FORMAT = 'makefun-diff/1';
export const CONTEXT = 3;

const KEEP = 0;
const DELETE = 1;
const INSERT = 2;

/** The Myers WASM module (base64), compiled from myers.wat with wabt. */
const WASM_B64 = 'AGFzbQEAAAABCwFgBn9/f39/fwF/AwIBAAUGAQEQgIABBxICBm1lbW9yeQIABXNvbHZlAAAKiAcBhQcBGH9BACEGAkADQCAGIAJODQEgBiADTg0BIAAgBkECdGooAgAgASAGQQJ0aigCAEcNASAGQQFqIQYMAAsLIAUgBjYCACAGIAJOIAYgA05xBEAgBkEASgRAIARBADYCACAEQQRqIAY2AgBBAQ8LQQAPC0F/IRNBfyEUQQAhEUEBIQcCQANAIAcgAiADakoNASARIRIgESAHaiERIAUgESAHQQFqakECdGohGyAbQf//A2pBgIAEbiEcIBw/AEsEQCAcPwBrQAAhHSAdQX9GBEBBfg8LC0EAIQgCQANAIAggB0oNASAIQQF0IAdrIQlBfyEKIAhBAU4EQCAFIBIgCEEBa2pBAnRqKAIAIQoLQX8hCyAIIAdBAWtMBEAgBSASIAhqQQJ0aigCACELCyAKQX9HIAogAkhxIQwgC0F/RyALIAlrQQFrIANIcSENIAwgDXIEQCAKQX4gDBshDiALQQFrQX4gDRshDyAKQQFqIAsgDiAPThshEAJAA0AgECACTg0BIBAgCWsgA04NASAAIBBBAnRqKAIAIAEgECAJa0ECdGooAgBHDQEgEEEBaiEQDAALCyAFIBEgCGpBAnRqIBA2AgAgECACTiAQIAlrIANOcQRAIAchEyAIIRQgESEVDAULBSAFIBEgCGpBAnRqQX82AgALIAhBAWohCAwACwsgB0EBaiEHDAALCyATQX9GBEBBfQ8LQQAhGiATIQcgFCEIIBUhESAFIBEgCGpBAnRqKAIAIRYCQANAIAdBAEwNASARIAdrIRJBfyEKIAhBAU4EQCAFIBIgCEEBa2pBAnRqKAIAIQoLQX8hCyAIIAdBAWtMBEAgBSASIAhqQQJ0aigCACELCyAIQQF0IAdrIQkgCkF/RyAKIAJIcSEMIAtBf0cgCyAJa0EBayADSHEhDSAKQX4gDBshDiALQQFrQX4gDRshDyAOIA9OIRcgCkEBaiALIBcbIRggFiAYayEZIBlBAEoEQCAEIBpBA3RqQQA2AgAgBCAaQQN0QQRqaiAZNgIAIBpBAWohGgsgBCAaQQN0akEBQQIgFxs2AgAgBCAaQQN0QQRqakEBNgIAIBpBAWohGiAXBEAgCEEBayEIIAohFgUgCyEWCyASIREgB0EBayEHDAALCyAWQQBKBEAgBCAaQQN0akEANgIAIAQgGkEDdEEEamogFjYCACAaQQFqIRoLIBoL';

/** Lazily compiled WASM instance, or null when unavailable. */
let wasm = null;
let wasmTried = false;

function wasmInstance() {
  if (wasmTried) return wasm;
  wasmTried = true;
  try {
    const bytes = Buffer.from(WASM_B64, 'base64');
    const mod = new WebAssembly.Module(bytes);
    wasm = new WebAssembly.Instance(mod, {}).exports;
  } catch {
    wasm = null;
  }
  return wasm;
}

/** The runs of the edit script via WASM (same recurrence as editRuns), or null to fall back. */
function wasmRuns(a, b) {
  const inst = wasmInstance();
  if (inst === null) return null;
  try {
    const mem = inst.memory;
    const n = a.length;
    const m = b.length;
    const OUT_SIZE = 1024 * 1024;
    const aPtr = 0;
    const bPtr = 4 * n;
    const outPtr = 4 * n + 4 * m;
    const tracePtr = outPtr + OUT_SIZE;
    const TRACE_RESERVE = 64 * 1024 * 1024;
    const needPages = Math.ceil((tracePtr + TRACE_RESERVE) / 65536);
    const curPages = mem.buffer.byteLength / 65536;
    if (needPages > curPages && mem.grow(needPages - curPages) === -1) return null;
    const view = new Int32Array(mem.buffer);
    view.set(a, aPtr / 4);
    view.set(b, bPtr / 4);
    const rc = inst.solve(aPtr, bPtr, n, m, outPtr, tracePtr);
    if (rc < 0) return null;
    // Runs come back reversed; reverse and merge adjacent runs of the same kind.
    const raw = new Int32Array(mem.buffer, outPtr, rc * 2);
    const runs = [];
    for (let i = rc - 1; i >= 0; i--) {
      const kind = raw[i * 2];
      const count = raw[i * 2 + 1];
      const last = runs[runs.length - 1];
      if (last !== undefined && last.kind === kind) last.count += count;
      else runs.push({ kind, count });
    }
    return runs;
  } catch {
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

/** make.fun's own patch of input.old into input.new. */
export function diffPatch(oldText, newText) {
  const a = tokenize(oldText);
  const b = tokenize(newText);
  const n = a.length;
  const m = b.length;
  // Intern lines to integer ids (one map for both texts, so equal lines share an id).
  const ids = new Map();
  const aIds = new Int32Array(n);
  const bIds = new Int32Array(m);
  let nextId = 0;
  for (let i = 0; i < n; i++) {
    const s = a[i];
    let id = ids.get(s);
    if (id === undefined) {
      id = nextId++;
      ids.set(s, id);
    }
    aIds[i] = id;
  }
  for (let i = 0; i < m; i++) {
    const s = b[i];
    let id = ids.get(s);
    if (id === undefined) {
      id = nextId++;
      ids.set(s, id);
    }
    bIds[i] = id;
  }
  // The common prefix, then the common suffix of what is left.
  let prefix = 0;
  while (prefix < n && prefix < m && aIds[prefix] === bIds[prefix]) prefix++;
  let suffix = 0;
  while (suffix < n - prefix && suffix < m - prefix && aIds[n - 1 - suffix] === bIds[m - 1 - suffix]) suffix++;
  const runs = [];
  if (prefix > 0) runs.push({ kind: KEEP, count: prefix });
  const midIdsA = aIds.subarray(prefix, n - suffix);
  const midIdsB = bIds.subarray(prefix, m - suffix);
  const mid = wasmRuns(midIdsA, midIdsB) ?? editRuns(midIdsA, midIdsB);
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
export function run(input) {
  if (input === null || typeof input !== 'object' || typeof input.old !== 'string' || typeof input.new !== 'string') {
    throw new TypeError('makefun-diff: the input is { old, new }, two strings');
  }
  return diffPatch(input.old, input.new);
}
