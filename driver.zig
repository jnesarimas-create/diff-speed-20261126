// Zero-copy Plan A driver for diff-speed (revision 5, Phase 2) — hybrid design,
// optimised: a hand-rolled bump allocator and an FNV-1a open-addressing hash
// table replace the std lib's ArenaAllocator and StringHashMap (both were
// slow and pulled in ~600 KiB of std lib). The proven WAT banded engine still
// produces the runs; solve.js shuttles the small id arrays and runs between
// the two modules with bulk copies.
//
//   prepare(oldPtr, oldLen, newPtr, newLen, hdrPtr, idsPtr) -> i32
//     Splits old/new into lines, strips the common prefix/suffix, interns
//     the middle lines to ids. Writes a 6-word header (n, m, prefix, suffix,
//     n2, m2) to hdrPtr and the middle id arrays (a then b) to idsPtr.
//     Returns 0 on success, negative on error. Retains the line arrays and
//     the strip counts in globals for buildPatch.
//   buildPatch(runsPtr, runCount, outPtr, outCap) -> i32
//     Builds the exact makefun-diff patch from the runs (kind,count pairs
//     as the WAT engine returns them: REVERSED and merged) plus the retained
//     line arrays. Writes the patch bytes to outPtr. Returns the patch
//     length, or a negative error code (-1 = output too small).
//
// Memory: a single bump allocator grows from __heap_base (end of the
// module's static data). The caller's I/O buffers live at high fixed
// offsets (64 MiB+), well above anything the bump allocator reaches.
// beginCase() resets the bump pointer; solve.js calls it once per case
// before allocating the I/O buffers.

const std = @import("std");

export fn _start() void {}

// ---- Bump allocator (grows the WASM memory as needed) ----

extern var __heap_base: u8;
var g_bump: usize = 0;
// Upper bound the bump allocator must never cross (set by the host to the
// base of the I/O buffers, so the heap can never overwrite the inputs).
// 0 = no limit (backwards compatible).
var g_limit: usize = 0;

export fn setLimit(limit: usize) void {
    g_limit = limit;
}

fn bumpBase() usize {
    if (g_bump == 0) g_bump = @intFromPtr(&__heap_base);
    return g_bump;
}

fn bumpAlloc(n: usize, alignment: usize) ?[*]u8 {
    const base = bumpBase();
    const aligned = std.mem.alignForward(usize, base, alignment);
    const end = aligned + n;
    // Never cross the host-set limit (the I/O buffer base); without this,
    // end > mem_bytes alone lets the heap silently overwrite inputs placed
    // at a fixed high offset once memory has already been grown past them.
    if (g_limit != 0 and end > g_limit) return null;
    const mem_bytes = @wasmMemorySize(0) * 65536;
    if (end > mem_bytes) {
        const need_pages = (end - mem_bytes + 65535) / 65536;
        if (@wasmMemoryGrow(0, @intCast(need_pages)) == @as(u32, 0) -% 1) return null;
    }
    g_bump = end;
    return @ptrFromInt(aligned);
}

export fn beginCase() void {
    g_bump = @intFromPtr(&__heap_base);
}

// A std.mem.Allocator backed by the bump allocator (free is a no-op;
// resize extends in place when the block is the top of the bump, else
// allocates a fresh block and copies).
fn bumpAllocator() std.mem.Allocator {
    return .{ .ptr = undefined, .vtable = &bump_vtable };
}
const bump_vtable = std.mem.Allocator.VTable{
    .alloc = bumpAllocFn,
    .resize = bumpResizeFn,
    .free = bumpFreeFn,
    .remap = bumpRemapFn,
};
fn bumpAllocFn(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    return bumpAlloc(len, alignment.toByteUnits());
}
fn bumpResizeFn(_: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    // Only the top block can grow in place.
    if (@intFromPtr(buf.ptr) + buf.len == g_bump) {
        const end = @intFromPtr(buf.ptr) + new_len;
        const mem_bytes = @wasmMemorySize(0) * 65536;
        if (end > mem_bytes) {
            const need_pages = (end - mem_bytes + 65535) / 65536;
            if (@wasmMemoryGrow(0, @intCast(need_pages)) == @as(u32, 0) -% 1) return false;
        }
        g_bump = end;
        return true;
    }
    return false;
}
fn bumpFreeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
fn bumpRemapFn(_: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (bumpResizeFn(undefined, buf, alignment, new_len, 0)) return buf.ptr;
    const p = bumpAlloc(new_len, alignment.toByteUnits()) orelse return null;
    @memcpy(p[0..@min(buf.len, new_len)], buf[0..@min(buf.len, new_len)]);
    return p;
}

// ---- Lines ----

// ---- SIMD helpers (wasm32 simd128) ----
// Load 16 bytes into a vector. Goes through a stack array so no alignment
// is assumed; ReleaseFast folds the memcpy into a single v128.load.
inline fn loadVec16(p: [*]const u8) @Vector(16, u8) {
    var buf: [16]u8 = undefined;
    @memcpy(&buf, p[0..16]);
    return buf;
}

// Byte-wise equality, 16 bytes at a time + scalar tail.
fn bytesEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    while (i + 16 <= a.len) : (i += 16) {
        const va = loadVec16(a.ptr + i);
        const vb = loadVec16(b.ptr + i);
        if (!@reduce(.And, va == vb)) return false;
    }
    while (i < a.len) : (i += 1) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

// A line is a slice of one of the input buffers, including its trailing '\n'
// except possibly for the last line of a text.
const Line = struct {
    ptr: [*]const u8,
    len: u32,
};

fn lineEql(a: Line, b: Line) bool {
    if (a.len != b.len) return false;
    return bytesEql(a.ptr[0..a.len], b.ptr[0..b.len]);
}

fn lineHash(l: Line) u64 {
    // FNV-1a over u64 words (8 bytes at a time): ~8x fewer iterations
    // than byte-at-a-time FNV, and a few lines of code (Wyhash pulled in
    // ~570 KiB of std lib).
    const bytes = l.ptr[0..l.len];
    var h: u64 = 0xcbf29ce484222325 ^ @as(u64, l.len);
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        h ^= std.mem.readInt(u64, bytes[i..][0..8], .little);
        h *%= 0x100000001b3;
    }
    var tail: u64 = 0;
    var j: u32 = 0;
    while (i < bytes.len) : (i += 1) {
        tail |= @as(u64, bytes[i]) << @intCast(j * 8);
        j += 1;
    }
    h ^= tail;
    h *%= 0x100000001b3;
    return h;
}

// ---- Intern table: B-only, compact 16-byte slots, linear probing ----
// One slot per distinct B middle line: {hash tag, line ptr, line len, id}.
// 16 bytes = 4 slots per cache line (the old table used 3 arrays, 21
// bytes/slot, and interned both texts). Empty slot: id == -1 (never a
// valid id). Only B is inserted; A is probed read-only, and an A line that
// misses gets a fresh id (never stored): it has cntB == 0, so the engine
// drops it exactly as it would a stored zero-match id.

const Slot = struct {
    hash: u32,
    ptr: u32,
    len: u32,
    id: i32,
};

