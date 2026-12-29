//! mahina stdlib — the `bytes` library (doc 94).
//!
//! Pure, deterministic binary buffer operations (tier `core`): constructors
//! (`new`, `from_table`, `from_hex`, `concat`), fixed-format binary codec
//! (`pack`, `pack_into`, `unpack`, `packsize`), slicing/copy/fill/hex/decode,
//! and (Phase 2) SHA-256.
//!
//! One name, one meaning: no argument-type sniffing. `bytes.f(b, ...)` and
//! `b:f(...)` are always the same call (`bytes_metatable.__index = bytes`).
//! Pure Zig, zero `std.Io`/OS use — wasm32-freestanding clean (Rule Z-2).

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const bytes_obj = @import("../bytes_obj.zig");
const table_mod = @import("../table.zig");
const gc = @import("../gc.zig");
const String = @import("../string.zig").String;

const Value = value.Value;
const Vm = interp.Vm;
const Bytes = bytes_obj.Bytes;
const Sha256Obj = bytes_obj.Sha256Obj;
const Table = table_mod.Table;
const chunk_bytes = bytes_obj.interrupt_chunk_bytes;

/// Hidden methods module for incremental SHA-256 hashers (`sha256:update`, …).
/// Mounted as `sha256_metatable.__index`, never exposed as a global.
pub const sha256_methods_module = "@sha256";

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

inline fn given(args: []const Value, i: usize) bool {
    return i < args.len and !args[i].isNil();
}

fn bytesArg(vm: *Vm, args: []const Value, i: usize) anyerror!*Bytes {
    if (i >= args.len) return vm.badArg(i + 1, "bytes", null);
    return Bytes.asBytes(args[i]) orelse vm.badArg(i + 1, "bytes", args[i]);
}

fn bytesOrStrArg(vm: *Vm, args: []const Value, i: usize) anyerror![]const u8 {
    if (i >= args.len) return vm.badArg(i + 1, "bytes or string", null);
    if (Bytes.asBytes(args[i])) |b| return b.bytes();
    if (interp.strBytes(args[i])) |s| return s;
    return vm.badArg(i + 1, "bytes or string", args[i]);
}

fn strArg(vm: *Vm, args: []const Value, i: usize) anyerror![]const u8 {
    if (i >= args.len) return vm.badArg(i + 1, "string", null);
    return interp.strBytes(args[i]) orelse vm.badArg(i + 1, "string", args[i]);
}

fn byteArg(vm: *Vm, args: []const Value, i: usize) anyerror!u8 {
    const n = try vm.intArg(args, i);
    if (n < 0 or n > 255) return vm.badArgReason(i + 1, "byte value out of range (0..255)");
    return @intCast(n);
}

fn posRelat(pos: i64, len: usize) i64 {
    if (pos >= 0) return pos;
    const l: i64 = @intCast(len);
    if (pos < -l) return 0;
    return l + pos + 1;
}

/// Clamp 1-based inclusive `[i, j]` against `len`, returning 0-based `[lo, hi)`
/// (with `lo == hi` when the range is empty).
fn clampRange(len: usize, i_raw: i64, j_raw: i64) struct { lo: usize, hi: usize } {
    var i = posRelat(i_raw, len);
    var j = posRelat(j_raw, len);
    if (i < 1) i = 1;
    const l: i64 = @intCast(len);
    if (j > l) j = l;
    if (i > j) return .{ .lo = 0, .hi = 0 };
    return .{ .lo = @intCast(i - 1), .hi = @intCast(j) };
}

// ---------------------------------------------------------------------------
// Constructors: new, from_table, from_hex, concat
// ---------------------------------------------------------------------------

/// `bytes.new(n [, fill])` — allocate an `n`-byte buffer filled with `fill` (default 0).
fn bNew(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const n = try vm.intArg(args, 0);
    if (n < 0) return vm.badArgReason(1, "length must be non-negative");
    const len = std.math.cast(usize, n) orelse return error.OutOfMemory;
    const fill: u8 = if (given(args, 1)) try byteArg(vm, args, 1) else 0;
    const b = try vm.heap.newBytesFilled(len, fill);
    return Value.heap(&b.header);
}

/// `bytes.from_table(t)` — create `bytes` from dense `t[1..#t]` of integers `0..255`.
fn bFromTable(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    if (args.len == 0) return vm.badArg(1, "table", null);
    if (!args[0].isHeap() or args[0].heapType() != .table) return vm.badArg(1, "table", args[0]);
    const t = Table.fromHeader(args[0].asHeap());
    if (t.array.isGrid()) try vm.heap.deflateGrid(t);
    if (t.byteRun()) |run| {
        const b = try vm.heap.newBytesCopy(run);
        return Value.heap(&b.header);
    }
    const n_i = t.length();
    if (n_i <= 0) {
        const b = try vm.heap.newBytesFilled(0, 0);
        return Value.heap(&b.header);
    }
    const n: usize = @intCast(n_i);
    // Validate and copy into a temporary buffer before linking so a bad element
    // allocates no heap object and leaks nothing.
    const tmp = try vm.gpa.alloc(u8, n);
    defer vm.gpa.free(tmp);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i != 0 and (i & (chunk_bytes - 1)) == 0 and vm.heap.interruptPending()) return error.Interrupted;
        const v = t.getInt(@intCast(i + 1));
        const code: i64 = if (v.isInt()) v.asInt() else if (v.isFloat())
            (value.floatAsExactInt(v.asFloat()) orelse
                return vm.raiseLocatedError("bytes.from_table: element is not an integer", 1))
        else
            return vm.raiseLocatedError("bytes.from_table: element is not an integer", 1);
        if (code < 0 or code > 255) return vm.raiseLocatedError("bytes.from_table: element out of range (0..255)", 1);
        tmp[i] = @intCast(code);
    }
    const b = try vm.heap.newBytesCopy(tmp);
    return Value.heap(&b.header);
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

