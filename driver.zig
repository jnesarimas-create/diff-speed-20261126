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
    const end = std.math.add(usize, aligned, n) catch return null;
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
    g_prepValid = false;
    g_raw = false;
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
        const end = std.math.add(usize, @intFromPtr(buf.ptr), new_len) catch return false;
        // Never cross the host-set limit (the I/O buffer base): the top
        // block's in-place growth would otherwise silently overwrite the
        // inputs placed at a fixed high offset.
        if (g_limit != 0 and end > g_limit) return false;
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
// except possibly for the last line of a text. hash is the FNV-1a lineHash
// (computed by splitLines, or streamed by the JSON decoder in LineAcc),
// so prepare() never re-hashes a line it already has.
//
// Raw-JSON fast path (Rev 9): when the case is raw (g_raw), ptr/len are
// the RAW JSON slices (escapes not decoded) and bit 31 of len says whether
// the line ends with a trailing '\n' escape. Raw slices are only
// comparable with raw slices: the decode map is injective on standard
// escapes only (\/ and \u would break it — '/' and 0x0A are also
// reachable as literals), so processAll uses the raw path for a case only
// when BOTH old and new are canonical, and re-decodes the raw side when
// exactly one is. For decoded lines the bytes end with a literal 0x0A
// when the line ends with a newline, so the nl bit is redundant there and
// stays clear. Rev 10: 16 bytes (was 24) — nl is bit 31 of len, and the
// per-line raw flag is now the per-case g_raw below.
const Line = struct {
    ptr: [*]const u8,
    len: u32, // byte length in low 31 bits; bit 31 = nl (raw lines only)
    hash: u64 = 0,

    fn byteLen(self: Line) u32 {
        return self.len & 0x7fff_ffff;
    }
    fn isNl(self: Line) bool {
        return self.len & 0x8000_0000 != 0;
    }
};

// Per-case raw flag (Rev 10): the JSON decoder records raw line slices
// for a case only when BOTH old and new decode raw (processAll enforces
// the all-or-nothing rule), so one flag per case replaces the per-line
// raw bit. Set by processAll before buildPatchJson; false in the direct
// prepare() path. beginCase() clears it.
var g_raw: bool = false;

fn lineEql(a: Line, b: Line) bool {
    if (a.byteLen() != b.byteLen()) return false;
    return bytesEql(a.ptr[0..a.byteLen()], b.ptr[0..b.byteLen()]);
}

fn lineHash(l: Line) u64 {
    // FNV-1a over u64 words (8 bytes at a time): ~8x fewer iterations
    // than byte-at-a-time FNV, and a few lines of code (Wyhash pulled in
    // ~570 KiB of std lib). The length is mixed in at the END (not
    // seeded at the start) so the same hash can be accumulated
    // incrementally while a line streams through the JSON decoder
    // (HashFeed below); the two computations are bit-identical.
    const bytes = l.ptr[0..l.byteLen()];
    var h: u64 = 0xcbf29ce484222325;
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
    h ^= @as(u64, l.byteLen());
    h *%= 0x100000001b3;
    return h;
}

// Incremental lineHash: feeds decoded bytes as they arrive (in runs of
// any length) and finalises with the line length. Produces exactly
// lineHash() for the same bytes, so the JSON decoder can hash each line
// while it decodes it instead of re-reading the line later.
const HashFeed = struct {
    h: u64 = 0xcbf29ce484222325,
    pend: u64 = 0,
    pend_n: u32 = 0,

    fn feed(self: *HashFeed, bytes: []const u8) void {
        var i: usize = 0;
        while (self.pend_n < 8 and i < bytes.len) : (i += 1) {
            self.pend |= @as(u64, bytes[i]) << @intCast(self.pend_n * 8);
            self.pend_n += 1;
        }
        if (self.pend_n == 8) {
            self.h ^= self.pend;
            self.h *%= 0x100000001b3;
            self.pend = 0;
            self.pend_n = 0;
        }
        while (i + 8 <= bytes.len) : (i += 8) {
            self.h ^= std.mem.readInt(u64, bytes[i..][0..8], .little);
            self.h *%= 0x100000001b3;
        }
        while (i < bytes.len) : (i += 1) {
            self.pend |= @as(u64, bytes[i]) << @intCast(self.pend_n * 8);
            self.pend_n += 1;
        }
    }

    fn finish(self: *const HashFeed, len: u32) u64 {
        var h = self.h;
        h ^= self.pend;
        h *%= 0x100000001b3;
        h ^= @as(u64, len);
        h *%= 0x100000001b3;
        return h;
    }

    fn reset(self: *HashFeed) void {
        self.* = .{};
    }
};

// Accumulates the lines of one decoded JSON string (plus each line's
// incremental hash) while decodeString() scans it. The caller passes a
// non-null LineAcc for "old"/"new" values; keys decode with null.
// ONE pre-sized array of Line records (ptr, len, hash inline): the old
// two-array form (lines + hashes) interleaved its growth on the bump
// allocator's top block, so every append to one array forced the other
// to reallocate + copy + leak (~55 cycles/case, ~4 MiB of headroom).
// A single array grows in place (it is always the top block) and never
// leaks; capHint pre-sizes it for practice-like inputs.
const LineAcc = struct {
    alloc: std.mem.Allocator,
    recs: std.ArrayListUnmanaged(Line) = .{},
    feed: HashFeed = .{},
    lineStart: [*]const u8 = undefined,
    capHint: usize = 32768,
    // Rev 9: true when the string was decoded by the zero-copy raw fast
    // path (records are raw JSON slices). processAll uses it to enforce
    // the all-or-nothing-per-case rule for raw vs decoded lines.
    raw: bool = false,

    fn startString(self: *LineAcc, start: [*]const u8) !void {
        self.feed.reset();
        self.lineStart = start;
        if (self.recs.capacity == 0) {
            try self.recs.ensureTotalCapacity(self.alloc, self.capHint);
        }
    }

    fn feedBytes(self: *LineAcc, bytes: []const u8) void {
        self.feed.feed(bytes);
    }

    // Records the line [lineStart, dst) once its trailing '\n' has been
    // written (dst is just past it).
    fn endLine(self: *LineAcc, dst: [*]const u8) !void {
        const len: u32 = @intCast(@intFromPtr(dst) - @intFromPtr(self.lineStart));
        const h = self.feed.finish(len);
        try self.recs.append(self.alloc, .{ .ptr = self.lineStart, .len = len, .hash = h });
        self.feed.reset();
        self.lineStart = dst;
    }

    // Records a trailing partial line (no '\n') at the closing quote.
    fn endString(self: *LineAcc, dst: [*]const u8) !void {
        if (@intFromPtr(dst) > @intFromPtr(self.lineStart)) {
            try self.endLine(dst);
        }
    }
};

// ---- Intern table: B-only, 16-byte slots, linear probing ----
// One slot per distinct B middle line. Empty is marked by a separate
// gens[] byte array (1 = occupied this case, 0 = empty), memset to 0
// per case: a 64 KiB gens memset instead of a 2 MiB slot memset, and a
// slot is only ever read after its gens entry was set by an insert in
// this case, so stale bump bytes are never mistaken for entries (and a
// probe can never loop forever). For A misses the probe touches only
// gens (L2-resident) and never the slot. firstB (a B middle index where
// this id occurs, the first) lives in the parallel firstBs array, used
// by the A-side sync predictor. Only B is inserted; A is probed
// read-only, and an A line that misses gets a fresh id (never stored):
// it has cntB == 0, so the engine drops it exactly as it would a stored
// zero-match id. Rev 10: 16-byte slots (firstB moved out) — no slot ever
// straddles a 64-byte cache line, and the table is ~20% smaller.

const Slot = struct {
    hash: u32, // tag (high 32 bits of the finalised hash)
    ptr: u32, // line bytes in the input buffer
    len: u32,
    id: i32,
};