const SlotTable = struct {
    slots: []Slot,
    mask: u32,
    next: i32,

    fn init(alloc: std.mem.Allocator, cap: u32) !SlotTable {
        const slots = try alloc.alloc(Slot, cap);
        // id == -1 marks empty; 0xFF bytes give id -1 in every slot.
        @memset(std.mem.sliceAsBytes(slots), 0xFF);
        return .{ .slots = slots, .mask = cap - 1, .next = 0 };
    }

    fn slotHash(l: Line) u64 {
        var h = lineHash(l);
        // Murmur-style finalizer: avalanches the weak low bits of FNV-1a.
        h ^= h >> 33;
        h *%= 0xff51afd7ed558ccd;
        h ^= h >> 33;
        return h;
    }

    fn slotMatches(s: *const Slot, tag: u32, l: Line) bool {
        if (s.id == -1) return false;
        if (s.hash != tag or s.len != l.len) return false;
        const p: [*]const u8 = @ptrFromInt(@as(usize, s.ptr));
        return bytesEql(p[0..s.len], l.ptr[0..l.len]);
    }

    // Read-only probe: the id of l, or null when l is not in the table.
    fn find(self: *SlotTable, l: Line) ?i32 {
        const h = slotHash(l);
        const tag: u32 = @intCast(h >> 32);
        var idx: u32 = @intCast(h & self.mask);
        while (true) {
            const s = &self.slots[idx];
            if (s.id == -1) return null;
            if (slotMatches(s, tag, l)) return s.id;
            idx = (idx + 1) & self.mask;
        }
    }

    // Insert l if absent; returns its id either way.
    fn insert(self: *SlotTable, l: Line) i32 {
        const h = slotHash(l);
        const tag: u32 = @intCast(h >> 32);
        var idx: u32 = @intCast(h & self.mask);
        while (true) {
            const s = &self.slots[idx];
            if (s.id == -1) {
                const id = self.next;
                self.next += 1;
                s.* = .{
                    .hash = tag,
                    .ptr = @intCast(@intFromPtr(l.ptr)),
                    .len = l.len,
                    .id = id,
                };
                return id;
            }
            if (slotMatches(s, tag, l)) return s.id;
            idx = (idx + 1) & self.mask;
        }
    }
};

// Retained across prepare() -> buildPatch() for one case.
var g_a: []const Line = &.{};
var g_b: []const Line = &.{};
var g_n: u32 = 0;
var g_m: u32 = 0;
var g_prefix: u32 = 0;
var g_suffix: u32 = 0;

// Split a byte range into lines the way tokenize() does: one line per '\n'
// (the '\n' stays with the line), plus one more when a non-empty text does
// not end in one. Single SIMD pass: 16 bytes at a time, no pre-count.
fn splitLines(alloc: std.mem.Allocator, ptr: [*]const u8, len: u32) ![]Line {
    var lines: std.ArrayListUnmanaged(Line) = .{};
    // Heuristic pre-size: len/16 + 64 covers typical texts (average line
    // >= 16 bytes); the list grows on demand for newline-dense texts.
    const est: usize = @divTrunc(len, 16) + 64;
    try lines.ensureTotalCapacity(alloc, est);
    const nl: @Vector(16, u8) = @splat('\n');
    var start: u32 = 0;
    var i: u32 = 0;
    while (i + 16 <= len) : (i += 16) {
        const chunk = loadVec16(ptr + i);
        var mask: u16 = @bitCast(chunk == nl);
        while (mask != 0) {
            const bit: u32 = @ctz(mask);
            const nlPos: u32 = i + bit;
            try lines.append(alloc, .{ .ptr = ptr + start, .len = nlPos + 1 - start });
            start = nlPos + 1;
            mask &= mask - 1;
        }
    }
    while (i < len) : (i += 1) {
        if (ptr[i] == '\n') {
            try lines.append(alloc, .{ .ptr = ptr + start, .len = i + 1 - start });
            start = i + 1;
        }
    }
    if (start < len) {
        try lines.append(alloc, .{ .ptr = ptr + start, .len = len - start });
    }
    return lines.toOwnedSlice(alloc);
}

export fn prepare(
    oldPtr: [*]const u8,
    oldLen: u32,
    newPtr: [*]const u8,
    newLen: u32,
    hdrPtr: [*]i32,
    idsPtr: [*]i32,
) i32 {
    const alloc = bumpAllocator();
    const a = splitLines(alloc, oldPtr, oldLen) catch return -2;
    const b = splitLines(alloc, newPtr, newLen) catch return -2;
    const n: u32 = @intCast(a.len);
    const m: u32 = @intCast(b.len);
    // Common prefix, then common suffix of what is left (line slices).
    var prefix: u32 = 0;
    while (prefix < n and prefix < m and lineEql(a[prefix], b[prefix])) : (prefix += 1) {}
    var suffix: u32 = 0;
    while (suffix < n - prefix and suffix < m - prefix and
        lineEql(a[n - 1 - suffix], b[m - 1 - suffix])) : (suffix += 1) {}
    const n2 = n - prefix - suffix;
    const m2 = m - prefix - suffix;
    // B-only table: insert B's middle lines, then probe A's middle lines
    // read-only. Capacity: next pow2 above 2*m2 (distinct B lines <= m2,
    // so load stays under 50% and a probe always terminates).
    const want: u64 = @as(u64, m2) * 2 + 16;
    var cap: u64 = 16;
    while (cap < want) : (cap *= 2) {}
    var table = SlotTable.init(alloc, @intCast(@min(cap, 1 << 30))) catch return -2;
    var i: u32 = prefix;
    while (i < m - suffix) : (i += 1) {
        idsPtr[n2 + (i - prefix)] = table.insert(b[i]);
    }
    i = prefix;
    while (i < n - suffix) : (i += 1) {
        if (table.find(a[i])) |id| {
            idsPtr[i - prefix] = id;
        } else {
            // Zero-match line: fresh id, never stored. It has cntB == 0,
            // so the engine drops it exactly as a stored zero-match id.
            idsPtr[i - prefix] = table.next;
            table.next += 1;
        }
    }
    hdrPtr[0] = @intCast(n);
    hdrPtr[1] = @intCast(m);
    hdrPtr[2] = @intCast(prefix);
    hdrPtr[3] = @intCast(suffix);
    hdrPtr[4] = @intCast(n2);
    hdrPtr[5] = @intCast(m2);
    g_a = a;
    g_b = b;
    g_n = n;
    g_m = m;
    g_prefix = prefix;
    g_suffix = suffix;
    return 0;
}

// ---- Patch building (port of the diffPatch tail in solve.js) ----

const KEEP: i32 = 0;
const DELETE: i32 = 1;
const INSERT: i32 = 2;
const CONTEXT: u32 = 3;

const Run = struct { kind: i32, count: u32 };

// Minimal output writer over the caller-provided buffer.
const Writer = struct {
    ptr: [*]u8,
    cap: u32,
    pos: u32 = 0,
    fn put(self: *Writer, bytes: []const u8) bool {
        if (self.pos + bytes.len > self.cap) return false;
        @memcpy(self.ptr[self.pos..][0..bytes.len], bytes);
        self.pos += @intCast(bytes.len);
        return true;
    }
    fn putByte(self: *Writer, c: u8) bool {
        if (self.pos + 1 > self.cap) return false;
        self.ptr[self.pos] = c;
        self.pos += 1;
        return true;
    }
    fn putU32(self: *Writer, v: u32) bool {
        var buf: [10]u8 = undefined;
        var tmp = v;
        var i: usize = 0;
        if (tmp == 0) {
            return self.putByte('0');
        }
        while (tmp > 0) : (tmp /= 10) {
            buf[i] = @intCast('0' + (tmp % 10));
            i += 1;
        }
        while (i > 0) {
            i -= 1;
            if (!self.putByte(buf[i])) return false;
        }
        return true;
    }
};

// written(op, line): op + line when the line ends in '\n', else
// op + line + '\n%\n'.
fn writeLine(w: *Writer, op: u8, l: Line) bool {
    if (!w.putByte(op)) return false;
    if (!w.put(l.ptr[0..l.len])) return false;
    if (l.len == 0 or l.ptr[l.len - 1] != '\n') {
        if (!w.put("\n%\n")) return false;
    }
    return true;
}