/// `bytes.from_hex(s)` — parse hex string (ASCII whitespace ignored; odd digits
/// or non-hex raises). Polls interrupts per 1 MiB.
fn bFromHex(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const s = try strArg(vm, args, 0);
    // Pass 1: count hex digits and validate every byte so we allocate the exact
    // output buffer once and never link a partial object on error.
    var digits: usize = 0;
    for (s, 0..) |c, idx| {
        if (idx != 0 and (idx & (chunk_bytes - 1)) == 0 and vm.heap.interruptPending()) return error.Interrupted;
        if (isAsciiSpace(c)) continue;
        if (hexNibble(c) == null) return vm.badArgReason(1, "invalid hex character");
        digits += 1;
    }
    if ((digits & 1) != 0) return vm.badArgReason(1, "odd number of hex digits");
    const out_len = digits / 2;
    const b = try vm.heap.newBytesUninit(out_len);
    const dst = b.mutBytes();
    var out_i: usize = 0;
    var hi: ?u8 = null;
    for (s, 0..) |c, idx| {
        if (idx != 0 and (idx & (chunk_bytes - 1)) == 0 and vm.heap.interruptPending()) return error.Interrupted;
        if (isAsciiSpace(c)) continue;
        const nib = hexNibble(c).?;
        if (hi) |h| {
            dst[out_i] = (h << 4) | nib;
            out_i += 1;
            hi = null;
        } else {
            hi = nib;
        }
    }
    return Value.heap(&b.header);
}

/// `bytes.concat(...)` — concatenate any number of `bytes` values in one allocation.
fn bConcat(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    var total: usize = 0;
    for (args, 0..) |_, i| {
        const part = try bytesArg(vm, args, i);
        total = std.math.add(usize, total, part.len) catch return error.OutOfMemory;
    }
    const out = try vm.heap.newBytesUninit(total);
    const dst = out.mutBytes();
    var off: usize = 0;
    for (args) |a| {
        const src = Bytes.fromHeader(a.asHeap()).bytes();
        if (src.len != 0) {
            @memcpy(dst[off..][0..src.len], src);
            off += src.len;
        }
    }
    return Value.heap(&out.header);
}

// ---------------------------------------------------------------------------
// Methods: slice, clone, hex, decode, to_table, fill, copy
// ---------------------------------------------------------------------------

/// `bytes.slice(b [, i [, j]])` / `b:slice([i [, j]])`.
fn bSlice(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const i: i64 = if (given(args, 1)) try vm.intArg(args, 1) else 1;
    const j: i64 = if (given(args, 2)) try vm.intArg(args, 2) else -1;
    const r = clampRange(b.len, i, j);
    const res = try vm.heap.newBytesCopy(b.bytes()[r.lo..r.hi]);
    return Value.heap(&res.header);
}

/// `bytes.clone(b)` / `b:clone()`.
fn bClone(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const res = try vm.heap.newBytesCopy(b.bytes());
    return Value.heap(&res.header);
}

/// `bytes.hex(b)` / `b:hex()` — lowercase hex string (`2 * #b` ASCII chars).
fn bHex(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const src = b.bytes();
    const out_len = std.math.mul(usize, src.len, 2) catch return error.OutOfMemory;
    const tmp = try vm.gpa.alloc(u8, out_len);
    defer vm.gpa.free(tmp);
    const lut = "0123456789abcdef";
    var off: usize = 0;
    while (off < src.len) {
        if (off != 0 and vm.heap.interruptPending()) return error.Interrupted;
        const end = @min(off + chunk_bytes, src.len);
        for (src[off..end], off..) |byte, i| {
            tmp[i * 2] = lut[byte >> 4];
            tmp[i * 2 + 1] = lut[byte & 0x0f];
        }
        off = end;
    }
    return Value.heap(&(try vm.heap.internKnown(tmp, .{ .cp_len = out_len, .ascii = true })).header);
}

/// Validate UTF-8 with 1 MiB interrupt polling (chunks split only on UTF-8
/// sequence boundaries, never mid-codepoint).
fn utf8ValidateInterruptible(heap: *const gc.Heap, data: []const u8) error{Interrupted}!bool {
    if (data.len <= chunk_bytes) return std.unicode.utf8ValidateSlice(data);
    var off: usize = 0;
    while (off < data.len) {
        if (off != 0 and heap.interruptPending()) return error.Interrupted;
        var end = @min(off + chunk_bytes, data.len);
        // Walk back up to 3 bytes if `end` landed on a UTF-8 continuation byte.
        if (end < data.len) {
            var back: usize = 0;
            while (back < 3 and end > off and (data[end] & 0xC0) == 0x80) : (back += 1) {
                end -= 1;
            }
            // If all 4 bytes were continuations, the slice is invalid UTF-8 anyway.
            if (end == off) return false;
        }
        if (!std.unicode.utf8ValidateSlice(data[off..end])) return false;
        off = end;
    }
    return true;
}