const SlotTable = struct {
    slots: []Slot,
    mask: u32,
    next: i32,
    gens: []u8,
    firstBs: []u32, // parallel to slots: first B middle index per slot

    fn init(alloc: std.mem.Allocator, cap: u32) !SlotTable {
        const slots = try alloc.alloc(Slot, cap);
        const gens = try alloc.alloc(u8, cap);
        const firstBs = try alloc.alloc(u32, cap);
        // Only the 1-byte-per-slot gens array is zeroed (64 KiB for a
        // 64k table): the slots themselves are never zeroed and never
        // read unless gens says occupied this case.
        @memset(gens, 0);
        return .{ .slots = slots, .mask = cap - 1, .next = 0, .gens = gens, .firstBs = firstBs };
    }

    // firstB for a slot returned by findSlotH (index via pointer arithmetic).
    fn firstBOf(self: *SlotTable, s: *Slot) u32 {
        const idx = (@intFromPtr(s) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot);
        return self.firstBs[idx];
    }

    // Murmur-style finalizer: avalanches the weak low bits of FNV-1a.
    fn finalizer(h: u64) u64 {
        var x = h;
        x ^= x >> 33;
        x *%= 0xff51afd7ed558ccd;
        x ^= x >> 33;
        return x;
    }

    // Caller guarantees s is occupied this case (the probe loop checks
    // gens before calling this). Tag + len first, then the full bytesEql.
    fn slotMatches(s: *const Slot, tag: u32, l: Line) bool {
        if (s.hash != tag or s.len != l.byteLen()) return false;
        const p: [*]const u8 = @ptrFromInt(@as(usize, s.ptr));
        return bytesEql(p[0..s.len], l.ptr[0..l.byteLen()]);
    }

    fn slotId(s: *const Slot) i32 {
        return s.id;
    }

    // Read-only probe: the slot for l, or null when l is not in the table.
    fn findSlotH(self: *SlotTable, l: Line, fnv: u64) ?*Slot {
        const h = finalizer(fnv);
        const tag: u32 = @intCast(h >> 32);
        var idx: u32 = @intCast(h & self.mask);
        while (true) {
            if (self.gens[idx] == 0) return null;
            const s = &self.slots[idx];
            if (slotMatches(s, tag, l)) return s;
            idx = (idx + 1) & self.mask;
        }
    }

    // Insert l if absent; returns its id either way. firstB is the B
    // middle index of this occurrence (stored only on creation, so it is
    // the FIRST occurrence).
    fn insertH(self: *SlotTable, l: Line, fnv: u64, firstB: u32) i32 {
        const h = finalizer(fnv);
        const tag: u32 = @intCast(h >> 32);
        var idx: u32 = @intCast(h & self.mask);
        while (true) {
            if (self.gens[idx] == 0) {
                const id = self.next;
                self.next += 1;
                self.gens[idx] = 1;
                self.firstBs[idx] = firstB;
                self.slots[idx] = .{
                    .hash = tag,
                    .ptr = @intCast(@intFromPtr(l.ptr)),
                    .len = l.byteLen(),
                    .id = id,
                };
                return id;
            }
            const s = &self.slots[idx];
            if (slotMatches(s, tag, l)) return slotId(s);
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

// Fused prepare -> solve handoff (Step 3): prepare() already computes the
// counts and the zero-match-filtered arrays while interning, so solve()
// can skip its phase 0 when it is called on the exact id arrays prepare()
// just wrote. The token (id-array pointers + middle lengths) guards
// against stale reuse; beginCase() clears the flag, and solve() falls
// back to its own phase 0 whenever the token does not match (direct
// solve() calls from test-engine-zig / wasmRuns take that path).
var g_prepValid: bool = false;
var g_prepAptr: usize = 0;
var g_prepBptr: usize = 0;
var g_prepN: i32 = 0;
var g_prepM: i32 = 0;
var g_ap: []i32 = &.{};
var g_bp: []i32 = &.{};
var g_origA: []i32 = &.{};
var g_origB: []i32 = &.{};
var g_cntB: []i32 = &.{};
var g_cntA: []i32 = &.{};
var g_maxId: i32 = -1;
var g_n2f: i32 = 0;
var g_m2f: i32 = 0;

// Total DP-cell budget for gapLcs across one solve() call (Rev 10).
// Reset at the top of solve().
var g_gapBudget: i32 = 150000;

// Split a byte range into lines the way tokenize() does: one line per '\n'
// (the '\n' stays with the line), plus one more when a non-empty text does
// not end in one. Single SIMD pass: 16 bytes at a time, no pre-count.
fn splitLines(alloc: std.mem.Allocator, ptr: [*]const u8, len: u32) ![]Line {
    var lines: std.ArrayListUnmanaged(Line) = .{};
    // Heuristic pre-size: len/16 + 64 covers typical texts (average line
    // >= 16 bytes); the list grows on demand for newline-dense texts.
    // A single array (not two interleaved ones) grows in place on the
    // bump allocator's top block, so it never leaks.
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
            try lines.append(alloc, lineWithHash(ptr + start, nlPos + 1 - start));
            start = nlPos + 1;
            mask &= mask - 1;
        }
    }
    while (i < len) : (i += 1) {
        if (ptr[i] == '\n') {
            try lines.append(alloc, lineWithHash(ptr + start, i + 1 - start));
            start = i + 1;
        }
    }
    if (start < len) {
        try lines.append(alloc, lineWithHash(ptr + start, len - start));
    }
    return lines.toOwnedSlice(alloc);
}

// A Line with its FNV-1a hash filled in (for splitLines; the JSON decoder
// streams the hash instead).
fn lineWithHash(ptr: [*]const u8, len: u32) Line {
    const l = Line{ .ptr = ptr, .len = len };
    return .{ .ptr = ptr, .len = len, .hash = lineHash(l) };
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
    g_raw = false;
    const a = splitLines(alloc, oldPtr, oldLen) catch return -2;
    const b = splitLines(alloc, newPtr, newLen) catch return -2;
    return prepareFromLines(a, b, hdrPtr, idsPtr, true);
}

// Intern + counts + zero-match filter, fused into the intern loops.
// a/b are the line arrays (full texts; prefix/suffix are stripped here).
// Line.hash is the FNV hash (streamed by the JSON decoder or computed by
// splitLines), so no line is ever re-hashed. Writes the 6-word header and
// the middle id arrays (a then b) to hdrPtr/idsPtr, exactly as prepare()
// always has — except when writeAIds is false (the processAll path), the
// A-side id writes are skipped: solve() in the fused path reads g_ap/g_bp
// (not the raw A ids), and the B-side ids ARE still written (the sync
// predictor reads them). Also hands solve() the counts and the filtered
// arrays via the g_prep* globals, so solve() can skip its phase 0 for
// these exact id arrays.
fn prepareFromLines(
    a: []const Line,
    b: []const Line,
    hdrPtr: [*]i32,
    idsPtr: [*]i32,
    writeAIds: bool,
) i32 {
    const alloc = bumpAllocator();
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
    // Rev 10: no middle lines on one side — no intern, no counts, no
    // table. solve() handles n2 == 0 || m2 == 0 itself (DELETE/INSERT
    // runs) and never reads the counts; buildPatch only needs the
    // globals below, so set them exactly as the normal path does.
    if (n2 == 0 or m2 == 0) {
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
        g_ap = &.{};
        g_bp = &.{};
        g_origA = &.{};
        g_origB = &.{};
        g_cntB = &.{};
        g_cntA = &.{};
        g_maxId = -1;
        g_n2f = 0;
        g_m2f = 0;
        g_prepAptr = @intFromPtr(idsPtr);
        g_prepBptr = @intFromPtr(idsPtr) + @as(usize, n2) * 4;
        g_prepN = @intCast(n2);
        g_prepM = @intCast(m2);
        g_prepValid = true;
        return 0;
    }
    // Counts + filtered arrays, fused into the intern loops below.
    // cntLen bound: every id is either a B id (< m2 distinct) or a fresh
    // A-miss id (< m2 + n2), so n2 + m2 + 2 covers all of them.
    // Rev 10: in the fused path (writeAIds=false) the counts are only
    // ever indexed by B ids (< distinctB <= m2), so m2 + 2 covers them;
    // the direct path keeps n2 + m2 + 2 (A-miss fresh ids are written to
    // idsPtr there).
    const cntLen: usize = if (writeAIds) @as(usize, n2) + @as(usize, m2) + 2 else @as(usize, m2) + 2;
    const cntB = alloc.alloc(i32, cntLen) catch return -2;
    const cntA = alloc.alloc(i32, cntLen) catch return -2;
    @memset(cntB, 0);
    @memset(cntA, 0);
    const ap = alloc.alloc(i32, @intCast(n2)) catch return -2;
    const origA = alloc.alloc(i32, @intCast(n2)) catch return -2;
    const bp = alloc.alloc(i32, @intCast(m2)) catch return -2;
    const origB = alloc.alloc(i32, @intCast(m2)) catch return -2;
    var maxId: i32 = -1;
    // B-only table: insert B's middle lines, then probe A's middle lines
    // read-only. Capacity: next pow2 above 1.5*m2 (distinct B lines <=
    // m2, so load stays under 65% and a probe always terminates).
    const want: u64 = @as(u64, m2) + @as(u64, m2) / 2 + 16;
    var cap: u64 = 16;
    while (cap < want) : (cap *= 2) {}
    // Rev 10: the table is dead after this function returns (solve()
    // never touches it), so remember where it starts and pop it off the
    // bump heap at the end, letting solve's scratch reuse the ~1.3 MiB
    // instead of stacking on top of it.
    const tableStart = bumpBase();
    var table = SlotTable.init(alloc, @intCast(@min(cap, 1 << 30))) catch return -2;
    // Rev 10: an adjacent-duplicate skip (reuse the previous id when
    // b[i] equals b[i-1]) was tried here and REVERTED: the lineEql check
    // costs more than the insertH probes it saves (a just-inserted line's
    // slot is hot in cache, while lineEql chases the input buffer).
    var i: u32 = prefix;
    while (i < m - suffix) : (i += 1) {
        const bi = i - prefix;
        const id = table.insertH(b[i], b[i].hash, bi);
        idsPtr[n2 + bi] = id;
        cntB[@intCast(id)] += 1;
        if (id > maxId) maxId = id;
    }
    // A-side sequential sync-predictor: predJ is the B middle index the
    // next A line is expected to match. On ~93-97% unchanged diffs the
    // A and B middles run in lockstep, so most A lines equal b[predJ]
    // (len + hash + sequential bytesEql, L1-prefetched) and take their id
    // straight from the B ids — zero hash-table probes. On a miss the
    // table is probed, and a hit re-syncs predJ to just after that id's
    // first B occurrence (exact for unique lines, which are the majority;
    // for repeated lines any occurrence carries the right id, so a hit
    // is always correct regardless of which occurrence predJ points at).
    var predJ: u32 = 0;
    var n2f: i32 = 0;
    i = prefix;
    while (i < n - suffix) : (i += 1) {
        const ai = i - prefix;
        const h = a[i].hash;
        var found: ?i32 = null;
        if (predJ < m2) {
            const bl = b[prefix + predJ];
            if (bl.byteLen() == a[i].byteLen() and bl.hash == h and
                bytesEql(bl.ptr[0..bl.byteLen()], a[i].ptr[0..a[i].byteLen()]))
            {
                found = idsPtr[n2 + predJ];
                predJ += 1;
            }
        }
        if (found == null) {
            if (table.findSlotH(a[i], h)) |slot| {
                const id = SlotTable.slotId(slot);
                found = id;
                // Rev 10: only re-sync predJ for UNIQUE lines. For a
                // repeated line (cntB > 1) firstB points at its first
                // occurrence — near line 0 for boilerplate — so the old
                // unconditional reset broke lockstep on every blank line
                // and the predictor was effectively disabled for the
                // lines after it. Keeping predJ advancing in lockstep
                // is the right guess for repeats.
                if (cntB[@intCast(id)] == 1) predJ = table.firstBOf(slot) + 1;
            }
        }
        if (found) |id| {
            if (writeAIds) idsPtr[ai] = id;
            // cntB is final by now (all B lines inserted), so the A side
            // of the zero-match filter happens inline here; cntA counts
            // only A hits, which is exactly what solve() queries (every
            // cntA lookup is for an id present in B).
            cntA[@intCast(id)] += 1;
            ap[@intCast(n2f)] = id;
            origA[@intCast(n2f)] = @intCast(ai);
            n2f += 1;
            if (id > maxId) maxId = id;
        } else {
            // Zero-match line: fresh id, never stored. It has cntB == 0,
            // so the engine drops it exactly as a stored zero-match id.
            // NOTE: maxId is deliberately NOT raised by fresh A-miss ids
            // (that bloated it to n2+m2 and inflated every cntLen-sized
            // array in solve()); maxId stays <= distinctB - 1. The fresh
            // id is still written to idsPtr (when writeAIds) for the
            // hybrid/WAT path, which reads A ids.
            const fresh = table.next;
            table.next += 1;
            if (writeAIds) idsPtr[ai] = fresh;
        }
    }
    // B side of the filter needs cntA, which is only complete after the
    // A loop: one pass over the B ids just written.
    var m2f: i32 = 0;
    i = 0;
    while (i < m2) : (i += 1) {
        const id = idsPtr[n2 + i];
        if (cntA[@intCast(id)] > 0) {
            bp[@intCast(m2f)] = id;
            origB[@intCast(m2f)] = @intCast(i);
            m2f += 1;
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
    g_ap = ap[0..@intCast(n2f)];
    g_bp = bp[0..@intCast(m2f)];
    g_origA = origA[0..@intCast(n2f)];
    g_origB = origB[0..@intCast(m2f)];
    g_cntB = cntB;
    g_cntA = cntA;
    g_maxId = maxId;
    g_n2f = n2f;
    g_m2f = m2f;
    g_prepAptr = @intFromPtr(idsPtr);
    g_prepBptr = @intFromPtr(idsPtr) + @as(usize, n2) * 4;
    g_prepN = @intCast(n2);
    g_prepM = @intCast(m2);
    g_prepValid = true;
    g_bump = tableStart;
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
// op + line + '\n%\n'. Generic over the writer so the same emitter
// serves the raw patch (Writer) and the JSON-escaped patch (JsonWriter).
// A raw line (Rev 9 fast path) is already JSON-escaped form: its bytes
// are copied verbatim (JsonWriter.putRaw) instead of re-escaped, and its
// trailing newline is the recorded nl flag — the raw slice can end in
// '\\' + 'n' WITHOUT being a newline (an escaped backslash + literal
// 'n'), so the last-two-bytes test would be wrong for raw lines.
fn writeLineGeneric(comptime W: type, w: *W, op: u8, l: Line) bool {
    if (!w.putByte(op)) return false;
    if (g_raw) {
        if (comptime W == JsonWriter) {
            if (!w.putRaw(l.ptr[0..l.byteLen()])) return false;
        } else {
            if (!w.put(l.ptr[0..l.byteLen()])) return false;
        }
        if (!l.isNl()) {
            if (!w.put("\n%\n")) return false;
        }
        return true;
    }
    if (!w.put(l.ptr[0..l.byteLen()])) return false;
    if (l.byteLen() == 0 or l.ptr[l.byteLen() - 1] != '\n') {
        if (!w.put("\n%\n")) return false;
    }
    return true;
}

const Change = struct { o: u32, p: u32, dels: u32, ins: u32 };

// One hunk = a run of change indices [start, end) sharing context.
const Hunk = struct { start: u32, end: u32 };

const PatchPlan = struct {
    changes: []Change,
    hunks: []Hunk,
    deleted: u32,
    inserted: u32,
};

// Runs -> change runs -> hunks. Shared by buildPatch (raw) and
// buildPatchJson (JSON-escaped); the emission is emitPatch below.
fn computePatchPlan(runsPtr: [*]const i32, runCount: u32, alloc: std.mem.Allocator) !PatchPlan {
    // Runs come back reversed and already merged; reverse them into order,
    // with the prefix/suffix KEEP runs around the middle.
    var runs: std.ArrayListUnmanaged(Run) = .{};
    try runs.ensureTotalCapacity(alloc, runCount + 2);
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
    // two kept lines. Pre-sized to runCount (one Change per non-KEEP run
    // at most), so the array grows in place and never realloc/leaks.
    var changes: std.ArrayListUnmanaged(Change) = .{};
    try changes.ensureTotalCapacity(alloc, runCount + 2);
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
            changes.appendAssumeCapacity(.{ .o = o, .p = p, .dels = 0, .ins = 0 });
            c = &changes.items[changes.items.len - 1];
        } else {
            const last = &changes.items[changes.items.len - 1];
            if (last.o + last.dels != o or last.p + last.ins != p) {
                changes.appendAssumeCapacity(.{ .o = o, .p = p, .dels = 0, .ins = 0 });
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

    // The hunks: change runs at most 2 * CONTEXT kept lines apart share
    // one. One pre-sized Hunk array (hunks <= changes <= runCount), so
    // no interleaved realloc/leak cycles.
    var hunks: std.ArrayListUnmanaged(Hunk) = .{};
    try hunks.ensureTotalCapacity(alloc, runCount + 2);
    for (changes.items, 0..) |c, ci| {
        if (hunks.items.len == 0) {
            hunks.appendAssumeCapacity(.{ .start = @intCast(ci), .end = @intCast(ci + 1) });
            continue;
        }
        const prev = changes.items[hunks.items[hunks.items.len - 1].end - 1];
        if (c.o - (prev.o + prev.dels) <= 2 * CONTEXT) {
            hunks.items[hunks.items.len - 1].end = @intCast(ci + 1);
        } else {
            hunks.appendAssumeCapacity(.{ .start = @intCast(ci), .end = @intCast(ci + 1) });
        }
    }

    return .{
        .changes = changes.items,
        .hunks = hunks.items,
        .deleted = deleted,
        .inserted = inserted,
    };
}

// Header + hunks for a PatchPlan, into any writer with put/putByte/
// putU32 (Writer for the raw patch, JsonWriter for the JSON-escaped
// patch). Returns false on overflow.
fn emitPatch(comptime W: type, w: *W, plan: PatchPlan) bool {
    if (!w.put("makefun-diff/1 old=")) return false;
    if (!w.putU32(g_n)) return false;
    if (!w.put(" new=")) return false;
    if (!w.putU32(g_m)) return false;
    if (!w.put(" hunks=")) return false;
    if (!w.putU32(@intCast(plan.hunks.len))) return false;
    if (!w.put(" deleted=")) return false;
    if (!w.putU32(plan.deleted)) return false;
    if (!w.put(" inserted=")) return false;
    if (!w.putU32(plan.inserted)) return false;
    if (!w.putByte('\n')) return false;

    for (plan.hunks) |h| {
        const hs = h.start;
        const he = h.end;
        const first = plan.changes[hs];
        const last = plan.changes[he - 1];
        const oldStart = if (first.o > CONTEXT) first.o - CONTEXT else 0;
        const newStart = first.p - (first.o - oldStart);
        const after = @min(CONTEXT, g_n - (last.o + last.dels));
        const oldEnd = last.o + last.dels + after;
        const newEnd = last.p + last.ins + after;
        if (!w.put("@ ")) return false;
        if (!w.putU32(oldStart + 1)) return false;
        if (!w.putByte(' ')) return false;
        if (!w.putU32(oldEnd - oldStart)) return false;
        if (!w.putByte(' ')) return false;
        if (!w.putU32(newStart + 1)) return false;
        if (!w.putByte(' ')) return false;
        if (!w.putU32(newEnd - newStart)) return false;
        if (!w.putByte('\n')) return false;
        var at: u32 = oldStart;
        var ci: u32 = hs;
        while (ci < he) : (ci += 1) {
            const c = plan.changes[ci];
            while (at < c.o) : (at += 1) {
                if (!writeLineGeneric(W, w, '=', g_a[at])) return false;
            }
            var k: u32 = 0;
            while (k < c.dels) : (k += 1) {
                if (!writeLineGeneric(W, w, '-', g_a[c.o + k])) return false;
            }
            k = 0;
            while (k < c.ins) : (k += 1) {
                if (!writeLineGeneric(W, w, '+', g_b[c.p + k])) return false;
            }
            at = c.o + c.dels;
        }
        while (at < oldEnd) : (at += 1) {
            if (!writeLineGeneric(W, w, '=', g_a[at])) return false;
        }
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
    const plan = computePatchPlan(runsPtr, runCount, alloc) catch return -2;
    var w = Writer{ .ptr = outPtr, .cap = outCap };
    if (!emitPatch(Writer, &w, plan)) return -1;
    return @intCast(w.pos);
}

// Writes the patch as a JSON string literal (quotes + escapes) straight
// into the answers.json writer, with no patchBuf and no second pass over
// the patch bytes. The wrapping quotes go to the raw writer (they must
// NOT be escaped); the patch content goes through the JsonWriter.
// Returns 0 on success, -1 on overflow, -2 on alloc failure.
fn buildPatchJson(w: *Writer, runsPtr: [*]const i32, runCount: u32) i32 {
    const alloc = bumpAllocator();
    const plan = computePatchPlan(runsPtr, runCount, alloc) catch return -2;
    if (!w.putByte('"')) return -1;
    var jw = JsonWriter{ .w = w };
    if (!emitPatch(JsonWriter, &jw, plan)) return -1;
    if (!w.putByte('"')) return -1;
    return 0;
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
//   1. CSR occurrence lists of B' per id, ascending j (occOff/occ),
//      plus monotonic band cursors occLo/occHi per id.
//   2. Lower bound L_lb: LIS over unique-in-both anchors + per-gap exact
//      LCS (two-row DP, skipped when ga*gb > 100000, i64 product).
//      Band J in [I-uUb, I+vUb], uUb = n2-L_lb, vUb = m2-L_lb.
//   3. Masks for high-frequency ids (cntB > PATH1_MAX and cntA > 0).
//   4. Rows: Path 1 (cntB <= PATH1_MAX) direct bitset ops on the u64
//      tails bitset S + a sliding (curW, curPop) rank cursor over the
//      u8 wordPop / i32 blockPop 2-level popcounts, with a maxJ/curL
//      fast path (k > maxJ => rank is curL+1) and monotonic band cursors
//      (occLo/occHi, occ ascending j); same-word bit replacement skips
//      the popcount writes entirely (net delta 0). Path 2 (cntB >
//      PATH1_MAX) banded CIP with a dirty (w, delta) stack applied after
//      the row, rankAt only when a bit is added, and a mm==0
//      steady-state skip. maxW skips the Path-1 scan when the new bit is
//      the highest in S. (Fenwick + deltaArr + rankSum deleted in rev 7/8.)
//   5. Min-i backtracking -> pairs; pairs -> merged runs (reversed).

// Record a frontier node for rank r, row i, column j.
// Same-row rule: Path 1 (descending j) overwrites to keep the smallest j;
// Path 2 (ascending j) skips to keep the first (smallest) j.
// Returns 0 on success, -5 if the arena is full.
inline fn recordNode(head: []i32, nodeI: []i32, nodeJ: []i32, nodePrev: []i32, nodes: *i32, arenaCap: i32, r: i32, i: i32, j: i32, overwrite: bool) i32 {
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

// Appends a (kind,count) run to outPtr, merging with the previous run
// when it has the same kind. Returns 0 on success, -4 when outPtr is
// full (checked before merging, matching the old forward generator's
// behaviour of failing even when the run would have merged).
fn appendRun(outPtr: [*]i32, runCount: *i32, outPairs: i32, kind: i32, count: i32) i32 {
    if (runCount.* >= outPairs) return -4;
    if (runCount.* > 0 and outPtr[@intCast((runCount.* - 1) * 2)] == kind) {
        outPtr[@intCast((runCount.* - 1) * 2 + 1)] += count;
    } else {
        outPtr[@intCast(runCount.* * 2)] = kind;
        outPtr[@intCast(runCount.* * 2 + 1)] = count;
        runCount.* += 1;
    }
    return 0;
}

// Two-row LCS DP for one gap: LCS of ap[ai+1 .. ai+ga] vs bp[bj+1 .. bj+gb].
// (ai, bj) are the anchor coordinates, or (-1, -1) for the leading gap.
// dpPrev/dpCur are scratch of length >= gb+1. Caller guarantees ga, gb > 0
// and ga*gb (i64) <= 100000.
// Step 2e: strip a matching prefix/suffix of the gap first (O(min(ga,gb))).
// Each trimmed pair is in every LCS, so it adds 1 to the result; if either
// side empties, the trim count is the whole answer.
fn gapLcs(ap: []const i32, bp: []const i32, ai: i32, bj: i32, ga: i32, gb: i32, dpPrevIn: []i32, dpCurIn: []i32) i32 {
    var a0 = ai + 1;
    var b0 = bj + 1;
    var g0 = ga;
    var g1 = gb;
    var trim: i32 = 0;
    while (g0 > 0 and g1 > 0 and ap[@intCast(a0)] == bp[@intCast(b0)]) {
        a0 += 1;
        b0 += 1;
        g0 -= 1;
        g1 -= 1;
        trim += 1;
    }
    while (g0 > 0 and g1 > 0 and ap[@intCast(a0 + g0 - 1)] == bp[@intCast(b0 + g1 - 1)]) {
        g0 -= 1;
        g1 -= 1;
        trim += 1;
    }
    if (g0 == 0 or g1 == 0) return trim;
    // Total DP-cell budget (Rev 10): the per-gap 100,000 check in solve()
    // does not stop many 316x316 gaps burning millions of cells. The trim
    // above is exact and always kept; only the DP is skipped (returning
    // trim), which can only lower L_lb and widen the band — never wrong.
    const cells: i64 = @as(i64, g0) * @as(i64, g1);
    if (cells > g_gapBudget) return trim;
    g_gapBudget -= @intCast(cells);
    // DP over the trimmed gap ap[a0..a0+g0), bp[b0..b0+g1).
    const aa = a0 - 1;
    const bb = b0 - 1;
    return trim + gapLcsInner(ap, bp, aa, bb, g0, g1, dpPrevIn, dpCurIn);
}

fn gapLcsInner(ap: []const i32, bp: []const i32, ai: i32, bj: i32, ga: i32, gb: i32, dpPrevIn: []i32, dpCurIn: []i32) i32 {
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

// Load 4 i32s as a vector (via a stack buffer, so no alignment is
// assumed; ReleaseFast folds the memcpy into a single v128.load).
inline fn loadVec4i32(p: [*]const i32) @Vector(4, i32) {
    var buf: [16]u8 = undefined;
    @memcpy(&buf, @as([*]const u8, @ptrCast(p))[0..16]);
    return @bitCast(buf);
}

// O(1) amortized rank of a bit in word w: number of set bits in S[0..w)
// (current wordPop counts). Takes the sliding cursor (curW, curPop) by
// value and returns the updated cursor with the rank, so the cursor stays
// in SSA/registers (passing *i32 pointers spilled it to the stack on
// every call). curPop == sum(wordPop[0..curW)). Near moves (<= 8 words)
// step one word at a time; far jumps rebuild from blockPop (SIMD i32x4
// sum over the full blocks) + the partial block's wordPop (scalar, <= 15
// words). Callers must keep the cursor in sync: whenever wordPop[x]
// changes by delta, curPop += delta if x < curW.
const RankState = struct { rank: i32, curW: i32, curPop: i32 };

// Rev 10: an S_nz 1-bit-per-word summary for the Path-1 next-word scan
// was tried here and REVERTED: the scan runs 44k times / 149k words per
// 4 cases, but the branchy maintenance on every S write (Path 1 and
// Path 2) costs exactly what the scan saves — interleaved A/B showed
// identical warm processAll (median 43.5 ms both ways).

inline fn rankAt(wordPop: []const u8, blockPop: []const i32, w: i32, curW: i32, curPop: i32) RankState {
    if (w == curW) {
        return .{ .rank = curPop, .curW = curW, .curPop = curPop };
    }
    var cw = curW;
    var cp = curPop;
    if (w > cw and w - cw <= 8) {
        while (cw < w) {
            cp += @as(i32, wordPop[@intCast(cw)]);
            cw += 1;
        }
        return .{ .rank = cp, .curW = cw, .curPop = cp };
    }
    if (w < cw and cw - w <= 8) {
        while (cw > w) {
            cw -= 1;
            cp -= @as(i32, wordPop[@intCast(cw)]);
        }
        return .{ .rank = cp, .curW = cw, .curPop = cp };
    }
    // Far jump: rebuild the prefix sum from blockPop + the partial block.
    const fullBlocks: usize = @intCast(w >> 4);
    const vecs = fullBlocks / 4;
    var acc: @Vector(4, i32) = @splat(0);
    var vi: usize = 0;
    while (vi < vecs) : (vi += 1) {
        acc += loadVec4i32(blockPop.ptr + vi * 4);
    }
    var s: i32 = @reduce(.Add, acc);
    var b: usize = vecs * 4;
    while (b < fullBlocks) : (b += 1) s += blockPop[b];
    var i: usize = fullBlocks * 16;
    while (i < @as(usize, @intCast(w))) : (i += 1) s += @as(i32, wordPop[i]);
    return .{ .rank = s, .curW = w, .curPop = s };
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
    g_gapBudget = 150000;
    // Path 1 / Path 2 threshold (swept in rev 7 Step 2d; 128 kept).
    // Path 1 (cntB <= PATH1_MAX) does direct bitset ops; Path 2 (cntB >
    // PATH1_MAX) does banded CIP with a precomputed mask. Must stay in
    // sync across the numHigh count, the mask-slot assignment, and the
    // row dispatch below.
    const PATH1_MAX: i32 = 128;

    // --- Phase 0: counts + zero-match filter ---
    // When prepare() ran for these exact id arrays it already computed
    // cntB/cntA and the filtered ap/origA, bp/origB inside its intern
    // loops; reuse them (g_prep* token). Otherwise (direct solve() calls
    // from test-engine-zig / wasmRuns) do the standalone setup.
    var ap: []i32 = undefined;
    var origA: []i32 = undefined;
    var bp: []i32 = undefined;
    var origB: []i32 = undefined;
    var cntB: []i32 = undefined;
    var cntA: []i32 = undefined;
    var maxId: i32 = -1;
    var n2: i32 = 0;
    var m2: i32 = 0;
    var i: i32 = 0;
    const useFused = g_prepValid and @intFromPtr(aPtr) == g_prepAptr and
        @intFromPtr(bPtr) == g_prepBptr and n == g_prepN and m == g_prepM;
    if (useFused) {
        ap = g_ap;
        origA = g_origA;
        bp = g_bp;
        origB = g_origB;
        cntB = g_cntB;
        cntA = g_cntA;
        maxId = g_maxId;
        n2 = g_n2f;
        m2 = g_m2f;
    } else {
        // maxId over a and b.
        while (i < n) : (i += 1) {
            const id = aPtr[@intCast(i)];
            if (id > maxId) maxId = id;
        }
        i = 0;
        while (i < m) : (i += 1) {
            const id = bPtr[@intCast(i)];
            if (id > maxId) maxId = id;
        }
        const cntLen0: usize = @intCast(maxId + 2);
        cntB = alloc.alloc(i32, cntLen0) catch return -2;
        cntA = alloc.alloc(i32, cntLen0) catch return -2;
        @memset(cntB, 0);
        @memset(cntA, 0);
        i = 0;
        while (i < m) : (i += 1) {
            cntB[@intCast(bPtr[@intCast(i)])] += 1;
        }
        i = 0;
        while (i < n) : (i += 1) {
            cntA[@intCast(aPtr[@intCast(i)])] += 1;
        }
        // Zero-match filter: ap/origA (a lines present in b), bp/origB.
        ap = alloc.alloc(i32, @intCast(n)) catch return -2;
        origA = alloc.alloc(i32, @intCast(n)) catch return -2;
        bp = alloc.alloc(i32, @intCast(m)) catch return -2;
        origB = alloc.alloc(i32, @intCast(m)) catch return -2;
        i = 0;
        while (i < n) : (i += 1) {
            const id = aPtr[@intCast(i)];
            if (cntB[@intCast(id)] > 0) {
                ap[@intCast(n2)] = id;
                origA[@intCast(n2)] = i;
                n2 += 1;
            }
        }
        i = 0;
        while (i < m) : (i += 1) {
            const id = bPtr[@intCast(i)];
            if (cntA[@intCast(id)] > 0) {
                bp[@intCast(m2)] = id;
                origB[@intCast(m2)] = i;
                m2 += 1;
            }
        }
    }
    const cntLen: usize = @intCast(maxId + 2);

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
    // Arena sized in u64 (minNM * 2 can overflow i32 on huge inputs) and
    // shrunk: practice cases use only 22k-32k nodes (~384 KB).
    const ARENA_MAX: u64 = 16777216;
    const arenaCap: i32 = @intCast(@min(@as(u64, @intCast(minNM)) * 2 + 4096, ARENA_MAX));
    const W: i32 = (m2 + 63) >> 6; // ceil(m2/64)
    // numHigh = ids with cntB > 128 present in a.
    var numHigh: i32 = 0;
    i = 0;
    while (i <= maxId) : (i += 1) {
        if (cntB[@intCast(i)] > PATH1_MAX and cntA[@intCast(i)] > 0) numHigh += 1;
    }

    // --- CSR occurrence lists of B' per id, ascending j ---
    const occOff = alloc.alloc(i32, cntLen) catch return -2;
    const occCur = alloc.alloc(i32, cntLen) catch return -2;
    occOff[0] = 0;
    i = 0;
    while (i <= maxId) : (i += 1) {
        // The count of id i in the filtered bp is cntB[i] when cntA[i] >
        // 0 and 0 otherwise (bp holds exactly the B lines whose id also
        // occurs in A), so no separate cntBp array is needed.
        const c: i32 = if (cntA[@intCast(i)] > 0) cntB[@intCast(i)] else 0;
        occOff[@intCast(i + 1)] = occOff[@intCast(i)] + c;
    }
    @memcpy(occCur, occOff);
    const occ = alloc.alloc(i32, @intCast(m2)) catch return -2;
    // Ascending j within each id (was descending): the monotonic band
    // cursors below need ascending order.
    var j: i32 = 0;
    while (j < m2) : (j += 1) {
        const id = bp[@intCast(j)];
        const k = occCur[@intCast(id)];
        occ[@intCast(k)] = j;
        occCur[@intCast(id)] = k + 1;
    }
    // Monotonic band cursors for Path 1 (Step 2c): occ[occLo[id]..occHi[id])
    // is exactly the in-band occurrences of id. Both pointers only ever
    // advance (jLo/jHi grow with i), so every occ entry crosses each
    // boundary at most once (O(m2) total) instead of rescanning the
    // out-of-band head of the list on every row.
    const occLo = alloc.alloc(i32, cntLen) catch return -2;
    const occHi = alloc.alloc(i32, cntLen) catch return -2;
    @memcpy(occLo, occOff);
    @memcpy(occHi, occOff);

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
        // Fast path: jj is above every tail, so the binary search below
        // would return lo == lisLen. Anchor B positions are almost
        // always increasing across consecutive anchors (the texts are
        // ~97% identical), so this fires for the vast majority of
        // anchors and skips the whole binary search. Exactly the
        // lo == lisLen branch of the code below.
        if (lisLen > 0 and jj > lisTails[@intCast(lisLen - 1)]) {
            lisPrev[@intCast(k2)] = lisTailIdx[@intCast(lisLen - 1)];
            lisTails[@intCast(lisLen)] = jj;
            lisTailIdx[@intCast(lisLen)] = k2;
            lisLen += 1;
            continue;
        }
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
        if (cntB[@intCast(i)] > PATH1_MAX and cntA[@intCast(i)] > 0) {
            maskIdx[@intCast(i)] = slot;
            slot += 1;
        }
    }
    const masks = alloc.alloc(u64, @as(usize, @intCast(numHigh)) * @as(usize, @intCast(W))) catch return -2;
    @memset(masks, 0);
    j = 0;
    while (j < m2) : (j += 1) {
        const id = bp[@intCast(j)];
        const sl = maskIdx[@intCast(id)];
        if (sl != -1) {
            const kk: usize = @as(usize, @intCast(sl)) * @as(usize, @intCast(W)) + @as(usize, @intCast(j >> 6));
            masks[kk] |= @as(u64, 1) << @as(u6, @intCast(j & 63));
        }
    }

    // --- S, 2-level popcounts, head, arena ---
    // The Fenwick tree is replaced by wordPop (per-word popcount, u8:
    // 0..64, ~500 bytes, L1-resident) + blockPop (sum over each 16-word
    // block). Updates are O(1) (2 stores) instead of a 9-step Fenwick
    // loop; ranks come from the sliding (curW, curPop) cursor (see
    // rankAt), which is O(1) amortized instead of rankSum's O(32).
    // wordPop/blockPop hold OLD counts until a row's dirty stack is
    // applied (Path 2), so ranks computed mid-row are always from the
    // pre-row S. The cursor is kept in sync on every wordPop change
    // (curPop += delta when the changed word is below curW).
    const S = alloc.alloc(u64, @intCast(W)) catch return -2;
    @memset(S, 0);
    const wordPop = alloc.alloc(u8, @intCast(W)) catch return -2;
    @memset(wordPop, 0);
    const blockPop = alloc.alloc(i32, @intCast(@divTrunc(W, 16) + 1)) catch return -2;
    @memset(blockPop, 0);
    // Sliding rank cursor: curPop == sum(wordPop[0..curW)).
    var curW: i32 = 0;
    var curPop: i32 = 0;
    const head = alloc.alloc(i32, @intCast(minNM + 2)) catch return -2;
    @memset(head, -1);
    const nodeI = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const nodeJ = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const nodePrev = alloc.alloc(i32, @intCast(arenaCap)) catch return -2;
    const pairs = alloc.alloc(i32, @as(usize, @intCast(minNM)) * 2 + 2) catch return -2;
    var nodes: i32 = 0;
    var maxW: i32 = -1;
    // maxJ = highest set bit index in S (may go stale-high when a bit is
    // cleared above it; stale-high is safe for the fast-path check, it
    // only costs a slow path). curL = exact total popcount of S.
    var maxJ: i32 = -1;
    var curL: i32 = 0;
    // Path 2 dirty stack: (word, delta) pairs for words changed this row.
    // Applied to wordPop/blockPop after the row (so rankAt sees OLD
    // counts mid-row). Capacity W is a safe bound (one entry per word).
    const dirtyW = alloc.alloc(i32, @intCast(W)) catch return -2;
    const dirtyD = alloc.alloc(i32, @intCast(W)) catch return -2;

    // --- Banded Hybrid Bitset Theorem-L ---
    i = 0;
    while (i < n2) : (i += 1) {
        const id = ap[@intCast(i)];
        var jLo: i32 = i - uUb;
        if (jLo < 0) jLo = 0;
        var jHi: i32 = i + vUb;
        if (jHi > m2 - 1) jHi = m2 - 1;
        if (jLo <= jHi) {
            if (cntB[@intCast(id)] <= PATH1_MAX) {
                // ---- Path 1: low-frequency rows, direct bitset ops ----
                // Advance the monotonic cursors to the band [jLo, jHi].
                // occ is ascending j within each id, so occLo only moves
                // forward as jLo grows and occHi only as jHi grows.
                const offEnd: i32 = occOff[@intCast(id + 1)];
                while (occLo[@intCast(id)] < offEnd and occ[@intCast(occLo[@intCast(id)])] < jLo) occLo[@intCast(id)] += 1;
                while (occHi[@intCast(id)] < offEnd and occ[@intCast(occHi[@intCast(id)])] <= jHi) occHi[@intCast(id)] += 1;
                // Iterate descending j (occHi-1 down to occLo) so the
                // same-row rule (keep the smallest j) is the overwrite.
                var jj: i32 = occHi[@intCast(id)] - 1;
                while (jj >= occLo[@intCast(id)]) : (jj -= 1) {
                    const k = occ[@intCast(jj)];
                    const w: i32 = k >> 6;
                    const bit: i32 = k & 63;
                    const mm: u64 = @as(u64, 1) << @as(u6, @intCast(bit));
                    if (S[@intCast(w)] & mm != 0) continue;
                    if (k > maxJ) {
                        // Fast path: k is above every set bit in S, so this
                        // extends the LIS. Rank is provably curL + 1 (zero
                        // rank/popcnt/scan/same-row check; head[curL+1]
                        // is guaranteed -1). Push the node directly.
                        const r = curL + 1;
                        S[@intCast(w)] |= mm;
                        wordPop[@intCast(w)] += 1;
                        blockPop[@intCast(w >> 4)] += 1;
                        if (w < curW) curPop += 1;
                        curL += 1;
                        maxJ = k;
                        if (w > maxW) maxW = w;
                        if (nodes >= arenaCap) return -5;
                        nodeI[@intCast(nodes)] = i;
                        nodeJ[@intCast(nodes)] = k;
                        nodePrev[@intCast(nodes)] = -1;
                        head[@intCast(r)] = nodes;
                        nodes += 1;
                        continue;
                    }
                    // Slow path: rank from the sliding cursor (wordPop
                    // counts are current; same-row updates above k cannot
                    // affect the prefix below w) + the in-word popcount
                    // below the new bit.
                    const rk = rankAt(wordPop, blockPop, w, curW, curPop);
                    curW = rk.curW;
                    curPop = rk.curPop;
                    const r = rk.rank + popcnt(S[@intCast(w)] & (mm - 1)) + 1;
                    const s = S[@intCast(w)]; // OLD word
                    // Bits strictly above the new bit in the OLD word
                    // (mm is at `bit`, so it cannot contribute).
                    var added: u64 = 0;
                    if (bit != 63) {
                        added = s & ~((@as(u64, 1) << @as(u6, @intCast(bit + 1))) - 1);
                    }
                    if (added != 0) {
                        // Same-word replacement: set the new bit and clear
                        // the lowest higher bit. Net popcount delta is 0,
                        // so NO popcount array and NO cursor is touched
                        // (one store instead of a set + clear + 4 counter
                        // updates). maxW/curL are unchanged (s != 0).
                        const lsb = added & (0 -% added);
                        S[@intCast(w)] = (s | mm) ^ lsb;
                    } else {
                        S[@intCast(w)] = s | mm;
                        wordPop[@intCast(w)] += 1;
                        blockPop[@intCast(w >> 4)] += 1;
                        if (w < curW) curPop += 1;
                        if (w > maxW) maxW = w;
                        // Clear the lowest set bit above the new bit (later
                        // words up to maxW). Net popcount is unchanged when
                        // one is cleared; curL rises only when no higher bit
                        // exists (a genuine extension).
                        if (w >= maxW) {
                            curL += 1;
                        } else {
                            var x: i32 = w + 1;
                            while (x <= maxW and S[@intCast(x)] == 0) : (x += 1) {}
                            if (x > maxW) {
                                curL += 1;
                            } else {
                                const sx = S[@intCast(x)];
                                const lsb = sx & (0 -% sx);
                                S[@intCast(x)] ^= lsb;
                                wordPop[@intCast(x)] -= 1;
                                blockPop[@intCast(x >> 4)] -= 1;
                                if (x < curW) curPop -= 1;
                            }
                        }
                    }
                    // Record node: same row keeps the smallest j (overwrite).
                    if (recordNode(head, nodeI, nodeJ, nodePrev, &nodes, arenaCap, r, i, k, true) != 0) return -5;
                }
            } else {
                // ---- Path 2: high-frequency rows, banded CIP ----
                // basePop and deltaArr are deleted: wordPop/blockPop still
                // hold OLD counts until the row ends, so rankAt is exact
                // mid-row; changed words are pushed to a dirty stack and
                // applied after the loop.
                const sl = maskIdx[@intCast(id)];
                const wLo: i32 = jLo >> 6;
                const wHi: i32 = jHi >> 6;
                // Rev 10: hoisting the edge masks out of the loop (selects
                // instead of per-word branches) was tried here and REVERTED:
                // the branches are perfectly predictable (taken once each),
                // so interleaved A/B showed no solve improvement.
                var carry: u64 = undefined;
                var borrow: u64 = undefined;
                if (wLo == 0) {
                    carry = 1;
                    borrow = 0;
                } else {
                    carry = (S[@intCast(wLo - 1)] >> 63) & 1;
                    borrow = 1 ^ carry;
                }
                const maskBase: usize = @as(usize, @intCast(sl)) * @as(usize, @intCast(W));
                var dirtyN: i32 = 0;
                var w: i32 = wLo;
                while (w <= wHi) : (w += 1) {
                    var mm = masks[maskBase + @as(usize, @intCast(w))];
                    if (w == wLo) {
                        mm &= (@as(u64, 0) -% 1) << @as(u6, @intCast(jLo & 63));
                    }
                    if (w == wHi and (jHi & 63) != 63) {
                        mm &= (@as(u64, 1) << @as(u6, @intCast((jHi & 63) + 1))) - 1;
                    }
                    const s = S[@intCast(w)]; // OLD word
                    // Steady-state skip: no matches in this word and the
                    // incoming borrow matches the incoming carry, so the
                    // CIP update leaves the word unchanged. Just thread
                    // carry/borrow on. (Verified by hand: with mm==0 and
                    // borrow == 1^carry, uu==s, shifted==(s<<1)|carry, and
                    // the borrow chain resolves to sNew==s with
                    // carryOut==s>>63 and borrowOut==1^(s>>63).)
                    if (mm == 0 and borrow == (1 ^ carry)) {
                        carry = (s >> 63) & 1;
                        borrow = 1 ^ carry;
                        continue;
                    }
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
                        // Ranks from OLD wordPop/blockPop (not yet updated
                        // this row) + OLD word popcount below the bit.
                        const rk = rankAt(wordPop, blockPop, w, curW, curPop);
                        curW = rk.curW;
                        curPop = rk.curPop;
                        const base = rk.rank;
                        while (added != 0) {
                            const lsb = added & (0 -% added);
                            const b: i32 = @intCast(@ctz(lsb));
                            const jj2 = (w << 6) + b;
                            const r = base + popcnt(s & ((@as(u64, 1) << @as(u6, @intCast(b))) - 1)) + 1;
                            // Ascending j: skip if this row already has a
                            // node at rank r (keep the first/smallest j).
                            if (recordNode(head, nodeI, nodeJ, nodePrev, &nodes, arenaCap, r, i, jj2, false) != 0) return -5;
                            added ^= lsb;
                        }
                    }
                    if (sNew != s) {
                        const delta = popcnt(sNew) - popcnt(s);
                        if (delta != 0) {
                            dirtyW[@intCast(dirtyN)] = w;
                            dirtyD[@intCast(dirtyN)] = delta;
                            dirtyN += 1;
                            curL += delta;
                        }
                        S[@intCast(w)] = sNew;
                        if (sNew != 0) {
                            if (w > maxW) maxW = w;
                            // Keep maxJ exact (never stale-low) so Path 1's
                            // fast path stays correct: if sNew has a bit
                            // above maxJ, raise it.
                            if ((w << 6) + 63 > maxJ) {
                                const hb: i32 = (w << 6) + (63 - @clz(sNew));
                                if (hb > maxJ) maxJ = hb;
                            }
                        }
                    }
                    carry = carryOut;
                    borrow = borrowOut;
                }
                // Apply the dirty stack to wordPop/blockPop (deferred so
                // rankAt saw OLD counts all row). No deltaArr, no range
                // scan: only changed words are touched. The cursor is kept
                // in sync (a changed word below curW shifts curPop).
                var di: i32 = 0;
                while (di < dirtyN) : (di += 1) {
                    const dw = dirtyW[@intCast(di)];
                    const dd = dirtyD[@intCast(di)];
                    wordPop[@intCast(dw)] = @intCast(@as(i32, wordPop[@intCast(dw)]) + dd);
                    blockPop[@intCast(dw >> 4)] += dd;
                    if (dw < curW) curPop += dd;
                }
            }
        }
    }

    // L = popcount(S) = number of ranks.
    // curL is the exact total popcount of S = the LIS length (tracked
    // incrementally in both paths; no Fenwick scan needed).
    const L = curL;

    // --- Min-i backtracking: pairs in DESCENDING rank order ---
    // (pairs[0] is the last match chronologically.) The runs are generated
    // straight from these descending pairs in REVERSE chronological order
    // — the order computePatchPlan (and the WAT caller) expects — so there
    // is no pairs reversal, no forward run generation, and no outPtr
    // reversal. Within a gap the INSERT run precedes the DELETE run (the
    // reverse of chronological order); computePatchPlan reads the runs
    // from the end, so it sees DELETE then INSERT exactly as before.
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
        const pk: usize = @as(usize, @intCast(k)) * 2;
        pairs[pk] = origA[@intCast(nodeI[@intCast(best)])];
        pairs[pk + 1] = origB[@intCast(nodeJ[@intCast(best)])];
        jBound = nodeJ[@intCast(best)];
        k += 1;
    }

    // --- Descending pairs -> merged runs, written REVERSE-chronological ---
    var runCount: i32 = 0;
    var nextA: i32 = n; // exclusive bound: position just past the last match written
    var nextB: i32 = m;
    var t: i32 = 0;
    while (t < k) : (t += 1) {
        const pa = pairs[@intCast(t * 2)]; // origA
        const pb = pairs[@intCast(t * 2 + 1)]; // origB
        // Gap after D[t] (chronologically): INSERT then DELETE.
        const insGap = nextB - (pb + 1);
        if (insGap > 0) {
            if (appendRun(outPtr, &runCount, outPairs, INSERT, insGap) != 0) return -4;
        }
        const delGap = nextA - (pa + 1);
        if (delGap > 0) {
            if (appendRun(outPtr, &runCount, outPairs, DELETE, delGap) != 0) return -4;
        }
        // KEEP 1 (merges with the previous KEEP when both gaps are 0).
        if (appendRun(outPtr, &runCount, outPairs, KEEP, 1) != 0) return -4;
        nextA = pa;
        nextB = pb;
    }
    // Leading gap (before the first match): INSERT then DELETE.
    if (nextB > 0) {
        if (appendRun(outPtr, &runCount, outPairs, INSERT, nextB) != 0) return -4;
    }
    if (nextA > 0) {
        if (appendRun(outPtr, &runCount, outPairs, DELETE, nextA) != 0) return -4;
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

// Position of the next '"', '\', or raw control byte (< 0x20) at or after
// p (or end when there is none). Same SIMD idiom as findSpecial, used by
// the zero-copy raw fast path: a raw control byte inside a string is
// invalid JSON, and the fast path must bail to the slow decoder instead
// of copying it verbatim into the output (the slow path re-escapes it).
fn findSpecialCtrl(p: [*]u8, end: [*]u8) [*]u8 {
    const q: @Vector(16, u8) = @splat('"');
    const bs: @Vector(16, u8) = @splat('\\');
    const lo: @Vector(16, u8) = @splat(0x20);
    var i = p;
    while (@intFromPtr(i) + 16 <= @intFromPtr(end)) {
        const chunk = loadVec16(i);
        const m: u16 = @bitCast((chunk == q) | (chunk == bs) | (chunk < lo));
        if (m != 0) return i + @ctz(m);
        i += 16;
    }
    while (@intFromPtr(i) < @intFromPtr(end)) {
        if (i[0] == '"' or i[0] == '\\' or i[0] < 0x20) return i;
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
    // closing '"'. Returns null on malformed input. When acc is non-null
    // (the "old"/"new" values), the decoded bytes are also fed to the
    // incremental line hasher, and a Line record is emitted every time a
    // '\n' escape is decoded (plus a final partial line at the closing
    // quote) — so the JSON decode, the line split, and the line hash
    // happen in ONE pass instead of three (decodeString, countLines,
    // splitLines). Rev 9: tries the zero-copy raw fast path first
    // (decodeStringRaw) and falls back to the in-place decoder
    // (decodeStringSlow) on a non-canonical escape.
    fn decodeString(self: *Parser, acc: ?*LineAcc) ?Span {
        // Whitespace may follow ':' (pretty-printed JSON); expect() only
        // skips it before the ':', so skip it here before the opening '"'.
        self.skipWs();
        if (@intFromPtr(self.cur) >= @intFromPtr(self.end) or self.cur[0] != '"') return null;
        if (acc) |a| {
            // The raw path bails WITHOUT advancing self.cur, so the slow
            // decoder below can run from the opening quote.
            a.raw = false;
            if (self.decodeStringRaw(a, self.cur + 1)) |span| {
                a.raw = true;
                return span;
            }
        }
        return self.decodeStringSlow(acc);
    }

    // Zero-copy raw-JSON fast path (Rev 9). Records raw line slices (ptr,
    // len) with no decoding and no copyForwards, hashing each raw slice
    // in place, when the string contains only standard escapes
    // (\n \r \t \" \\ \b \f). The decode map is injective on those: a
    // decoded 0x0A can only come from '\n', '"' only from '\"', '\\'
    // only from '\\', and so on — so raw equality mirrors decoded
    // equality exactly. Returns null (having truncated acc.recs to its
    // entry length and left self.cur untouched) when a \/ or \u escape,
    // a raw control byte, or any invalid escape is seen, so the caller
    // falls back to decodeStringSlow. On success leaves self.cur just
    // past the closing '"' and returns the raw span.
    fn decodeStringRaw(self: *Parser, acc: *LineAcc, contentStart: [*]u8) ?Span {
        const savedLen = acc.recs.items.len;
        acc.startString(contentStart) catch {
            acc.recs.items.len = savedLen;
            return null;
        };
        var lineStart = contentStart;
        var src = contentStart;
        while (true) {
            const sp = findSpecialCtrl(src, self.end);
            src = sp;
            if (@intFromPtr(src) >= @intFromPtr(self.end)) {
                acc.recs.items.len = savedLen;
                return null;
            }
            if (src[0] == '"') {
                // Final partial line (no trailing newline), if any.
                if (@intFromPtr(src) > @intFromPtr(lineStart)) {
                    const len: u32 = @intCast(@intFromPtr(src) - @intFromPtr(lineStart));
                    const l = Line{ .ptr = lineStart, .len = len, .hash = 0 };
                    acc.recs.append(acc.alloc, .{ .ptr = lineStart, .len = len, .hash = lineHash(l) }) catch {
                        acc.recs.items.len = savedLen;
                        return null;
                    };
                }
                self.cur = src + 1;
                return .{ .ptr = contentStart, .len = @intCast(@intFromPtr(src) - @intFromPtr(contentStart)) };
            }
            if (src[0] < 0x20) {
                // Raw control byte inside the string: invalid JSON; let
                // the slow path handle it (it re-escapes on output).
                acc.recs.items.len = savedLen;
                return null;
            }
            // Escape: src[0] == '\\'; src+1 must be in bounds.
            if (@intFromPtr(src) + 1 >= @intFromPtr(self.end)) {
                acc.recs.items.len = savedLen;
                return null;
            }
            const e = src[1];
            switch (e) {
                'n' => {
                    // The line ends just past the 'n'; the raw slice
                    // keeps the 2-byte escape.
                    const lineEnd = src + 2;
                    const len: u32 = @intCast(@intFromPtr(lineEnd) - @intFromPtr(lineStart));
                    const l = Line{ .ptr = lineStart, .len = len, .hash = 0 };
                    acc.recs.append(acc.alloc, .{ .ptr = lineStart, .len = len | 0x8000_0000, .hash = lineHash(l) }) catch {
                        acc.recs.items.len = savedLen;
                        return null;
                    };
                    lineStart = lineEnd;
                    src = lineEnd;
                },
                '"', '\\', 'b', 'f', 'r', 't' => {
                    // Standard escape inside the current line.
                    src += 2;
                },
                else => {
                    // Non-canonical (\/ or \u) or invalid escape: bail
                    // so the caller falls back to the in-place decoder.
                    acc.recs.items.len = savedLen;
                    return null;
                },
            }
        }
    }

    // The in-place decoder (the original decodeString body). self.cur
    // must be at (modulo whitespace) the opening '"' on entry.
    fn decodeStringSlow(self: *Parser, acc: ?*LineAcc) ?Span {
        // Whitespace may follow ':' (pretty-printed JSON); expect() only
        // skips it before the ':', so skip it here before the opening '"'.
        self.skipWs();
        if (@intFromPtr(self.cur) >= @intFromPtr(self.end) or self.cur[0] != '"') return null;
        const contentStart = self.cur + 1;
        if (acc) |a| a.startString(contentStart) catch return null;
        var dst = contentStart;
        var src = contentStart;
        while (true) {
            const sp = findSpecial(src, self.end);
            const runLen = @intFromPtr(sp) - @intFromPtr(src);
            // dst == src before the first escape (and dst < src after it),
            // so @memcpy is strict UB here (llvm.memcpy is noalias) and a
            // wasteful self-copy on unescaped prefixes. copyForwards
            // handles the overlap, and skipping it when dst == src drops
            // the copy entirely.
            if (dst != src and runLen > 0) std.mem.copyForwards(u8, dst[0..runLen], src[0..runLen]);
            if (acc) |a| a.feedBytes(dst[0..runLen]);
            dst += runLen;
            src = sp;
            if (@intFromPtr(src) >= @intFromPtr(self.end)) return null;
            if (src[0] == '"') {
                if (acc) |a| a.endString(dst) catch return null;
                self.cur = src + 1;
                return .{ .ptr = contentStart, .len = @intCast(@intFromPtr(dst) - @intFromPtr(contentStart)) };
            }
            // Escape: src[0] == '\\'.
            src += 1;
            if (@intFromPtr(src) >= @intFromPtr(self.end)) return null;
            const e = src[0];
            src += 1;
            // The bytes this escape writes (w0..dst); fed to the line
            // hasher below, uniformly for every escape kind.
            const w0 = dst;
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
                        var paired = false;
                        if (@intFromPtr(src) + 6 <= @intFromPtr(self.end) and src[0] == '\\' and src[1] == 'u') {
                            if (peekHex4(src + 2, self.end)) |lo| {
                                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                                    src += 6;
                                    const cpoint: u32 = 0x10000 + (@as(u32, cp - 0xD800) << 10) + @as(u32, lo - 0xDC00);
                                    dst += utf8Encode(cpoint, dst);
                                    paired = true;
                                }
                            }
                        }
                        if (!paired) dst += utf8Encode(cp, dst);
                    } else {
                        // BMP code point, or a lone low surrogate (which
                        // utf8Encode renders as its WTF-8 form).
                        dst += utf8Encode(cp, dst);
                    }
                },
                else => return null,
            }
            if (acc) |a| {
                a.feedBytes(w0[0..(@intFromPtr(dst) - @intFromPtr(w0))]);
                // In JSON every newline is an escape, and the decoded line
                // ends here — whether the escape was '\n' or '\u000a' /
                // '\u000A' (both write exactly one 0x0A byte). Checking the
                // decoded byte (not the escape letter) catches both.
                if (@intFromPtr(dst) - @intFromPtr(w0) == 1 and w0[0] == 0x0A) a.endLine(dst) catch return null;
            }
        }
    }
};

// Number of lines splitLines would produce for this byte range.
fn hexDigit(d: u32) u8 {
    return if (d < 10) @intCast('0' + d) else @intCast('a' + d - 10);
}

// Emits bytes[i] as JSON (one byte, or a 3-byte CESU-8 lone surrogate
// re-escaped as \udXXX). Returns the next index, or null on overflow.
// This is the exact JSON.stringify escaping rule, shared by
// emitJsonString() and the streaming JsonWriter below.
fn emitJsonByte(w: *Writer, bytes: []const u8, i: usize) ?usize {
    const c = bytes[i];
    switch (c) {
        '"' => { if (!w.put("\\\"")) return null; return i + 1; },
        '\\' => { if (!w.put("\\\\")) return null; return i + 1; },
        0x08 => { if (!w.put("\\b")) return null; return i + 1; },
        0x09 => { if (!w.put("\\t")) return null; return i + 1; },
        0x0A => { if (!w.put("\\n")) return null; return i + 1; },
        0x0C => { if (!w.put("\\f")) return null; return i + 1; },
        0x0D => { if (!w.put("\\r")) return null; return i + 1; },
        0xED => {
            if (i + 2 < bytes.len and bytes[i + 1] >= 0xA0 and bytes[i + 1] <= 0xBF and
                bytes[i + 2] >= 0x80 and bytes[i + 2] <= 0xBF)
            {
                const sv: u32 = 0xD000 | (@as(u32, bytes[i + 1] & 0x3F) << 6) | @as(u32, bytes[i + 2] & 0x3F);
                if (!w.put("\\u")) return null;
                if (!w.putByte('d')) return null;
                if (!w.putByte(hexDigit((sv >> 8) & 0xF))) return null;
                if (!w.putByte(hexDigit((sv >> 4) & 0xF))) return null;
                if (!w.putByte(hexDigit(sv & 0xF))) return null;
                return i + 3;
            } else {
                if (!w.putByte(c)) return null;
                return i + 1;
            }
        },
        else => {
            if (c < 0x20) {
                if (!w.put("\\u00")) return null;
                if (!w.putByte(hexDigit(@as(u32, c >> 4)))) return null;
                if (!w.putByte(hexDigit(@as(u32, c & 0xF)))) return null;
                return i + 1;
            } else {
                if (!w.putByte(c)) return null;
                return i + 1;
            }
        },
    }
}

// A Writer that JSON-escapes on the fly (same put/putByte/putU32 API as
// Writer, so the patch emitter below works unchanged for both). put()
// scans 16 bytes at a time with SIMD128 for bytes needing an escape
// (", \, < 0x20, 0xED) and bulk-copies clean runs; the first chunk
// containing a special byte (and everything after it) falls back to the
// scalar per-byte escaper. Line bytes always arrive whole in one put(),
// so a 3-byte surrogate sequence is never split across calls.
const JsonWriter = struct {
    w: *Writer,

    // Verbatim copy for raw-JSON fast-path lines (Rev 9): the bytes are
    // already JSON-escaped form, so no escaping is applied.
    fn putRaw(self: *JsonWriter, bytes: []const u8) bool {
        return self.w.put(bytes);
    }

    fn put(self: *JsonWriter, bytes: []const u8) bool {
        var i: usize = 0;
        while (i + 16 <= bytes.len) {
            const chunk = loadVec16(bytes.ptr + i);
            const q: @Vector(16, u8) = @splat('"');
            const bs: @Vector(16, u8) = @splat('\\');
            const lo: @Vector(16, u8) = @splat(0x20);
            const ed: @Vector(16, u8) = @splat(0xED);
            const m: u16 = @bitCast((chunk == q) | (chunk == bs) | (chunk < lo) | (chunk == ed));
            if (m == 0) {
                if (!self.w.put(bytes[i..][0..16])) return false;
                i += 16;
            } else {
                // SIMD resume (Rev 9): escape just this chunk scalar-ly
                // and keep scanning the next chunk with SIMD, instead of
                // running the scalar escaper for the rest of the line.
                // emitJsonByte reads from the full slice, so a 3-byte
                // surrogate starting at the chunk tail may consume bytes
                // past i+16; the loop index follows the consumed count.
                const chunkEnd = i + 16;
                while (i < chunkEnd) {
                    i = emitJsonByte(self.w, bytes, i) orelse return false;
                }
            }
        }
        while (i < bytes.len) {
            i = emitJsonByte(self.w, bytes, i) orelse return false;
        }
        return true;
    }

    fn putByte(self: *JsonWriter, c: u8) bool {
        // Single byte (op, digit, space, newline): escape via the same
        // per-byte rule. 0xED never arrives here (only whole lines carry
        // it, via put()), and a truncated sequence would copy raw.
        const tmp = [1]u8{c};
        return (emitJsonByte(self.w, &tmp, 0) orelse return false) == 1;
    }

    fn putU32(self: *JsonWriter, v: u32) bool {
        var buf: [10]u8 = undefined;
        var tmp = v;
        var n: usize = 0;
        if (tmp == 0) return self.putByte('0');
        while (tmp > 0) : (tmp /= 10) {
            buf[n] = @intCast('0' + (tmp % 10));
            n += 1;
        }
        while (n > 0) {
            n -= 1;
            if (!self.putByte(buf[n])) return false;
        }
        return true;
    }
};

// Appends a JSON string literal (quotes + escapes) for the given bytes.
// Follows JSON.stringify exactly: only " \ and control chars are escaped
// (\b \f \n \r \t, the rest as \u00XX, lowercase hex). WTF-8 lone
// surrogates (ED A0 80..ED BF BF) are re-escaped as \udXXX, so the emitted
// JSON parses back to the same lone surrogate.
fn emitJsonString(w: *Writer, bytes: []const u8) bool {
    if (!w.putByte('"')) return false;
    var i: usize = 0;
    while (i < bytes.len) {
        i = emitJsonByte(w, bytes, i) orelse return false;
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
        // Fresh bump heap for this case (also clears the fused-prepare
        // flag). The line records decoded below live in it, so it must
        // run BEFORE the old/new strings are decoded.
        beginCase();
        var oldSpan: ?Span = null;
        var newSpan: ?Span = null;
        // Line-record capacity hint: practice texts run ~25k lines each;
        // inLen/256 + 1024 (capped at 40,960 records) covers them with
        // room for larger hidden cases, and the array grows in place past
        // it. Rev 10: the old inLen/64 + 1024 (capped at 64k) reserved
        // ~1.5 MiB per side that practice never used.
        const capHint: usize = @min(40960, @as(usize, inLen) / 256 + 1024);
        var accA = LineAcc{ .alloc = bumpAllocator(), .capHint = capHint };
        var accB = LineAcc{ .alloc = bumpAllocator(), .capHint = capHint };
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
            const key = p.decodeString(null) orelse return -3;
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
                    const ikey = p.decodeString(null) orelse return -3;
                    if (!p.expect(':')) return -3;
                    if (ikey.len == 3 and std.mem.eql(u8, ikey.ptr[0..3], "old")) {
                        // Rev 10: a duplicate "old" key drops the previous
                        // decode's records first, or the new lines would
                        // append after stale ones.
                        if (oldSpan != null) {
                            accA.recs.clearRetainingCapacity();
                            accA.raw = false;
                        }
                        oldSpan = p.decodeString(&accA) orelse return -3;
                    } else if (ikey.len == 3 and std.mem.eql(u8, ikey.ptr[0..3], "new")) {
                        if (newSpan != null) {
                            accB.recs.clearRetainingCapacity();
                            accB.raw = false;
                        }
                        newSpan = p.decodeString(&accB) orelse return -3;
                    } else {
                        if (!p.skipValue()) return -3;
                    }
                }
            } else {
                if (!p.skipValue()) return -3;
            }
        }
        var oldS = oldSpan orelse return -3;
        var newS = newSpan orelse return -3;
        // The raw fast path is all-or-nothing per case: raw line slices
        // are only comparable with raw line slices (and decoded with
        // decoded). If exactly one of old/new decoded raw, re-decode the
        // raw one with the in-place decoder so both sides match. The
        // re-decode is a standalone re-parse of that one string (parser
        // position saved and restored), and the accumulator's records are
        // cleared first so the slow decode appends fresh ones.
        if (accA.raw != accB.raw) {
            const savedCur = p.cur;
            if (accA.raw) {
                accA.recs.clearRetainingCapacity();
                accA.raw = false;
                p.cur = @constCast(oldS.ptr - 1);
                oldS = p.decodeStringSlow(&accA) orelse return -3;
            } else {
                accB.recs.clearRetainingCapacity();
                accB.raw = false;
                p.cur = @constCast(newS.ptr - 1);
                newS = p.decodeStringSlow(&accB) orelse return -3;
            }
            p.cur = savedCur;
        }
        if (caseIndex > 0) {
            if (!w.putByte(',')) return -1;
        }
        // Identical texts: header-only patch, no split/intern needed.
        if (oldS.len == newS.len and bytesEql(oldS.ptr[0..oldS.len], newS.ptr[0..newS.len])) {
            const nLines: u32 = @intCast(accA.recs.items.len);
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
        // Full pipeline for this case (beginCase already ran above, so
        // the decoded line records are live in the bump heap). The lines
        // and their hashes come straight out of the JSON decoder: no
        // countLines, no splitLines, no lineHash re-read. buildPatchJson
        // streams the JSON-escaped patch straight into the output: no
        // patchBuf allocation and no second pass over the patch bytes.
        // Rev 10: per-case raw flag for the patch emitter (accA.raw ==
        // accB.raw here, after the all-or-nothing fixup above).
        g_raw = accA.raw;
        const hdrBuf = bumpAlloc(24, 4) orelse return -2;
        const hdrPtr: [*]i32 = @ptrCast(@alignCast(hdrBuf));
        const idsBytes = (@as(usize, accA.recs.items.len) + @as(usize, accB.recs.items.len)) * 4;
        const idsBuf = bumpAlloc(idsBytes, 4) orelse return -2;
        const idsPtr: [*]i32 = @ptrCast(@alignCast(idsBuf));
        // writeAIds=false: the fused solve() reads g_ap/g_bp, never the
        // raw A ids; the B ids are still written (the sync predictor
        // reads them).
        const rc = prepareFromLines(accA.recs.items, accB.recs.items, hdrPtr, idsPtr, false);
        if (rc != 0) return rc;
        const n2: i32 = hdrPtr[4];
        const m2: i32 = hdrPtr[5];
        const outPairs64 = (@as(i64, n2) + @as(i64, m2)) * 2 + 16;
        if (outPairs64 > std.math.maxInt(i32)) return -2;
        const outPairs: i32 = @intCast(outPairs64);
        const runsBuf = bumpAlloc(@as(usize, @intCast(outPairs)) * 8, 4) orelse return -2;
        const runsPtr: [*]i32 = @ptrCast(@alignCast(runsBuf));
        const wrc = solve(idsPtr, idsPtr + @as(usize, @intCast(n2)), n2, m2, runsPtr, 0, outPairs);
        if (wrc < 0) return wrc;
        const brc = buildPatchJson(&w, runsPtr, @intCast(wrc));
        if (brc < 0) return brc;
        caseIndex += 1;
    }
    if (!w.putByte(']')) return -1;
    return @intCast(w.pos);
}