export fn buildPatch(
    runsPtr: [*]const i32,
    runCount: u32,
    outPtr: [*]u8,
    outCap: u32,
) i32 {
    const alloc = bumpAllocator();
    // Runs come back reversed and already merged; reverse them into order,
    // with the prefix/suffix KEEP runs around the middle.
    var runs: std.ArrayListUnmanaged(Run) = .{};
    runs.ensureTotalCapacity(alloc, runCount + 2) catch return -2;
    if (g_prefix > 0) runs.appendAssumeCapacity(.{ .kind = KEEP, .count = g_prefix });
    var ri: u32 = runCount;
    while (ri > 0) {
        ri -= 1;
        const kind = runsPtr[ri * 2];
        const count: u32 = @intCast(runsPtr[ri * 2 + 1]);
        runs.appendAssumeCapacity(.{ .kind = kind, .count = count });
    }
    if (g_suffix > 0) runs.appendAssumeCapacity(.{ .kind = KEEP, .count = g_suffix });

    // The change runs: each a stretch of deletions and insertions between
    // two kept lines.
    const Change = struct { o: u32, p: u32, dels: u32, ins: u32 };
    var changes: std.ArrayListUnmanaged(Change) = .{};
    var o: u32 = 0;
    var p: u32 = 0;
    var deleted: u32 = 0;
    var inserted: u32 = 0;
    for (runs.items) |r| {
        if (r.kind == KEEP) {
            o += r.count;
            p += r.count;
            continue;
        }
        var c: *Change = undefined;
        if (changes.items.len == 0) {
            changes.append(alloc, .{ .o = o, .p = p, .dels = 0, .ins = 0 }) catch return -2;
            c = &changes.items[changes.items.len - 1];
        } else {
            const last = &changes.items[changes.items.len - 1];
            if (last.o + last.dels != o or last.p + last.ins != p) {
                changes.append(alloc, .{ .o = o, .p = p, .dels = 0, .ins = 0 }) catch return -2;
                c = &changes.items[changes.items.len - 1];
            } else {
                c = last;
            }
        }
        if (r.kind == DELETE) {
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
    var hunkStarts: std.ArrayListUnmanaged(u32) = .{};
    var hunkEnds: std.ArrayListUnmanaged(u32) = .{};
    for (changes.items, 0..) |c, ci| {
        if (hunkEnds.items.len == 0) {
            hunkStarts.append(alloc, @intCast(ci)) catch return -2;
            hunkEnds.append(alloc, @intCast(ci + 1)) catch return -2;
            continue;
        }
        const prev = changes.items[hunkEnds.items[hunkEnds.items.len - 1] - 1];
        if (c.o - (prev.o + prev.dels) <= 2 * CONTEXT) {
            hunkEnds.items[hunkEnds.items.len - 1] = @intCast(ci + 1);
        } else {
            hunkStarts.append(alloc, @intCast(ci)) catch return -2;
            hunkEnds.append(alloc, @intCast(ci + 1)) catch return -2;
        }
    }

    var w = Writer{ .ptr = outPtr, .cap = outCap };
    if (!w.put("makefun-diff/1 old=")) return -1;
    if (!w.putU32(g_n)) return -1;
    if (!w.put(" new=")) return -1;
    if (!w.putU32(g_m)) return -1;
    if (!w.put(" hunks=")) return -1;
    if (!w.putU32(@intCast(hunkStarts.items.len))) return -1;
    if (!w.put(" deleted=")) return -1;
    if (!w.putU32(deleted)) return -1;
    if (!w.put(" inserted=")) return -1;
    if (!w.putU32(inserted)) return -1;
    if (!w.putByte('\n')) return -1;

    for (hunkStarts.items, hunkEnds.items) |hs, he| {
        const first = changes.items[hs];
        const last = changes.items[he - 1];
        const oldStart = if (first.o > CONTEXT) first.o - CONTEXT else 0;
        const newStart = first.p - (first.o - oldStart);
        const after = @min(CONTEXT, g_n - (last.o + last.dels));
        const oldEnd = last.o + last.dels + after;
        const newEnd = last.p + last.ins + after;
        if (!w.put("@ ")) return -1;
        if (!w.putU32(oldStart + 1)) return -1;
        if (!w.putByte(' ')) return -1;
        if (!w.putU32(oldEnd - oldStart)) return -1;
        if (!w.putByte(' ')) return -1;
        if (!w.putU32(newStart + 1)) return -1;
        if (!w.putByte(' ')) return -1;
        if (!w.putU32(newEnd - newStart)) return -1;
        if (!w.putByte('\n')) return -1;
        var at: u32 = oldStart;
        var ci: u32 = hs;
        while (ci < he) : (ci += 1) {
            const c = changes.items[ci];
            while (at < c.o) : (at += 1) {
                if (!writeLine(&w, '=', g_a[at])) return -1;
            }
            var k: u32 = 0;
            while (k < c.dels) : (k += 1) {
                if (!writeLine(&w, '-', g_a[c.o + k])) return -1;
            }
            k = 0;
            while (k < c.ins) : (k += 1) {
                if (!writeLine(&w, '+', g_b[c.p + k])) return -1;
            }
            at = c.o + c.dels;
        }
        while (at < oldEnd) : (at += 1) {
            if (!writeLine(&w, '=', g_a[at])) return -1;
        }
    }
    return @intCast(w.pos);
}
// ---- Banded Theorem-L engine (faithful port of rev4/banded.wat) ----
//
// solve(aPtr, bPtr, n, m, outPtr, scratchPtr, outPairs) -> i32
//   Same ABI as the WAT engine: a/b are i32 id arrays in module memory,
//   outPtr receives (kind,count) pairs REVERSED and merged, returns the run
//   count (>= 0) or a negative error (-2 alloc, -4 out overflow, -5
//   arena/backtrack failure). scratchPtr is accepted for ABI compatibility
//   and ignored: all scratch comes from the bump allocator and is released
//   on return (the bump pointer is restored), so repeated calls do not leak.
//
// Phases (mirroring banded.wat):
//   0. maxId; count arrays; zero-match filter -> ap/origA, bp/origB.
//   1. CSR occurrence lists of B' per id, descending j (occOff/occ).
//   2. Lower bound L_lb: LIS over unique-in-both anchors + per-gap exact
//      LCS (two-row DP, skipped when ga*gb > 100000, i64 product).
//      Band J in [I-uUb, I+vUb], uUb = n2-L_lb, vUb = m2-L_lb.
//   3. Masks for high-frequency ids (cntB > 128 and cntA > 0).
//   4. Rows: Path 1 (cntB <= 128) direct bitset ops on the u64 tails
//      bitset S + Fenwick for ranks; Path 2 (cntB > 128) banded CIP.
//      maxW skips the Path-1 scan when the new bit is the highest in S.
//      Lazy Fenwick: Path 2 defers updates via deltaArr + dirty range.
//   5. Min-i backtracking -> pairs; pairs -> merged runs (reversed).

fn fAdd(bit: []i32, n: i32, i: i32, delta: i32) void {
    var x: u32 = @intCast(i + 1);
    const nn: u32 = @intCast(n);
    while (x <= nn) {
        bit[x] += delta;
        x += x & (0 -% x);
    }
}

fn fSum(bit: []i32, i: i32) i32 {
    var s: i32 = 0;
    var x: u32 = @intCast(i);
    while (x != 0) {
        s += bit[x];
        x -= x & (0 -% x);
    }
    return s;
}

// Record a frontier node for rank r, row i, column j.
// Same-row rule: Path 1 (descending j) overwrites to keep the smallest j;
// Path 2 (ascending j) skips to keep the first (smallest) j.
// Returns 0 on success, -5 if the arena is full.
fn recordNode(head: []i32, nodeI: []i32, nodeJ: []i32, nodePrev: []i32, nodes: *i32, arenaCap: i32, r: i32, i: i32, j: i32, overwrite: bool) i32 {
    const h = head[@intCast(r)];
    if (h != -1 and nodeI[@intCast(h)] == i) {
        if (overwrite) nodeJ[@intCast(h)] = j;
        return 0;
    }
    if (nodes.* >= arenaCap) return -5;
    const idx = nodes.*;
    nodeI[@intCast(idx)] = i;
    nodeJ[@intCast(idx)] = j;
    nodePrev[@intCast(idx)] = h;
    head[@intCast(r)] = idx;
    nodes.* += 1;
    return 0;
}

// Two-row LCS DP for one gap: LCS of ap[ai+1 .. ai+ga] vs bp[bj+1 .. bj+gb].
// (ai, bj) are the anchor coordinates, or (-1, -1) for the leading gap.
// dpPrev/dpCur are scratch of length >= gb+1. Caller guarantees ga, gb > 0
// and ga*gb (i64) <= 100000.
fn gapLcs(ap: []const i32, bp: []const i32, ai: i32, bj: i32, ga: i32, gb: i32, dpPrevIn: []i32, dpCurIn: []i32) i32 {
    var prev = dpPrevIn;
    var cur = dpCurIn;
    var y: i32 = 0;
    while (y <= gb) : (y += 1) prev[@intCast(y)] = 0;
    var x: i32 = 1;
    while (x <= ga) : (x += 1) {
        cur[0] = 0;
        y = 1;
        while (y <= gb) : (y += 1) {
            if (ap[@intCast(ai + x)] == bp[@intCast(bj + y)]) {
                cur[@intCast(y)] = prev[@intCast(y - 1)] + 1;
            } else {
                var t = prev[@intCast(y)];
                if (t < cur[@intCast(y - 1)]) t = cur[@intCast(y - 1)];
                cur[@intCast(y)] = t;
            }
        }
        const tmp = prev;
        prev = cur;
        cur = tmp;
    }
    return prev[@intCast(gb)];
}

fn popcnt(x: u64) i32 {
    return @intCast(@popCount(x));
}

export fn solve(
    aPtr: [*]const i32,
    bPtr: [*]const i32,
    n: i32,
    m: i32,
    outPtr: [*]i32,
    scratchPtr: i32,
    outPairs: i32,
) i32 {
    _ = scratchPtr;
    const alloc = bumpAllocator();
    const saved_bump = bumpBase();
    defer g_bump = saved_bump;

    // --- maxId over a and b ---
    var maxId: i32 = -1;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        const id = aPtr[@intCast(i)];
        if (id > maxId) maxId = id;
    }
    i = 0;
    while (i < m) : (i += 1) {
        const id = bPtr[@intCast(i)];
        if (id > maxId) maxId = id;
    }
    const cntLen: usize = @intCast(maxId + 2);

    // --- Count arrays, zeroed ---
    const cntB = alloc.alloc(i32, cntLen) catch return -2;
    const cntA = alloc.alloc(i32, cntLen) catch return -2;
    const cntBp = alloc.alloc(i32, cntLen) catch return -2;
    @memset(cntB, 0);
    @memset(cntA, 0);
    @memset(cntBp, 0);
    i = 0;
    while (i < m) : (i += 1) {
        cntB[@intCast(bPtr[@intCast(i)])] += 1;
    }
    i = 0;
    while (i < n) : (i += 1) {
        cntA[@intCast(aPtr[@intCast(i)])] += 1;
    }

    // --- Zero-match filter: ap/origA (a lines present in b), bp/origB ---
    const ap = alloc.alloc(i32, @intCast(n)) catch return -2;
    const origA = alloc.alloc(i32, @intCast(n)) catch return -2;
    const bp = alloc.alloc(i32, @intCast(m)) catch return -2;
    const origB = alloc.alloc(i32, @intCast(m)) catch return -2;
    var n2: i32 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        const id = aPtr[@intCast(i)];
        if (cntB[@intCast(id)] > 0) {
            ap[@intCast(n2)] = id;
            origA[@intCast(n2)] = i;
            n2 += 1;
        }
    }
    var m2: i32 = 0;
    i = 0;
    while (i < m) : (i += 1) {
        const id = bPtr[@intCast(i)];
        if (cntA[@intCast(id)] > 0) {
            bp[@intCast(m2)] = id;
            origB[@intCast(m2)] = i;
            m2 += 1;
        }
    }

    // No matches at all: runs are DELETE n, INSERT m (chronological order;
    // the out region holds them reversed, so INSERT m goes first).
    if (n2 == 0 or m2 == 0) {
        if (outPairs < 2) return -4;
        var runCount: i32 = 0;
        if (m > 0) {
            outPtr[0] = 2; // INSERT
            outPtr[1] = m;
            runCount = 1;
        }
        if (n > 0) {
            outPtr[@intCast(runCount * 2)] = 1; // DELETE
            outPtr[@intCast(runCount * 2 + 1)] = n;
            runCount += 1;
        }
        return runCount;
    }

    // --- Layout sizes ---
    const minNM: i32 = @min(n2, m2);
    var arenaCap: i32 = minNM * 4 + 16384;
    const ARENA_MAX: i32 = 16777216;
    if (arenaCap > ARENA_MAX) arenaCap = ARENA_MAX;
    const W: i32 = (m2 + 63) >> 6; // ceil(m2/64)
    // numHigh = ids with cntB > 128 present in a.
    var numHigh: i32 = 0;
    i = 0;
    while (i <= maxId) : (i += 1) {
        if (cntB[@intCast(i)] > 128 and cntA[@intCast(i)] > 0) numHigh += 1;
    }

    // --- CSR occurrence lists of B' per id, descending j ---
    i = 0;
    while (i < m2) : (i += 1) {
        cntBp[@intCast(bp[@intCast(i)])] += 1;
    }
    const occOff = alloc.alloc(i32, cntLen) catch return -2;
    const occCur = alloc.alloc(i32, cntLen) catch return -2;
    occOff[0] = 0;
    i = 0;
    while (i <= maxId) : (i += 1) {
        occOff[@intCast(i + 1)] = occOff[@intCast(i)] + cntBp[@intCast(i)];
    }
    @memcpy(occCur, occOff);
    const occ = alloc.alloc(i32, @intCast(m2)) catch return -2;
    var j: i32 = m2 - 1;
    while (j >= 0) : (j -= 1) {
        const id = bp[@intCast(j)];
        const k = occCur[@intCast(id)];
        occ[@intCast(k)] = j;
        occCur[@intCast(id)] = k + 1;
    }

    // --- Lower bound L_lb: LIS over unique-in-both + per-gap exact LCS ---
    const posB = alloc.alloc(i32, cntLen) catch return -2;
    @memset(posB, -1);
    j = 0;
    while (j < m2) : (j += 1) {
        const id = bp[@intCast(j)];
        if (cntB[@intCast(id)] == 1) posB[@intCast(id)] = j;
    }
    const anchorI = alloc.alloc(i32, @intCast(minNM + 1)) catch return -2;
    const anchorJ = alloc.alloc(i32, @intCast(minNM + 1)) catch return -2;
    var U: i32 = 0;
    i = 0;
    while (i < n2) : (i += 1) {
        const id = ap[@intCast(i)];
        if (cntA[@intCast(id)] == 1) {
            const jj = posB[@intCast(id)];
            if (jj != -1) {
                anchorI[@intCast(U)] = i;
                anchorJ[@intCast(U)] = jj;
                U += 1;
            }
        }
    }
    const lisTails = alloc.alloc(i32, @intCast(minNM + 2)) catch return -2;
    const lisTailIdx = alloc.alloc(i32, @intCast(minNM + 2)) catch return -2;
    const lisPrev = alloc.alloc(i32, @intCast(minNM + 1)) catch return -2;
    var lisLen: i32 = 0;
    var k2: i32 = 0;
    while (k2 < U) : (k2 += 1) {
        const jj = anchorJ[@intCast(k2)];
        var lo: i32 = 0;
        var hi: i32 = lisLen;
        while (lo < hi) {
            const mid = (lo + hi) >> 1;
            if (lisTails[@intCast(mid)] < jj) lo = mid + 1 else hi = mid;
        }
        if (lo > 0) {
            lisPrev[@intCast(k2)] = lisTailIdx[@intCast(lo - 1)];
        } else {
            lisPrev[@intCast(k2)] = -1;
        }
        lisTails[@intCast(lo)] = jj;
        lisTailIdx[@intCast(lo)] = k2;
        if (lo == lisLen) lisLen += 1;
    }
    const dpPrev = alloc.alloc(i32, @intCast(m2 + 1)) catch return -2;
    const dpCur = alloc.alloc(i32, @intCast(m2 + 1)) catch return -2;
    var Llb: i32 = lisLen;
    var iNext: i32 = n2;
    var jNext: i32 = m2;
    if (lisLen > 0) {
        k2 = lisTailIdx[@intCast(lisLen - 1)];
    } else {
        k2 = -1;
    }
    while (k2 != -1) {
        const ai = anchorI[@intCast(k2)];
        const bj = anchorJ[@intCast(k2)];
        const ga = iNext - ai - 1;
        const gb = jNext - bj - 1;
        if (ga > 0 and gb > 0) {
            if (@as(i64, @intCast(ga)) * @as(i64, @intCast(gb)) <= 100000) {
                Llb += gapLcs(ap, bp, ai, bj, ga, gb, dpPrev, dpCur);
            }
        }
        iNext = ai;
        jNext = bj;
        k2 = lisPrev[@intCast(k2)];
    }
    // Leading gap (-1,-1) -> (iNext, jNext).
    {
        const ga = iNext;
        const gb = jNext;
        if (ga > 0 and gb > 0) {
            if (@as(i64, @intCast(ga)) * @as(i64, @intCast(gb)) <= 100000) {
                Llb += gapLcs(ap, bp, -1, -1, ga, gb, dpPrev, dpCur);
            }
        }
    }
    const uUb: i32 = n2 - Llb;
    const vUb: i32 = m2 - Llb;

    // --- Masks for high-frequency ids (cntB > 128 and cntA > 0) ---
    const maskIdx = alloc.alloc(i32, cntLen) catch return -2;
    @memset(maskIdx, -1);
    var slot: i32 = 0;
    i = 0;
    while (i <= maxId) : (i += 1) {
        if (cntB[@intCast(i)] > 128 and cntA[@intCast(i)] > 0) {
            maskIdx[@intCast(i)] = slot;
            slot += 1;
        }
    }
    const masks = alloc.alloc(u64, @intCast(numHigh * W)) catch return -2;
    @memset(masks, 0);
    j = 0;
    while (j < m2) : (j += 1) {
        const id = bp[@intCast(j)];
        const sl = maskIdx[@intCast(id)];
        if (sl != -1) {
            const kk = sl * W + (j >> 6);
            masks[@intCast(kk)] |= @as(u64, 1) << @as(u6, @intCast(j & 63));
        }
    }

    // --- S, Fenwick, head, arena ---
    const S = alloc.alloc(u64, @intCast(W)) catch return -2;
    @memset(S, 0);
    const fenwick = alloc.alloc(i32, @intCast(W + 2)) catch return -2;
    @memset(fenwick, 0);
    const deltaArr = alloc.alloc(i32, @intCast(W)) catch return -2;
    const head = alloc.alloc(i32, @intCast(minNM + 2)) catch return -2;
    @memset(head, -1);
    const nodeI = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const nodeJ = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const nodePrev = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const pairs = alloc.alloc(i32, @intCast(2 * (minNM + 1))) catch return -2;
    var nodes: i32 = 0;
    var maxW: i32 = -1;

    // --- Banded Hybrid Bitset Theorem-L ---
    i = 0;
    while (i < n2) : (i += 1) {
        const id = ap[@intCast(i)];
        var jLo: i32 = i - uUb;
        if (jLo < 0) jLo = 0;
        var jHi: i32 = i + vUb;
        if (jHi > m2 - 1) jHi = m2 - 1;
        if (jLo <= jHi) {
            if (cntB[@intCast(id)] <= 128) {
                // ---- Path 1: low-frequency rows, direct bitset ops ----
                var jj: i32 = occOff[@intCast(id)];
                const jEnd: i32 = occOff[@intCast(id + 1)];
                while (jj < jEnd) {
                    const k = occ[@intCast(jj)];
                    if (k > jHi) {
                        jj += 1;
                        continue;
                    }
                    if (k < jLo) break;
                    const w: i32 = k >> 6;
                    const bit: i32 = k & 63;
                    const mm: u64 = @as(u64, 1) << @as(u6, @intCast(bit));
                    if (S[@intCast(w)] & mm != 0) {
                        jj += 1;
                        continue;
                    }
                    const r = fSum(fenwick, w) + popcnt(S[@intCast(w)] & (mm - 1)) + 1;
                    S[@intCast(w)] |= mm;
                    // maxW = highest word index in S with any 1-bit (only
                    // ever rises here; it may go stale-high when a bit is
                    // cleared above, which only costs a few extra scan
                    // loads, never correctness).
                    if (w > maxW) maxW = w;
                    const s = S[@intCast(w)];
                    var added: u64 = 0;
                    if (bit != 63) {
                        added = s & ~((@as(u64, 1) << @as(u6, @intCast(bit + 1))) - 1);
                    }
                    if (added != 0) {
                        S[@intCast(w)] ^= added & (0 -% added);
                    } else {
                        // w == maxW means this bit is the highest in S: no
                        // bit above it exists, so the scan would check only
                        // zero words. Skip it; otherwise scan only up to maxW.
                        if (w >= maxW) {
                            fAdd(fenwick, W, w, 1);
                        } else {
                            var x: i32 = w + 1;
                            while (x <= maxW and S[@intCast(x)] == 0) : (x += 1) {}
                            if (x > maxW) {
                                fAdd(fenwick, W, w, 1);
                            } else {
                                const sx = S[@intCast(x)];
                                S[@intCast(x)] ^= sx & (0 -% sx);
                                fAdd(fenwick, W, w, 1);
                                fAdd(fenwick, W, x, -1);
                            }
                        }
                    }
                    // Record node: same row keeps the smallest j (overwrite).
                    if (recordNode(head, nodeI, nodeJ, nodePrev, &nodes, arenaCap, r, i, k, true) != 0) return -5;
                    jj += 1;
                }
            } else {
                // ---- Path 2: high-frequency rows, banded CIP ----
                const sl = maskIdx[@intCast(id)];
                const wLo: i32 = jLo >> 6;
                const wHi: i32 = jHi >> 6;
                var dirtyLo: i32 = W;
                var dirtyHi: i32 = 0;
                var carry: u64 = undefined;
                var borrow: u64 = undefined;
                if (wLo == 0) {
                    carry = 1;
                    borrow = 0;
                } else {
                    carry = (S[@intCast(wLo - 1)] >> 63) & 1;
                    borrow = 1 ^ carry;
                }
                const maskBase: i32 = sl * W; // u64-word index into masks
                var basePop: i32 = fSum(fenwick, wLo);
                var w: i32 = wLo;
                while (w <= wHi) : (w += 1) {
                    var mm = masks[@intCast(maskBase + w)];
                    if (w == wLo) {
                        mm &= (@as(u64, 0) -% 1) << @as(u6, @intCast(jLo & 63));
                    }
                    if (w == wHi and (jHi & 63) != 63) {
                        mm &= (@as(u64, 1) << @as(u6, @intCast((jHi & 63) + 1))) - 1;
                    }
                    const s = S[@intCast(w)]; // OLD word
                    const uu = s | mm;
                    const shifted = (s << 1) | carry;
                    var borrowOut: u64 = if (uu < shifted) 1 else 0;
                    var sub = uu -% shifted;
                    if (sub < borrow) borrowOut = 1;
                    sub = sub -% borrow;
                    const sNew = uu & ~sub;
                    const carryOut = (s >> 63) & 1;
                    var added = sNew & ~s;
                    if (added != 0) {
                        while (added != 0) {
                            const lsb = added & (0 -% added);
                            const b: i32 = @intCast(@ctz(lsb));
                            const jj2 = (w << 6) + b;
                            const r = basePop + popcnt(s & ((@as(u64, 1) << @as(u6, @intCast(b))) - 1)) + 1;
                            // Ascending j: skip if this row already has a
                            // node at rank r (keep the first/smallest j).
                            if (recordNode(head, nodeI, nodeJ, nodePrev, &nodes, arenaCap, r, i, jj2, false) != 0) return -5;
                            added ^= lsb;
                        }
                    }
                    // Cold path: only when the word actually changed. When
                    // sNew == s the delta is 0 (the word stays out of the
                    // dirty range, so a stale deltaArr entry is never read),
                    // the S store is a no-op, and maxW cannot rise (s already
                    // has bits in this word, so w <= maxW). basePop below
                    // still needs popcnt(s) every word for later ranks.
                    if (sNew != s) {
                        const delta = popcnt(sNew) - popcnt(s);
                        deltaArr[@intCast(w)] = delta;
                        if (delta != 0) {
                            if (w < dirtyLo) dirtyLo = w;
                            if (w > dirtyHi) dirtyHi = w;
                        }
                        S[@intCast(w)] = sNew;
                        if (sNew != 0 and w > maxW) maxW = w;
                    } else {
                        // sNew == s, so delta is 0: overwrite deltaArr[w]
                        // with 0 so a stale non-zero delta from an earlier
                        // row is not re-applied by the applyLoop.
                        deltaArr[@intCast(w)] = 0;
                    }
                    basePop += popcnt(s); // advance by OLD word popcount
                    carry = carryOut;
                    borrow = borrowOut;
                }
                // No band-exit needed (proven no-op in the WAT): apply the
                // deferred Fenwick updates for the dirty range only.
                w = dirtyLo;
                while (w <= dirtyHi) : (w += 1) {
                    const delta = deltaArr[@intCast(w)];
                    if (delta != 0) fAdd(fenwick, W, w, delta);
                }
            }
        }
    }

    // L = popcount(S) = number of ranks.
    const L = fSum(fenwick, W);

    // --- Min-i backtracking: pairs (descending r, then reverse) ---
    var jBound: i32 = m2;
    var r: i32 = L;
    var k: i32 = 0; // pair count written
    while (r > 0) : (r -= 1) {
        var cur = head[@intCast(r)];
        var best: i32 = -1;
        while (cur != -1 and nodeJ[@intCast(cur)] < jBound) {
            best = cur;
            cur = nodePrev[@intCast(cur)];
        }
        if (best == -1) return -5; // should not happen; treat as fatal
        pairs[@intCast(k * 2)] = origA[@intCast(nodeI[@intCast(best)])];
        pairs[@intCast(k * 2 + 1)] = origB[@intCast(nodeJ[@intCast(best)])];
        jBound = nodeJ[@intCast(best)];
        k += 1;
    }
    // Reverse the pairs in place (now ascending rank order).
    i = 0;
    while (i < @divTrunc(k, 2)) : (i += 1) {
        const jj = k - 1 - i;
        const tmpI = pairs[@intCast(i * 2)];
        const tmpJ = pairs[@intCast(i * 2 + 1)];
        pairs[@intCast(i * 2)] = pairs[@intCast(jj * 2)];
        pairs[@intCast(i * 2 + 1)] = pairs[@intCast(jj * 2 + 1)];
        pairs[@intCast(jj * 2)] = tmpI;
        pairs[@intCast(jj * 2 + 1)] = tmpJ;
    }

    // --- Pairs -> merged runs, written FORWARD into outPtr, then reversed ---
    var runCount: i32 = 0;
    var oi: i32 = 0;
    var ni: i32 = 0;
    i = 0;
    while (i < k) : (i += 1) {
        const pa = pairs[@intCast(i * 2)]; // origA
        const pb = pairs[@intCast(i * 2 + 1)]; // origB
        // DELETE gap in a
        if (pa > oi) {
            if (runCount >= outPairs) return -4;
            if (runCount > 0 and outPtr[@intCast((runCount - 1) * 2)] == 1) {
                outPtr[@intCast((runCount - 1) * 2 + 1)] += pa - oi;
            } else {
                outPtr[@intCast(runCount * 2)] = 1;
                outPtr[@intCast(runCount * 2 + 1)] = pa - oi;
                runCount += 1;
            }
        }
        // INSERT gap in b
        if (pb > ni) {
            if (runCount >= outPairs) return -4;
            if (runCount > 0 and outPtr[@intCast((runCount - 1) * 2)] == 2) {
                outPtr[@intCast((runCount - 1) * 2 + 1)] += pb - ni;
            } else {
                outPtr[@intCast(runCount * 2)] = 2;
                outPtr[@intCast(runCount * 2 + 1)] = pb - ni;
                runCount += 1;
            }
        }
        // KEEP 1
        if (runCount >= outPairs) return -4;
        if (runCount > 0 and outPtr[@intCast((runCount - 1) * 2)] == 0) {
            outPtr[@intCast((runCount - 1) * 2 + 1)] += 1;
        } else {
            outPtr[@intCast(runCount * 2)] = 0;
            outPtr[@intCast(runCount * 2 + 1)] = 1;
            runCount += 1;
        }
        oi = pa + 1;
        ni = pb + 1;
    }
    // Tail gaps.
    if (n > oi) {
        if (runCount >= outPairs) return -4;
        if (runCount > 0 and outPtr[@intCast((runCount - 1) * 2)] == 1) {
            outPtr[@intCast((runCount - 1) * 2 + 1)] += n - oi;
        } else {
            outPtr[@intCast(runCount * 2)] = 1;
            outPtr[@intCast(runCount * 2 + 1)] = n - oi;
            runCount += 1;
        }
    }
    if (m > ni) {
        if (runCount >= outPairs) return -4;
        if (runCount > 0 and outPtr[@intCast((runCount - 1) * 2)] == 2) {
            outPtr[@intCast((runCount - 1) * 2 + 1)] += m - ni;
        } else {
            outPtr[@intCast(runCount * 2)] = 2;
            outPtr[@intCast(runCount * 2 + 1)] = m - ni;
            runCount += 1;
        }
    }
    // Reverse the runs in place so the caller (which reverses again) gets
    // chronological order — same convention as the WAT.
    i = 0;
    while (i < @divTrunc(runCount, 2)) : (i += 1) {
        const jj = runCount - 1 - i;
        const tmpK = outPtr[@intCast(i * 2)];
        const tmpC = outPtr[@intCast(i * 2 + 1)];
        outPtr[@intCast(i * 2)] = outPtr[@intCast(jj * 2)];
        outPtr[@intCast(i * 2 + 1)] = outPtr[@intCast(jj * 2 + 1)];
        outPtr[@intCast(jj * 2)] = tmpK;
        outPtr[@intCast(jj * 2 + 1)] = tmpC;
    }
    return runCount;
}