/// Maximal subpart length of an ill-formed UTF-8 subsequence starting at `s[i]`
/// (Unicode Standard §3.9 Table 3-7 / WHATWG Encoding). Returns `0` iff `s[i..]`
/// starts with a valid sequence (whose length is returned in `valid_len`).
inline fn utf8Step(s: []const u8, i: usize) struct { valid: bool, len: usize } {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .valid = true, .len = 1 };
    if (b0 >= 0xC2 and b0 <= 0xDF) {
        if (i + 1 < s.len and (s[i + 1] & 0xC0) == 0x80) return .{ .valid = true, .len = 2 };
        return .{ .valid = false, .len = 1 };
    }
    if (b0 == 0xE0) {
        if (i + 1 >= s.len or s[i + 1] < 0xA0 or s[i + 1] > 0xBF) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        return .{ .valid = true, .len = 3 };
    }
    if ((b0 >= 0xE1 and b0 <= 0xEC) or (b0 >= 0xEE and b0 <= 0xEF)) {
        if (i + 1 >= s.len or (s[i + 1] & 0xC0) != 0x80) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        return .{ .valid = true, .len = 3 };
    }
    if (b0 == 0xED) {
        if (i + 1 >= s.len or s[i + 1] < 0x80 or s[i + 1] > 0x9F) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        return .{ .valid = true, .len = 3 };
    }
    if (b0 == 0xF0) {
        if (i + 1 >= s.len or s[i + 1] < 0x90 or s[i + 1] > 0xBF) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        if (i + 3 >= s.len or (s[i + 3] & 0xC0) != 0x80) return .{ .valid = false, .len = 3 };
        return .{ .valid = true, .len = 4 };
    }
    if (b0 >= 0xF1 and b0 <= 0xF3) {
        if (i + 1 >= s.len or (s[i + 1] & 0xC0) != 0x80) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        if (i + 3 >= s.len or (s[i + 3] & 0xC0) != 0x80) return .{ .valid = false, .len = 3 };
        return .{ .valid = true, .len = 4 };
    }
    if (b0 == 0xF4) {
        if (i + 1 >= s.len or s[i + 1] < 0x80 or s[i + 1] > 0x8F) return .{ .valid = false, .len = 1 };
        if (i + 2 >= s.len or (s[i + 2] & 0xC0) != 0x80) return .{ .valid = false, .len = 2 };
        if (i + 3 >= s.len or (s[i + 3] & 0xC0) != 0x80) return .{ .valid = false, .len = 3 };
        return .{ .valid = true, .len = 4 };
    }
    return .{ .valid = false, .len = 1 };
}

/// Shared UTF-8 decoding core for `bytes.decode(b [, mode])`, `b:decode([mode])`,
/// and `string.decode(b [, mode])` (doc 94 §4.2).
pub fn decodeUtf8(vm: *Vm, data: []const u8, mode_arg: ?Value) anyerror!Value {
    var replace = false;
    if (mode_arg) |mv| {
        if (!mv.isNil()) {
            const m = interp.strBytes(mv) orelse return vm.badArg(2, "string", mv);
            if (std.mem.eql(u8, m, "strict")) {
                replace = false;
            } else if (std.mem.eql(u8, m, "replace")) {
                replace = true;
            } else {
                return vm.badArgReason(2, "invalid decode mode (expected \"strict\" or \"replace\")");
            }
        }
    }

    const s = decodeUtf8Core(vm.heap, data, replace) catch |err| return switch (err) {
        error.InvalidUtf8 => vm.raiseLocatedError("invalid UTF-8 in bytes", 1),
        error.OutOfMemory, error.Interrupted => err,
    };
    return Value.heap(&s.header);
}

/// Shared heap-only implementation (doc 94 §§3, 4.2). The JIT arms the
/// trace GC charge check before calling this. A failure never links an
/// object; UTF-8 validation always precedes interning.
pub fn decodeUtf8Core(heap: *gc.Heap, data: []const u8, replace: bool) error{ OutOfMemory, Interrupted, InvalidUtf8 }!*String {
    if (try utf8ValidateInterruptible(heap, data)) return heap.intern(data);
    if (!replace) return error.InvalidUtf8;

    // Lossy path: copy runs of valid UTF-8 and emit U+FFFD for each maximal
    // subpart of an ill-formed subsequence.
    const fffd = "\xEF\xBF\xBD";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(heap.gpa);
    try out.ensureTotalCapacity(heap.gpa, data.len);
    var i: usize = 0;
    var run_start: usize = 0;
    var next_poll: usize = chunk_bytes;
    while (i < data.len) {
        if (i >= next_poll) {
            if (heap.interruptPending()) return error.Interrupted;
            next_poll = i + chunk_bytes;
        }
        const st = utf8Step(data, i);
        if (st.valid) {
            i += st.len;
        } else {
            if (i > run_start) try out.appendSlice(heap.gpa, data[run_start..i]);
            try out.appendSlice(heap.gpa, fffd);
            i += st.len;
            run_start = i;
        }
    }
    if (i > run_start) try out.appendSlice(heap.gpa, data[run_start..i]);
    return heap.intern(out.items);
}

/// `bytes.decode(b [, mode])` / `b:decode([mode])`.
fn bDecode(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const mode_arg: ?Value = if (args.len >= 2) args[1] else null;
    return decodeUtf8(vm, b.bytes(), mode_arg);
}

/// `bytes.to_table(b)` / `b:to_table()` — materialise `{ b[1], ..., b[#b] }`.
fn bToTable(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const t = try vm.heap.newTable();
    try t.initBytes(vm.gpa, b.bytes());
    return Value.heap(&t.header);
}

/// `bytes.fill(b, byte [, i [, j]])` / `b:fill(byte [, i [, j]])`.
fn bFill(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const val = try byteArg(vm, args, 1);
    const i: i64 = if (given(args, 2)) try vm.intArg(args, 2) else 1;
    const j: i64 = if (given(args, 3)) try vm.intArg(args, 3) else -1;
    const r = clampRange(b.len, i, j);
    if (r.hi > r.lo) @memset(b.mutBytes()[r.lo..r.hi], val);
    return args[0];
}

/// `bytes.copy(b, dst_pos, src [, src_i [, src_j]])` / `b:copy(...)`.
/// Overlap-safe (`@memmove`) when `src == b`. Raises if `dst_pos` or target span
/// is out of bounds; returns `b`.
fn bCopy(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const dst_b = try bytesArg(vm, args, 0);
    const dst_pos_i = try vm.intArg(args, 1);
    const src_b = try bytesArg(vm, args, 2);
    const src_i: i64 = if (given(args, 3)) try vm.intArg(args, 3) else 1;
    const src_j: i64 = if (given(args, 4)) try vm.intArg(args, 4) else -1;
    const sr = clampRange(src_b.len, src_i, src_j);
    const count = sr.hi - sr.lo;

    const dst_pos_rel = posRelat(dst_pos_i, dst_b.len);
    if (dst_pos_rel < 1 or dst_pos_rel > @as(i64, @intCast(dst_b.len)) + 1)
        return vm.badArgReason(2, "destination position out of bounds");
    const dst_lo: usize = @intCast(dst_pos_rel - 1);
    if (count > dst_b.len - dst_lo)
        return vm.badArgReason(2, "destination buffer too small for copy");
    if (count != 0) {
        @memmove(dst_b.mutBytes()[dst_lo..][0..count], src_b.bytes()[sr.lo..sr.hi]);
    }
    return args[0];
}

// ---------------------------------------------------------------------------
// Deterministic binary pack / pack_into / unpack / packsize (doc 94 §5.2)
// ---------------------------------------------------------------------------

const Endian = std.builtin.Endian;

const Opt = union(enum) {
    sint: u8, // 1..8
    uint: u8, // 1..8
    f32,
    f64,
    fixed_bytes: usize, // cN
    len_bytes: u8, // s[n], n in 1..8
    zbytes, // z
    pad_byte, // x
    align_only: u8, // Xop (alignment already resolved)
    nop, // <, >, ![n], space
};

const FmtParser = struct {
    fmt: []const u8,
    pos: usize = 0,
    endian: Endian = .little,
    max_align: u8 = 1,

    fn readNum(self: *FmtParser, default_val: ?usize) ?usize {
        if (self.pos >= self.fmt.len or self.fmt[self.pos] < '0' or self.fmt[self.pos] > '9')
            return default_val;
        var n: usize = 0;
        while (self.pos < self.fmt.len and self.fmt[self.pos] >= '0' and self.fmt[self.pos] <= '9') : (self.pos += 1) {
            const d: usize = self.fmt[self.pos] - '0';
            n = std.math.mul(usize, n, 10) catch return null;
            n = std.math.add(usize, n, d) catch return null;
        }
        return n;
    }

    fn intSize(self: *FmtParser, vm: *Vm, default_n: u8) anyerror!u8 {
        const n = self.readNum(default_n) orelse return vm.raiseLocatedError("integral size out of limits [1,8]", 1);
        if (n < 1 or n > 8) return vm.raiseLocatedError("integral size out of limits [1,8]", 1);
        return @intCast(n);
    }

    fn naturalAlign(opt: Opt) u8 {
        return switch (opt) {
            .sint => |n| n,
            .uint => |n| n,
            .f32 => 4,
            .f64 => 8,
            .len_bytes => |n| n,
            .align_only => |a| a,
            .fixed_bytes, .zbytes, .pad_byte, .nop => 1,
        };
    }

    fn alignmentFor(self: *const FmtParser, vm: *Vm, opt: Opt) interp.Error!u8 {
        const nat = naturalAlign(opt);
        const eff = @min(nat, self.max_align);
        if (eff == 0) return 1;
        if ((eff & (eff - 1)) != 0)
            return vm.raiseLocatedError("format asks for alignment not power of 2", 1);
        return eff;
    }

    fn next(self: *FmtParser, vm: *Vm) anyerror!?Opt {
        return self.nextInner(vm, true);
    }

    fn nextInner(self: *FmtParser, vm: *Vm, allow_x: bool) anyerror!?Opt {
        if (self.pos >= self.fmt.len) return null;
        const c = self.fmt[self.pos];
        self.pos += 1;
        return switch (c) {
            ' ' => .nop,
            '<' => blk: {
                self.endian = .little;
                break :blk .nop;
            },
            '>' => blk: {
                self.endian = .big;
                break :blk .nop;
            },
            '=' => vm.raiseLocatedError("native endianness '=' is not supported; use '<' or '>'", 1),
            'T' => vm.raiseLocatedError("host-dependent option 'T' is not supported; use an explicit integer width", 1),
            '!' => blk: {
                if (self.pos >= self.fmt.len or self.fmt[self.pos] < '0' or self.fmt[self.pos] > '9')
                    return vm.raiseLocatedError("bare '!' alignment is host-dependent; specify '![n]' with n a power of 2 in 1..16", 1);
                const n = self.readNum(null) orelse return vm.raiseLocatedError("alignment out of limits [1,16]", 1);
                if (n < 1 or n > 16 or (n & (n - 1)) != 0)
                    return vm.raiseLocatedError("alignment must be a power of 2 in 1..16", 1);
                self.max_align = @intCast(n);
                break :blk .nop;
            },
            'b' => .{ .sint = 1 },
            'B' => .{ .uint = 1 },
            'h' => .{ .sint = 2 },
            'H' => .{ .uint = 2 },
            'l', 'j' => .{ .sint = 8 },
            'L', 'J' => .{ .uint = 8 },
            'i' => .{ .sint = try self.intSize(vm, 4) },
            'I' => .{ .uint = try self.intSize(vm, 4) },
            'f' => .f32,
            'd', 'n' => .f64,
            'c' => blk: {
                if (self.pos >= self.fmt.len or self.fmt[self.pos] < '0' or self.fmt[self.pos] > '9')
                    return vm.raiseLocatedError("missing size for format option 'c'", 1);
                const n = self.readNum(null) orelse return vm.raiseLocatedError("format option 'c' size overflow", 1);
                break :blk .{ .fixed_bytes = n };
            },
            's' => .{ .len_bytes = try self.intSize(vm, 4) },
            'z' => .zbytes,
            'x' => .pad_byte,
            'X' => blk: {
                if (!allow_x or self.pos >= self.fmt.len)
                    return vm.raiseLocatedError("invalid next option for option 'X'", 1);
                const inner = (try self.nextInner(vm, false)) orelse
                    return vm.raiseLocatedError("invalid next option for option 'X'", 1);
                switch (inner) {
                    .sint, .uint, .f32, .f64, .len_bytes => break :blk .{ .align_only = try self.alignmentFor(vm, inner) },
                    else => return vm.raiseLocatedError("invalid next option for option 'X'", 1),
                }
            },
            else => {
                const msg = try std.fmt.allocPrint(vm.gpa, "invalid format option '{c}'", .{c});
                defer vm.gpa.free(msg);
                return vm.raiseLocatedError(msg, 1);
            },
        };
    }
};

inline fn alignPad(off: usize, al: u8) usize {
    if (al <= 1) return 0;
    const rem = off % al;
    return if (rem == 0) 0 else al - rem;
}