// ---- Direct-JSON streaming (processAll) ----
//
// processAll(inPtr, inLen, outPtr, outCap) -> i32
//   Reads the raw makefun input JSON at inPtr (a top-level array of
//   {"id": ..., "input": {"old": ..., "new": ...}}), runs the full
//   prepare -> solve -> buildPatch pipeline per case in-module, and writes
//   the complete answers.json bytes (a JSON array of patch strings) to
//   outPtr. Returns the output byte length, or a negative error code
//   (-1 output too small, -2 alloc, -3 malformed JSON; prepare/solve/
//   buildPatch codes are propagated as-is). The host falls back to the
//   per-case fusedPatch path on any error, so processAll only has to be
//   right on well-formed makefun input, never heroic on garbage.
//
//   The host does no JSON work: it reads the file straight into WASM
//   memory and writes the returned bytes straight out. No JSON.parse /
//   stringify, no TextEncoder/TextDecoder, no ESM in the hot path.
//
//   WTF-8: JSON \uXXXX escapes decode to UTF-8; a lone surrogate is kept
//   as its 3-byte CESU-8 form (ED A0 80..ED BF BF), which is distinct from
//   U+FFFD and from every valid UTF-8 sequence, so lines that differ only
//   in a lone surrogate stay distinct (TextEncoder would collapse them
//   all to U+FFFD — Gemini blocker #5). On output those bytes are
//   re-escaped as \udXXX, so the emitted JSON parses back to the same
//   lone surrogate — identical to what JSON.stringify produces for the
//   reference. Strings are decoded in place (decoded length is never
//   longer than the encoded length), so no extra copy is needed.