fn checkSignedFits(v: i64, width: u8) bool {
    if (width == 8) return true;
    const bits: u6 = @intCast(width * 8 - 1);
    const min_v: i64 = -(@as(i64, 1) << bits);
    const max_v: i64 = (@as(i64, 1) << bits) - 1;
    return v >= min_v and v <= max_v;
}

fn checkUnsignedFits(v: i64, width: u8) bool {
    if (width == 8) return true; // wraps to i64 bit pattern (Lua 5.4 lua_Integer)
    if (v < 0) return false;
    const bits: u6 = @intCast(width * 8);
    return @as(u64, @intCast(v)) < (@as(u64, 1) << bits);
}

fn checkLenFits(len: usize, width: u8) bool {
    if (width == 8) return true;
    const bits: u6 = @intCast(width * 8);
    return @as(u64, len) < (@as(u64, 1) << bits);
}

fn writeIntBytes(dst: []u8, raw: u64, width: u8, endian: Endian) void {
    var v = raw;
    if (endian == .little) {
        for (0..width) |i| {
            dst[i] = @truncate(v);
            v >>= 8;
        }
    } else {
        var i: usize = width;
        while (i > 0) {
            i -= 1;
            dst[i] = @truncate(v);
            v >>= 8;
        }
    }
}

fn readIntBytes(src: []const u8, width: u8, endian: Endian) u64 {
    var v: u64 = 0;
    if (endian == .little) {
        var i: usize = width;
        while (i > 0) {
            i -= 1;
            v = (v << 8) | src[i];
        }
    } else {
        for (0..width) |i| {
            v = (v << 8) | src[i];
        }
    }
    return v;
}

/// Pass 1 of packing: validate every format option and argument and compute the
/// exact output byte length without mutating any buffer. Alignment is computed
/// relative to the buffer start (`base_off`, 0 for `bytes.pack`, `pos - 1` for
/// `pack_into`), matching Lua 5.4 `string.unpack`.
fn measurePack(vm: *Vm, fmt: []const u8, args: []const Value, first_val_arg: usize, base_off: usize) anyerror!usize {
    var p = FmtParser{ .fmt = fmt };
    var off: usize = base_off;
    var arg_i: usize = first_val_arg;
    while (try p.next(vm)) |opt| {
        const pad = alignPad(off, try p.alignmentFor(vm, opt));
        off = std.math.add(usize, off, pad) catch return vm.raiseLocatedError("format result too large", 1);
        switch (opt) {
            .nop, .align_only => {},
            .pad_byte => off = std.math.add(usize, off, 1) catch return vm.raiseLocatedError("format result too large", 1),
            .sint => |w| {
                const v = try vm.intArg(args, arg_i);
                if (!checkSignedFits(v, w)) return vm.badArgReason(arg_i + 1, "integer overflow");
                arg_i += 1;
                off = std.math.add(usize, off, w) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .uint => |w| {
                const v = try vm.intArg(args, arg_i);
                if (!checkUnsignedFits(v, w)) return vm.badArgReason(arg_i + 1, "unsigned overflow");
                arg_i += 1;
                off = std.math.add(usize, off, w) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .f32 => {
                if (arg_i >= args.len or !args[arg_i].isNumber())
                    return vm.badArg(arg_i + 1, "number", if (arg_i < args.len) args[arg_i] else null);
                arg_i += 1;
                off = std.math.add(usize, off, 4) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .f64 => {
                if (arg_i >= args.len or !args[arg_i].isNumber())
                    return vm.badArg(arg_i + 1, "number", if (arg_i < args.len) args[arg_i] else null);
                arg_i += 1;
                off = std.math.add(usize, off, 8) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .fixed_bytes => |n| {
                const s = try bytesOrStrArg(vm, args, arg_i);
                if (s.len > n) return vm.badArgReason(arg_i + 1, "string longer than given size");
                arg_i += 1;
                off = std.math.add(usize, off, n) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .len_bytes => |w| {
                const s = try bytesOrStrArg(vm, args, arg_i);
                if (!checkLenFits(s.len, w)) return vm.badArgReason(arg_i + 1, "string length does not fit in given size");
                arg_i += 1;
                off = std.math.add(usize, off, w) catch return vm.raiseLocatedError("format result too large", 1);
                off = std.math.add(usize, off, s.len) catch return vm.raiseLocatedError("format result too large", 1);
            },
            .zbytes => {
                const s = try bytesOrStrArg(vm, args, arg_i);
                if (std.mem.indexOfScalar(u8, s, 0) != null)
                    return vm.badArgReason(arg_i + 1, "string contains zeros");
                arg_i += 1;
                off = std.math.add(usize, off, s.len) catch return vm.raiseLocatedError("format result too large", 1);
                off = std.math.add(usize, off, 1) catch return vm.raiseLocatedError("format result too large", 1);
            },
        }
    }
    return off - base_off;
}

/// Pass 2 of packing: write validated values into `dst` (which has exact length
/// returned by `measurePack`). Cannot fail.
fn writePack(vm: *Vm, fmt: []const u8, args: []const Value, first_val_arg: usize, dst: []u8, base_off: usize) void {
    var p = FmtParser{ .fmt = fmt };
    var off: usize = 0;
    var arg_i: usize = first_val_arg;
    while (p.next(vm) catch unreachable) |opt| {
        const pad = alignPad(base_off + off, p.alignmentFor(vm, opt) catch unreachable);
        if (pad != 0) {
            @memset(dst[off..][0..pad], 0);
            off += pad;
        }
        switch (opt) {
            .nop, .align_only => {},
            .pad_byte => {
                dst[off] = 0;
                off += 1;
            },
            .sint => |w| {
                const v = vm.intArg(args, arg_i) catch unreachable;
                arg_i += 1;
                writeIntBytes(dst[off..][0..w], @bitCast(v), w, p.endian);
                off += w;
            },
            .uint => |w| {
                const v = vm.intArg(args, arg_i) catch unreachable;
                arg_i += 1;
                writeIntBytes(dst[off..][0..w], @bitCast(v), w, p.endian);
                off += w;
            },
            .f32 => {
                const f: f32 = @floatCast(args[arg_i].toFloat());
                arg_i += 1;
                // Canonical positive quiet NaN so cross-arch output is byte-identical.
                const bits: u32 = if (std.math.isNan(f)) 0x7fc0_0000 else @bitCast(f);
                writeIntBytes(dst[off..][0..4], bits, 4, p.endian);
                off += 4;
            },
            .f64 => {
                const d: f64 = args[arg_i].toFloat();
                arg_i += 1;
                // Canonical positive quiet NaN so cross-arch output is byte-identical.
                const bits: u64 = if (std.math.isNan(d)) 0x7ff8_0000_0000_0000 else @bitCast(d);
                writeIntBytes(dst[off..][0..8], bits, 8, p.endian);
                off += 8;
            },
            .fixed_bytes => |n| {
                const s = bytesOrStrArg(vm, args, arg_i) catch unreachable;
                arg_i += 1;
                if (s.len != 0) @memmove(dst[off..][0..s.len], s);
                if (n > s.len) @memset(dst[off + s.len ..][0 .. n - s.len], 0);
                off += n;
            },
            .len_bytes => |w| {
                const s = bytesOrStrArg(vm, args, arg_i) catch unreachable;
                arg_i += 1;
                writeIntBytes(dst[off..][0..w], @intCast(s.len), w, p.endian);
                off += w;
                if (s.len != 0) @memmove(dst[off..][0..s.len], s);
                off += s.len;
            },
            .zbytes => {
                const s = bytesOrStrArg(vm, args, arg_i) catch unreachable;
                arg_i += 1;
                if (s.len != 0) @memmove(dst[off..][0..s.len], s);
                dst[off + s.len] = 0;
                off += s.len + 1;
            },
        }
    }
    std.debug.assert(off == dst.len);
}

/// `bytes.packsize(fmt)` — exact byte size of a fixed-size format string.
fn bPackSize(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const fmt = try strArg(vm, args, 0);
    var p = FmtParser{ .fmt = fmt };
    var total: usize = 0;
    while (try p.next(vm)) |opt| {
        const pad = alignPad(total, try p.alignmentFor(vm, opt));
        total = std.math.add(usize, total, pad) catch return vm.raiseLocatedError("format result too large", 1);
        const add: usize = switch (opt) {
            .nop, .align_only => 0,
            .pad_byte => 1,
            .sint => |w| w,
            .uint => |w| w,
            .f32 => 4,
            .f64 => 8,
            .fixed_bytes => |n| n,
            .len_bytes, .zbytes => return vm.badArgReason(1, "variable-length format"),
        };
        total = std.math.add(usize, total, add) catch return vm.raiseLocatedError("format result too large", 1);
    }
    const out = std.math.cast(i64, total) orelse return vm.raiseLocatedError("format result too large", 1);
    return Value.int(out);
}

/// `bytes.pack(fmt, ...)` — pack values into a new `bytes` buffer.
fn bPack(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const fmt = try strArg(vm, args, 0);
    const total = try measurePack(vm, fmt, args, 1, 0);
    const b = try vm.heap.newBytesUninit(total);
    writePack(vm, fmt, args, 1, b.mutBytes(), 0);
    return Value.heap(&b.header);
}

/// `bytes.pack_into(b, pos, fmt, ...)` / `b:pack_into(pos, fmt, ...)` — pack
/// values directly into `b` at 1-based `pos`, returning `next_pos`. Alignment
/// is relative to the buffer start (matching `unpack`). Validates total size
/// and all args before mutating `b`.
fn bPackInto(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const b = try bytesArg(vm, args, 0);
    const pos_raw = try vm.intArg(args, 1);
    const fmt = try strArg(vm, args, 2);

    const pos_rel = posRelat(pos_raw, b.len);
    if (pos_rel < 1 or pos_rel > @as(i64, @intCast(b.len)) + 1)
        return vm.badArgReason(2, "position out of bounds");
    const lo: usize = @intCast(pos_rel - 1);

    const total = try measurePack(vm, fmt, args, 3, lo);
    if (total > b.len - lo)
        return vm.badArgReason(2, "packed data exceeds buffer length");
    var self_alias = false;
    for (args[3..]) |a| {
        if (a.isHeap() and a.asHeap() == &b.header) {
            self_alias = true;
            break;
        }
    }
    if (self_alias and total != 0) {
        const tmp = try vm.gpa.alloc(u8, total);
        defer vm.gpa.free(tmp);
        writePack(vm, fmt, args, 3, tmp, lo);
        @memcpy(b.mutBytes()[lo..][0..total], tmp);
    } else {
        writePack(vm, fmt, args, 3, b.mutBytes()[lo..][0..total], lo);
    }
    const next_pos = std.math.cast(i64, lo + total + 1) orelse
        return vm.raiseLocatedError("format result too large", 1);
    return Value.int(next_pos);
}

/// Unpack core into `vals` (all unpacked values followed by 1-based `next_pos`).
fn unpackInto(vm: *Vm, args: []const Value, vals: *std.ArrayList(Value)) anyerror!void {
    const b = try bytesArg(vm, args, 0);
    const fmt = try strArg(vm, args, 1);
    const pos_raw: i64 = if (given(args, 2)) try vm.intArg(args, 2) else 1;
    const pos_rel = posRelat(pos_raw, b.len);
    if (pos_rel < 1 or pos_rel > @as(i64, @intCast(b.len)) + 1)
        return vm.badArgReason(3, "initial position out of bounds");

    const data = b.bytes();
    var off: usize = @intCast(pos_rel - 1);
    var p = FmtParser{ .fmt = fmt };
    while (try p.next(vm)) |opt| {
        const pad = alignPad(off, try p.alignmentFor(vm, opt));
        if (pad > data.len - off) return vm.badArgReason(1, "data string too short");
        off += pad;
        switch (opt) {
            .nop, .align_only => {},
            .pad_byte => {
                if (1 > data.len - off) return vm.badArgReason(1, "data string too short");
                off += 1;
            },
            .sint => |w| {
                if (w > data.len - off) return vm.badArgReason(1, "data string too short");
                const raw = readIntBytes(data[off..][0..w], w, p.endian);
                off += w;
                const val: i64 = if (w == 8) @bitCast(raw) else blk: {
                    const sh: u6 = @intCast(64 - w * 8);
                    break :blk @as(i64, @bitCast(raw << sh)) >> sh;
                };
                try vals.append(vm.gpa, Value.int(val));
            },
            .uint => |w| {
                if (w > data.len - off) return vm.badArgReason(1, "data string too short");
                const raw = readIntBytes(data[off..][0..w], w, p.endian);
                off += w;
                try vals.append(vm.gpa, Value.int(@bitCast(raw)));
            },
            .f32 => {
                if (4 > data.len - off) return vm.badArgReason(1, "data string too short");
                const bits: u32 = @truncate(readIntBytes(data[off..][0..4], 4, p.endian));
                off += 4;
                const f: f32 = @bitCast(bits);
                try vals.append(vm.gpa, Value.float(@floatCast(f)));
            },
            .f64 => {
                if (8 > data.len - off) return vm.badArgReason(1, "data string too short");
                const bits = readIntBytes(data[off..][0..8], 8, p.endian);
                off += 8;
                try vals.append(vm.gpa, Value.float(@bitCast(bits)));
            },
            .fixed_bytes => |n| {
                if (n > data.len - off) return vm.badArgReason(1, "data string too short");
                const slice_b = try vm.heap.newBytesCopy(data[off..][0..n]);
                off += n;
                try vals.append(vm.gpa, Value.heap(&slice_b.header));
            },
            .len_bytes => |w| {
                if (w > data.len - off) return vm.badArgReason(1, "data string too short");
                const len_u64 = readIntBytes(data[off..][0..w], w, p.endian);
                off += w;
                const len = std.math.cast(usize, len_u64) orelse return vm.badArgReason(1, "data string too short");
                if (len > data.len - off) return vm.badArgReason(1, "data string too short");
                const slice_b = try vm.heap.newBytesCopy(data[off..][0..len]);
                off += len;
                try vals.append(vm.gpa, Value.heap(&slice_b.header));
            },
            .zbytes => {
                const nul = std.mem.indexOfScalarPos(u8, data, off, 0) orelse
                    return vm.badArgReason(1, "unfinished string for format 'z'");
                const slice_b = try vm.heap.newBytesCopy(data[off..nul]);
                off = nul + 1;
                try vals.append(vm.gpa, Value.heap(&slice_b.header));
            },
        }
    }
    try vals.append(vm.gpa, Value.int(@intCast(off + 1)));
}

/// `bytes.unpack(b, fmt [, pos])` / `b:unpack(fmt [, pos])` — primary projection.
fn bUnpack1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    var vals: std.ArrayList(Value) = .empty;
    defer vals.deinit(vm.gpa);
    try unpackInto(vm, args, &vals);
    return vals.items[0];
}

/// `bytes.unpack(b, fmt [, pos])` / `b:unpack(fmt [, pos])` — multi-return path.
fn bUnpackN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    var vals: std.ArrayList(Value) = .empty;
    defer vals.deinit(vm.gpa);
    try unpackInto(vm, args, &vals);
    const w = @min(vals.items.len, out.len);
    @memcpy(out[0..w], vals.items[0..w]);
    return w;
}

// ---------------------------------------------------------------------------
// SHA-256 (one-shot and incremental streaming, doc 94 §6)
// ---------------------------------------------------------------------------

fn sha256DataArg(vm: *Vm, args: []const Value, pos: usize) interp.Error![]const u8 {
    if (args.len < pos) return vm.badArg(pos, "bytes or string", null);
    const v = args[pos - 1];
    if (Bytes.asBytes(v)) |b| return b.bytes();
    if (interp.strBytes(v)) |s| return s;
    return vm.badArg(pos, "bytes or string", v);
}

fn sha256Arg(vm: *Vm, args: []const Value, pos: usize) interp.Error!*Sha256Obj {
    if (args.len < pos) return vm.badArg(pos, "SHA256", null);
    return Sha256Obj.asSha256(args[pos - 1]) orelse vm.badArg(pos, "SHA256", args[pos - 1]);
}

/// Update `state` with `data`, polling `interruptPending()` every 1 MiB so a
/// multi-hundred-megabyte hash honours Ctrl-C cleanly with zero overhead on
/// small inputs (doc 94 §2.5).
fn updateSha256Interruptible(vm: *Vm, state: *std.crypto.hash.sha2.Sha256, data: []const u8) interp.Error!void {
    const next_total = std.math.add(u64, state.total_len, @as(u64, @intCast(data.len))) catch
        return vm.raiseLocatedError("sha256: input exceeds 2^61 - 1 byte limit", 1);
    if (next_total > bytes_obj.max_sha256_bytes)
        return vm.raiseLocatedError("sha256: input exceeds 2^61 - 1 byte limit", 1);
    if (data.len <= chunk_bytes) {
        state.update(data);
        return;
    }
    var off: usize = 0;
    while (off < data.len) {
        if (vm.heap.interruptPending()) return error.Interrupted;
        const end = @min(off + chunk_bytes, data.len);
        state.update(data[off..end]);
        off = end;
    }
}

/// `bytes.sha256(data)` — one-shot SHA-256 over `bytes` or `string`, returning
/// a 32-byte `bytes` digest (Q2=A, Q3=A). Pure, no host effect.
fn bSha256(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const data = try sha256DataArg(vm, args, 1);
    var state = std.crypto.hash.sha2.Sha256.init(.{});
    try updateSha256Interruptible(vm, &state, data);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    state.final(&digest);
    const out = try vm.heap.newBytesCopy(&digest);
    return Value.heap(&out.header);
}

/// `bytes.sha256_new()` — allocate a fresh incremental SHA-256 hasher.
fn bSha256New(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = args;
    const vm = vmOf(ctx);
    const h = try vm.heap.newSha256();
    return Value.heap(&h.header);
}

/// `h:update(data)` — feed `bytes` or `string` into the incremental hasher and
/// return `h`. Runs on a local copy of the 105-byte state and writes back on
/// completion so an interrupt never leaves `h` half-updated (doc 94 §2.5).
fn sUpdate(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const h = try sha256Arg(vm, args, 1);
    const data = try sha256DataArg(vm, args, 2);
    var tmp = h.state;
    try updateSha256Interruptible(vm, &tmp, data);
    if (tmp.buf_len < tmp.buf.len) @memset(tmp.buf[tmp.buf_len..], 0);
    h.state = tmp;
    return args[0];
}

/// `h:digest()` — return the 32-byte `bytes` digest without mutating `h`.
fn sDigest(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const h = try sha256Arg(vm, args, 1);
    var tmp = h.state;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    tmp.final(&digest);
    const out = try vm.heap.newBytesCopy(&digest);
    return Value.heap(&out.header);
}

/// `h:hex()` — return the 64-char lowercase hex digest without mutating `h`.
fn sHex(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const h = try sha256Arg(vm, args, 1);
    var tmp = h.state;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    tmp.final(&digest);
    const hex_digits = "0123456789abcdef";
    var hex_buf: [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 = undefined;
    for (digest, 0..) |byte, i| {
        hex_buf[i * 2] = hex_digits[byte >> 4];
        hex_buf[i * 2 + 1] = hex_digits[byte & 0x0f];
    }
    return vm.heap.internValue(&hex_buf);
}

/// `h:clone()` — O(1) copy of the incremental SHA-256 hasher state.
fn sClone(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const h = try sha256Arg(vm, args, 1);
    const copy = try vm.heap.newSha256Clone(&h.state);
    return Value.heap(&copy.header);
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

pub const natives = [_]function.BaseNative{
    .{ .name = "bytes.new", .func = &bNew, .module = "bytes", .field = "new" },
    .{ .name = "bytes.from_table", .func = &bFromTable, .module = "bytes", .field = "from_table" },
    .{ .name = "bytes.from_hex", .func = &bFromHex, .module = "bytes", .field = "from_hex" },
    .{ .name = "bytes.concat", .func = &bConcat, .module = "bytes", .field = "concat" },
    .{ .name = "bytes.pack", .func = &bPack, .module = "bytes", .field = "pack" },
    .{ .name = "bytes.packsize", .func = &bPackSize, .module = "bytes", .field = "packsize" },
    .{ .name = "bytes.pack_into", .func = &bPackInto, .module = "bytes", .field = "pack_into" },
    .{ .name = "bytes.unpack", .func = &bUnpack1, .multi = &bUnpackN, .module = "bytes", .field = "unpack" },
    .{ .name = "bytes.slice", .func = &bSlice, .module = "bytes", .field = "slice" },
    .{ .name = "bytes.clone", .func = &bClone, .module = "bytes", .field = "clone" },
    .{ .name = "bytes.hex", .func = &bHex, .module = "bytes", .field = "hex" },
    .{ .name = "bytes.decode", .func = &bDecode, .module = "bytes", .field = "decode" },
    .{ .name = "bytes.to_table", .func = &bToTable, .module = "bytes", .field = "to_table" },
    .{ .name = "bytes.fill", .func = &bFill, .module = "bytes", .field = "fill" },
    .{ .name = "bytes.copy", .func = &bCopy, .module = "bytes", .field = "copy" },
    .{ .name = "bytes.sha256", .func = &bSha256, .module = "bytes", .field = "sha256" },
    .{ .name = "bytes.sha256_new", .func = &bSha256New, .module = "bytes", .field = "sha256_new" },
    .{ .name = "sha256.update", .func = &sUpdate, .module = sha256_methods_module, .field = "update" },
    .{ .name = "sha256.digest", .func = &sDigest, .module = sha256_methods_module, .field = "digest" },
    .{ .name = "sha256.hex", .func = &sHex, .module = sha256_methods_module, .field = "hex" },
    .{ .name = "sha256.clone", .func = &sClone, .module = sha256_methods_module, .field = "clone" },
};

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "bytes: UTF-8 lossy decode follows WHATWG maximal-subpart replacement" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        // Valid UTF-8 passes through unchanged
        .{ .raw = "hello € 🌍", .want = "hello € 🌍" },
        // Single stray continuation / invalid lead
        .{ .raw = &.{ 'a', 0x80, 'b', 0xff, 'c' }, .want = "a\u{FFFD}b\u{FFFD}c" },
        // Overlong 2-byte sequence (C0 AF) -> two maximal subparts
        .{ .raw = &.{ 0xC0, 0xAF }, .want = "\u{FFFD}\u{FFFD}" },
        // Truncated 3-byte E1 80 -> single maximal subpart of length 2
        .{ .raw = &.{ 0xE1, 0x80, 'x' }, .want = "\u{FFFD}x" },
        // E0 followed by out-of-range 80 80 -> three 1-byte subparts
        .{ .raw = &.{ 0xE0, 0x80, 0x80 }, .want = "\u{FFFD}\u{FFFD}\u{FFFD}" },
        // Surrogate ED A0 80 -> three 1-byte subparts
        .{ .raw = &.{ 0xED, 0xA0, 0x80 }, .want = "\u{FFFD}\u{FFFD}\u{FFFD}" },
        // Truncated 4-byte F0 90 80 -> single maximal subpart of length 3
        .{ .raw = &.{ 0xF0, 0x90, 0x80, '!' }, .want = "\u{FFFD}!" },
        // Out-of-range 4-byte F4 90 80 80 -> four 1-byte subparts
        .{ .raw = &.{ 0xF4, 0x90, 0x80, 0x80 }, .want = "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}" },
    };

    const mode = try vm.heap.internValue("replace");
    for (cases) |c| {
        const res = try decodeUtf8(&vm, c.raw, mode);
        try testing.expectEqualStrings(c.want, interp.strBytes(res).?);
    }
    // Strict rejects invalid UTF-8
    try testing.expectError(error.LuaError, decodeUtf8(&vm, &.{0x80}, null));
}