const Span = struct { ptr: [*]const u8, len: u32 };

fn hexVal(c: u8) ?u16 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

// Reads 4 hex digits at *p, advancing *p past them.
fn readHex4(p: *[*]u8, end: [*]u8) ?u16 {
    if (@intFromPtr(p.*) + 4 > @intFromPtr(end)) return null;
    var v: u16 = 0;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const d = hexVal(p.*[i]) orelse return null;
        v = (v << 4) | d;
    }
    p.* += 4;
    return v;
}

// Peeks 4 hex digits at p without advancing.
fn peekHex4(p: [*]u8, end: [*]u8) ?u16 {
    if (@intFromPtr(p) + 4 > @intFromPtr(end)) return null;
    var v: u16 = 0;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const d = hexVal(p[i]) orelse return null;
        v = (v << 4) | d;
    }
    return v;
}

// UTF-8 encoding of a code point (1-4 bytes). For a lone surrogate unit
// this yields its 3-byte WTF-8/CESU-8 form, which is what we want.
fn utf8Encode(cp: u32, dst: [*]u8) usize {
    if (cp < 0x80) {
        dst[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        dst[0] = @intCast(0xC0 | (cp >> 6));
        dst[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        dst[0] = @intCast(0xE0 | (cp >> 12));
        dst[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        dst[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    } else {
        dst[0] = @intCast(0xF0 | (cp >> 18));
        dst[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        dst[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        dst[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
}

// Position of the next '"' or '\' at or after p (or end when there is none).
// SIMD: 16 bytes at a time, same movemask idiom as splitLines.
fn findSpecial(p: [*]u8, end: [*]u8) [*]u8 {
    const q: @Vector(16, u8) = @splat('"');
    const bs: @Vector(16, u8) = @splat('\\');
    var i = p;
    while (@intFromPtr(i) + 16 <= @intFromPtr(end)) {
        const chunk = loadVec16(i);
        const m: u16 = @bitCast((chunk == q) | (chunk == bs));
        if (m != 0) return i + @ctz(m);
        i += 16;
    }
    while (@intFromPtr(i) < @intFromPtr(end)) {
        if (i[0] == '"' or i[0] == '\\') return i;
        i += 1;
    }
    return end;
}

const Parser = struct {
    cur: [*]u8,
    end: [*]u8,

    fn skipWs(self: *Parser) void {
        while (@intFromPtr(self.cur) < @intFromPtr(self.end)) {
            const c = self.cur[0];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.cur += 1;
            } else break;
        }
    }

    fn expect(self: *Parser, c: u8) bool {
        self.skipWs();
        if (@intFromPtr(self.cur) >= @intFromPtr(self.end) or self.cur[0] != c) return false;
        self.cur += 1;
        return true;
    }

    // Skips any JSON value (string / object / array / number / literal).
    fn skipValue(self: *Parser) bool {
        self.skipWs();
        if (@intFromPtr(self.cur) >= @intFromPtr(self.end)) return false;
        const c = self.cur[0];
        switch (c) {
            '"' => {
                self.cur += 1;
                while (@intFromPtr(self.cur) < @intFromPtr(self.end)) {
                    const ch = self.cur[0];
                    if (ch == '\\') {
                        if (@intFromPtr(self.cur) + 1 >= @intFromPtr(self.end)) return false;
                        self.cur += 2;
                    } else if (ch == '"') {
                        self.cur += 1;
                        return true;
                    } else {
                        self.cur += 1;
                    }
                }
                return false;
            },
            '{' => {
                self.cur += 1;
                var first = true;
                while (true) {
                    self.skipWs();
                    if (@intFromPtr(self.cur) >= @intFromPtr(self.end)) return false;
                    if (self.cur[0] == '}') {
                        self.cur += 1;
                        return true;
                    }
                    if (!first) {
                        if (!self.expect(',')) return false;
                        self.skipWs();
                    }
                    first = false;
                    if (!self.skipValue()) return false;
                    if (!self.expect(':')) return false;
                    if (!self.skipValue()) return false;
                }
            },
            '[' => {
                self.cur += 1;
                var first = true;
                while (true) {
                    self.skipWs();
                    if (@intFromPtr(self.cur) >= @intFromPtr(self.end)) return false;
                    if (self.cur[0] == ']') {
                        self.cur += 1;
                        return true;
                    }
                    if (!first) {
                        if (!self.expect(',')) return false;
                        self.skipWs();
                    }
                    first = false;
                    if (!self.skipValue()) return false;
                }
            },
            else => {
                // number / true / false / null: scan to a delimiter.
                while (@intFromPtr(self.cur) < @intFromPtr(self.end)) {
                    const ch = self.cur[0];
                    if (ch == ',' or ch == '}' or ch == ']' or ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') break;
                    self.cur += 1;
                }
                return true;
            },
        }
    }

    // Decodes a JSON string in place. self.cur must point at the opening
    // '"' on entry. Returns the decoded span (starting right after the
    // opening quote, in the same buffer) and leaves self.cur just past the
    // closing '"'. Returns null on malformed input.
    fn decodeString(self: *Parser) ?Span {
        if (@intFromPtr(self.cur) >= @intFromPtr(self.end) or self.cur[0] != '"') return null;
        const contentStart = self.cur + 1;
        var dst = contentStart;
        var src = contentStart;
        while (true) {
            const sp = findSpecial(src, self.end);
            const runLen = @intFromPtr(sp) - @intFromPtr(src);
            @memcpy(dst[0..runLen], src[0..runLen]);
            dst += runLen;
            src = sp;
            if (@intFromPtr(src) >= @intFromPtr(self.end)) return null;
            if (src[0] == '"') {
                self.cur = src + 1;
                return .{ .ptr = contentStart, .len = @intCast(@intFromPtr(dst) - @intFromPtr(contentStart)) };
            }
            // Escape: src[0] == '\\'.
            src += 1;
            if (@intFromPtr(src) >= @intFromPtr(self.end)) return null;
            const e = src[0];
            src += 1;
            switch (e) {
                '"' => { dst[0] = '"'; dst += 1; },
                '\\' => { dst[0] = '\\'; dst += 1; },
                '/' => { dst[0] = '/'; dst += 1; },
                'b' => { dst[0] = 0x08; dst += 1; },
                'f' => { dst[0] = 0x0C; dst += 1; },
                'n' => { dst[0] = 0x0A; dst += 1; },
                'r' => { dst[0] = 0x0D; dst += 1; },
                't' => { dst[0] = 0x09; dst += 1; },
                'u' => {
                    const cp = readHex4(&src, self.end) orelse return null;
                    if (cp >= 0xD800 and cp <= 0xDBFF) {
                        // High surrogate: pair with a following low
                        // surrogate when one is there; otherwise keep the
                        // lone unit (WTF-8) and leave the next escape
                        // unconsumed.
                        if (@intFromPtr(src) + 6 <= @intFromPtr(self.end) and src[0] == '\\' and src[1] == 'u') {
                            if (peekHex4(src + 2, self.end)) |lo| {
                                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                                    src += 6;
                                    const cpoint: u32 = 0x10000 + (@as(u32, cp - 0xD800) << 10) + @as(u32, lo - 0xDC00);
                                    dst += utf8Encode(cpoint, dst);
                                    continue;
                                }
                            }
                        }
                        dst += utf8Encode(cp, dst);
                    } else {
                        // BMP code point, or a lone low surrogate (which
                        // utf8Encode renders as its WTF-8 form).
                        dst += utf8Encode(cp, dst);
                    }
                },
                else => return null,
            }
        }
    }
};

// Number of lines splitLines would produce for this byte range.
fn countLines(s: Span) u32 {
    var count: u32 = 0;
    var i: usize = 0;
    const nl: @Vector(16, u8) = @splat('\n');
    while (i + 16 <= s.len) : (i += 16) {
        const chunk = loadVec16(s.ptr + i);
        const m: u16 = @bitCast(chunk == nl);
        count += @as(u32, @popCount(m));
    }
    while (i < s.len) : (i += 1) {
        if (s.ptr[i] == '\n') count += 1;
    }
    if (s.len > 0 and s.ptr[s.len - 1] != '\n') count += 1;
    return count;
}

fn hexDigit(d: u32) u8 {
    return if (d < 10) @intCast('0' + d) else @intCast('a' + d - 10);
}

// Appends a JSON string literal (quotes + escapes) for the given bytes.
// Follows JSON.stringify exactly: only " \ and control chars are escaped
// (\b \f \n \r \t, the rest as \u00XX, lowercase hex). WTF-8 lone
// surrogates (ED A0 80..ED BF BF) are re-escaped as \udXXX, so the emitted
// JSON parses back to the same lone surrogate.
fn emitJsonString(w: *Writer, bytes: []const u8) bool {
    if (!w.putByte('"')) return false;
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        switch (c) {
            '"' => { if (!w.put("\\\"")) return false; i += 1; },
            '\\' => { if (!w.put("\\\\")) return false; i += 1; },
            0x08 => { if (!w.put("\\b")) return false; i += 1; },
            0x09 => { if (!w.put("\\t")) return false; i += 1; },
            0x0A => { if (!w.put("\\n")) return false; i += 1; },
            0x0C => { if (!w.put("\\f")) return false; i += 1; },
            0x0D => { if (!w.put("\\r")) return false; i += 1; },
            0xED => {
                if (i + 2 < bytes.len and bytes[i + 1] >= 0xA0 and bytes[i + 1] <= 0xBF and
                    bytes[i + 2] >= 0x80 and bytes[i + 2] <= 0xBF)
                {
                    const s: u32 = 0xD000 | (@as(u32, bytes[i + 1] & 0x3F) << 6) | @as(u32, bytes[i + 2] & 0x3F);
                    if (!w.put("\\u")) return false;
                    if (!w.putByte('d')) return false;
                    if (!w.putByte(hexDigit((s >> 8) & 0xF))) return false;
                    if (!w.putByte(hexDigit((s >> 4) & 0xF))) return false;
                    if (!w.putByte(hexDigit(s & 0xF))) return false;
                    i += 3;
                } else {
                    if (!w.putByte(c)) return false;
                    i += 1;
                }
            },
            else => {
                if (c < 0x20) {
                    if (!w.put("\\u00")) return false;
                    if (!w.putByte(hexDigit(@as(u32, c >> 4)))) return false;
                    if (!w.putByte(hexDigit(@as(u32, c & 0xF)))) return false;
                    i += 1;
                } else {
                    if (!w.putByte(c)) return false;
                    i += 1;
                }
            },
        }
    }
    if (!w.putByte('"')) return false;
    return true;
}

export fn processAll(inPtr: [*]u8, inLen: u32, outPtr: [*]u8, outCap: u32) i32 {
    // The bump heap must stay below the input region (the decoded texts
    // live inside it, and the output follows it); without this bound the
    // heap could overwrite the JSON we are still parsing.
    g_limit = @intFromPtr(inPtr);
    const inEnd = inPtr + inLen;
    var p = Parser{ .cur = inPtr, .end = inEnd };
    var w = Writer{ .ptr = outPtr, .cap = outCap };
    if (!w.putByte('[')) return -1;
    if (!p.expect('[')) return -3;
    var caseIndex: u32 = 0;
    var first = true;
    while (true) {
        p.skipWs();
        if (@intFromPtr(p.cur) >= @intFromPtr(p.end)) return -3;
        if (p.cur[0] == ']') {
            p.cur += 1;
            break;
        }
        if (!first) {
            if (!p.expect(',')) return -3;
            p.skipWs();
        }
        first = false;
        if (!p.expect('{')) return -3;
        var oldSpan: ?Span = null;
        var newSpan: ?Span = null;
        var firstKey = true;
        while (true) {
            p.skipWs();
            if (@intFromPtr(p.cur) >= @intFromPtr(p.end)) return -3;
            if (p.cur[0] == '}') {
                p.cur += 1;
                break;
            }
            if (!firstKey) {
                if (!p.expect(',')) return -3;
                p.skipWs();
            }
            firstKey = false;
            const key = p.decodeString() orelse return -3;
            if (!p.expect(':')) return -3;
            if (key.len == 5 and std.mem.eql(u8, key.ptr[0..key.len], "input")) {
                if (!p.expect('{')) return -3;
                var firstInner = true;
                while (true) {
                    p.skipWs();
                    if (@intFromPtr(p.cur) >= @intFromPtr(p.end)) return -3;
                    if (p.cur[0] == '}') {
                        p.cur += 1;
                        break;
                    }
                    if (!firstInner) {
                        if (!p.expect(',')) return -3;
                        p.skipWs();
                    }
                    firstInner = false;
                    const ikey = p.decodeString() orelse return -3;
                    if (!p.expect(':')) return -3;
                    if (ikey.len == 3 and std.mem.eql(u8, ikey.ptr[0..3], "old")) {
                        oldSpan = p.decodeString() orelse return -3;
                    } else if (ikey.len == 3 and std.mem.eql(u8, ikey.ptr[0..3], "new")) {
                        newSpan = p.decodeString() orelse return -3;
                    } else {
                        if (!p.skipValue()) return -3;
                    }
                }
            } else {
                if (!p.skipValue()) return -3;
            }
        }
        const oldS = oldSpan orelse return -3;
        const newS = newSpan orelse return -3;
        if (caseIndex > 0) {
            if (!w.putByte(',')) return -1;
        }
        // Identical texts: header-only patch, no split/intern needed.
        if (oldS.len == newS.len and bytesEql(oldS.ptr[0..oldS.len], newS.ptr[0..newS.len])) {
            const nLines = countLines(oldS);
            var hdr: [128]u8 = undefined;
            var hb = Writer{ .ptr = &hdr, .cap = 128 };
            if (!hb.put("makefun-diff/1 old=")) return -1;
            if (!hb.putU32(nLines)) return -1;
            if (!hb.put(" new=")) return -1;
            if (!hb.putU32(nLines)) return -1;
            if (!hb.put(" hunks=0 deleted=0 inserted=0\n")) return -1;
            if (!emitJsonString(&w, hdr[0..hb.pos])) return -1;
            caseIndex += 1;
            continue;
        }
        // Full pipeline for this case.
        beginCase();
        const nLines = countLines(oldS);
        const mLines = countLines(newS);
        const hdrBuf = bumpAlloc(24, 4) orelse return -2;
        const hdrPtr: [*]i32 = @ptrCast(@alignCast(hdrBuf));
        const idsBytes = (@as(usize, nLines) + @as(usize, mLines)) * 4;
        const idsBuf = bumpAlloc(idsBytes, 4) orelse return -2;
        const idsPtr: [*]i32 = @ptrCast(@alignCast(idsBuf));
        const rc = prepare(oldS.ptr, oldS.len, newS.ptr, newS.len, hdrPtr, idsPtr);
        if (rc != 0) return rc;
        const n2: i32 = hdrPtr[4];
        const m2: i32 = hdrPtr[5];
        const outPairs: i32 = 2 * (n2 + m2) + 16;
        const runsBuf = bumpAlloc(@as(usize, @intCast(outPairs)) * 8, 4) orelse return -2;
        const runsPtr: [*]i32 = @ptrCast(@alignCast(runsBuf));
        const wrc = solve(idsPtr, idsPtr + @as(usize, @intCast(n2)), n2, m2, runsPtr, 0, outPairs);
        if (wrc < 0) return wrc;
        const patchCap: u32 = oldS.len + newS.len + 1024 * 1024;
        const patchBuf = bumpAlloc(patchCap, 1) orelse return -2;
        const plen = buildPatch(runsPtr, @intCast(wrc), patchBuf, patchCap);
        if (plen < 0) return plen;
        if (!emitJsonString(&w, patchBuf[0..@intCast(plen)])) return -1;
        caseIndex += 1;
    }
    if (!w.putByte(']')) return -1;
    return @intCast(w.pos);
}
