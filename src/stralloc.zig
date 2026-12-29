//! Shared string JIT runtime shims (doc 24 D5 — arc B; doc 26).
//!
//! ONE `noinline` routine per string IR op, used by every JIT tier: the
//! tier-1a IR arms (`irinterp.zig`) call them as Zig functions, and the native
//! body callouts (`nativegen.zig`) call the SAME routines through raw pointers
//! with SysV argument passing. Tier-0's `bToString` (`stdlib/basic.zig`) is the
//! composition of the same two primitives these bodies compose — `io.writeValue`
//! (the one renderer) followed by `Heap.intern` (the one interning path) — so
//! the produced bytes and the interned object are identical across tiers by
//! construction.
//!
//! Two classes live here (doc 26 review m4 — the audit rules below scope to
//! the first): the allocating `.alloc`-op producers (`tostr_*`, the snew
//! class, `supper`/`slower`), and ONE non-allocating reader — `scpRuntime` —
//! which shares the shim discipline (same shared-core identity, same
//! C-ABI/side-exit protocol) but performs no allocation and never links.
//!
//! **Callout audit rule (doc 24 D5):** every routine here performs **at most
//! one `Heap.link`** per call — an intern *hit* performs zero (`Heap.intern`
//! returns the existing object before any allocation), a *miss* exactly one.
//! The allocation bound `A` a trace's `guard_gc` carries counts one per
//! `.alloc` op on that contract; a helper that could link more than once must
//! be split (or its op must carry its own bound) before it lands here.
//!
//! **Error protocol (doc 24 D5, doc 45 D5):** the C-ABI result is a
//! `StrResult` word — the `*GcHeader` on success; on failure a small value
//! that tells the two failure arms apart: the `table_runtime.Status` ordinal
//! of an OOM, or 0 for a *decline* (a case tier-0 handles itself — an
//! out-of-range codepoint's located raise). No
//! `link` ever precedes a fallible step: `Heap.intern`'s miss path is
//! transactional (string allocation and table growth both happen BEFORE any
//! heap mutation — see gc.zig), and the render into the fixed stack buffer
//! cannot fail for scalars. So a failure guarantees a clean id stream. An
//! ordinary trace side-exits on either arm and tier-0 replays the iteration.
//! A precise trace (doc 45) side-exits a decline as `.committed`, but
//! raises an OOM as `.raise` at the op — execute-once, never retried
//! (D5): a replay would run the allocation a second time, and under a
//! transient OOM succeed where tier-0 raised.
//!
//! Determinism note (doc 02/24): rendering is pure text production and
//! interning is a pure function of (strtab contents, bytes) — allocation
//! *count* is the only observable, and the D2 id-stream lemma covers it.

const std = @import("std");
const gc = @import("gc.zig");
const object = @import("object.zig");
const io = @import("io.zig");
const value = @import("value.zig");

const Value = value.Value;
const Status = @import("table_runtime.zig").Status;

/// The allocating shims' one-word result (SysV: rax). Exactly one of three
/// shapes (module doc), told apart by magnitude:
/// - success: the `*GcHeader` itself — aligned, so `>= fail_limit`;
/// - OOM: `Status.out_of_memory`'s ordinal;
/// - decline: 0 — tier-0 replays the op.
/// A failure word IS the `runtime_error` to raise (0 = none), so the native
/// precise stub stores it into `NativeResult.runtime_error` verbatim. One
/// word keeps the success path the bare pointer return: a two-register
/// `{hdr, status}` result cost ~3 shim + 1 native instructions per call
/// (+0.4–0.9% instructions on the string benches) for a status read only on
/// failure. The residual is one instruction per call — LLVM speculates the
/// OOM word into rax before the branch (a `@branchHint(.cold)` does not stop
/// it); str_manip measured +0.2% instructions.
pub const StrResult = enum(usize) {
    decline = 0,
    oom = @intFromEnum(Status.out_of_memory),
    _,

    /// Every word below this is a failure; every `*GcHeader` is at or above.
    pub const fail_limit: usize = @alignOf(object.GcHeader);
    comptime {
        // Every Status a shim can report must sit below the pointer range.
        // The shims report only OOM. The other statuses (doc 63's host
        // statuses among them) never travel in a StrResult, and on wasm32
        // (`fail_limit` 4) `stack_overflow` would not fit.
        for ([_]StrResult{ .decline, .oom }) |r| std.debug.assert(@intFromEnum(r) < fail_limit);
    }

    pub inline fn ok(h: *object.GcHeader) StrResult {
        return @enumFromInt(@intFromPtr(h));
    }
    pub inline fn hdr(r: StrResult) ?*object.GcHeader {
        const w = @intFromEnum(r);
        return if (w >= fail_limit) @ptrFromInt(w) else null;
    }
    /// The failure's `table_runtime.Status` ordinal (0 for a decline).
    pub inline fn runtimeError(r: StrResult) u32 {
        std.debug.assert(@intFromEnum(r) < fail_limit);
        return @intCast(@intFromEnum(r));
    }
};

/// Render a scalar exactly as tier-0's `bToString` does (the shared
/// `io.writeValue` renderer, bounded stack buffer) and intern the bytes.
/// OOM leaves no `link` performed (see the module doc).
inline fn tostrScalar(heap: *gc.Heap, v: Value) StrResult {
    // Non-string renderings are bounded: scalars are <~32 bytes. Same bound
    // as `bToString`'s buffer.
    var buf: [128]u8 = undefined;
    var w = io.Writer.fixed(&buf);
    io.writeValue(&w, v) catch unreachable; // fixed buffer is large enough
    const s = heap.intern(w.buffered()) catch return .oom;
    return .ok(&s.header);
}

/// `tostr_int` body: the interned decimal rendering of an int.
pub noinline fn tostrIntRuntime(heap: *gc.Heap, x: i64) callconv(.c) StrResult {
    return tostrScalar(heap, Value.int(x));
}

/// `tostr_num` body: the interned rendering of a float.
pub noinline fn tostrNumRuntime(heap: *gc.Heap, x: f64) callconv(.c) StrResult {
    return tostrScalar(heap, Value.float(x));
}

// ---------------------------------------------------------------------------
// The snew class (doc 24 c3): C-ABI shims over the ONE heap-only core per
// transform in `stdlib/string.zig` — the same functions tier-0's natives wrap.
// The two failure arms of the doc 24 D5 tagged result stay distinct in the
// `StrResult`: `oom` (a precise trace raises it in place — doc 45 D5) and
// `vm_error`, which crosses as a decline. Neither performed a `Heap.link`
// (each core's audit note), so the id stream is clean either way, and on a
// decline tier-0's replay raises the same located `bad argument` error itself.
// ---------------------------------------------------------------------------

const string_std = @import("stdlib/string.zig");
const bytes_std = @import("stdlib/bytes.zig");
const Bytes = @import("bytes_obj.zig").Bytes;
const string_mod = @import("string.zig");

// Doc 80 §3: a core that can build a string past `gc.nominal_object_bytes`
// runs with the heap's trace charge check armed. A string the intern would
// charge is linked only when the charge cannot make a collection due before
// the iteration ends; otherwise the intern fails before linking, and the
// shim declines, so tier-0 replays the op, charges, and collects at the
// safepoint after it, as it always would. `tostr_*` and `schar1` build at
// most a few dozen bytes and are never charged.

inline fn armCharge(heap: *gc.Heap) void {
    heap.trace_callout = true;
    heap.trace_charge_refused = false;
}

inline fn disarmCharge(heap: *gc.Heap) void {
    heap.trace_callout = false;
}

/// An intern OOM from an armed core, unless it was the charge check: a decline.
inline fn chargeFailure(heap: *const gc.Heap) StrResult {
    return if (heap.trace_charge_refused) .decline else .oom;
}

/// `ssub` body: `string.sub(s, i, j)` by character position, Lua clamping.
pub noinline fn ssubRuntime(heap: *gc.Heap, s: *object.GcHeader, i: i64, j: i64) callconv(.c) StrResult {
    const str = string_mod.String.fromHeader(s);
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.subCore(heap, str, i, j) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `srev` body: `string.reverse(s)`, characters mirrored as UTF-8 units.
pub noinline fn srevRuntime(heap: *gc.Heap, s: *object.GcHeader) callconv(.c) StrResult {
    const str = string_mod.String.fromHeader(s);
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.reverseCore(heap, str) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `schar1` body: 1-argument `string.char(c)`. Out-of-range → decline (tier-0
/// replays and raises the located error).
pub noinline fn schar1Runtime(heap: *gc.Heap, code: i64) callconv(.c) StrResult {
    const r = string_std.char1Core(heap, code) catch |e| return switch (e) {
        error.OutOfRange => .decline,
        error.OutOfMemory => .oom,
    };
    return .ok(&r.header);
}

/// `srep2` body: 2-argument `string.rep(s, n)`. A result past the largest
/// string → decline (tier-0 replays and raises "resulting string too large").
pub noinline fn srep2Runtime(heap: *gc.Heap, s: *object.GcHeader, n: i64) callconv(.c) StrResult {
    const str = string_mod.String.fromHeader(s);
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.rep2Core(heap, str, n) catch |e| return switch (e) {
        error.TooLarge => .decline,
        error.OutOfMemory => chargeFailure(heap),
    };
    return .ok(&r.header);
}

/// `sjpart` body (doc 82 §5): keep the string `s` as part `k` of the template
/// being joined, and hand it back (the op's result is the part itself, which
/// keeps the part live and the ops ordered). Allocates and links nothing; a
/// slot past the scratch declines, which the recorder rules out by never
/// recording a template with more than `gc.join_max` parts.
pub noinline fn sjpartRuntime(heap: *gc.Heap, s: *object.GcHeader, k: i64) callconv(.c) StrResult {
    if (k < 0 or k >= gc.join_max) return .decline;
    heap.join_parts[@intCast(k)] = @intFromPtr(s);
    return .ok(s);
}

/// `sjoin` body (doc 82 §5): intern the first `n` parts `sjpart` stored, the
/// one string tier-0's `interp` builds (`Heap.internJoin`). `last` is only
/// the data dependence on the final part. At most one `Heap.link`; the
/// intern fails before linking, so a failure leaves the id stream clean.
pub noinline fn sjoinRuntime(heap: *gc.Heap, last: *object.GcHeader, n: i64) callconv(.c) StrResult {
    _ = last;
    if (n < 1 or n > gc.join_max) return .decline;
    armCharge(heap);
    defer disarmCharge(heap);
    const r = heap.internJoin(heap.join_parts[0..@intCast(n)]) catch return chargeFailure(heap);
    return .ok(&r.header);
}

const ConcatPart = struct { bytes: []const u8, cp_len: usize, ascii: bool };

fn concatPartOf(v: Value, buf: []u8) ?ConcatPart {
    return switch (v.tag) {
        .heap_ref => if (v.heapType() == .string) blk: {
            const s = string_mod.String.fromHeader(v.asHeap());
            break :blk .{ .bytes = s.bytes(), .cp_len = s.cpLen(), .ascii = s.isAscii() };
        } else null,
        .int => blk: {
            const text = std.fmt.bufPrint(buf, "{d}", .{v.asInt()}) catch unreachable;
            break :blk .{ .bytes = text, .cp_len = text.len, .ascii = true };
        },
        .float => blk: {
            const text = io.formatFloat(buf, v.asFloat());
            break :blk .{ .bytes = text, .cp_len = text.len, .ascii = true };
        },
        else => null,
    };
}

/// Shared `a .. b` core for `sconcat` (tier-1a & native mixed string/number).
/// Formats numbers into stack buffers with zero intermediate interning so the
/// object-id stream matches tier-0's `Vm.concat` identically.
pub fn sconcatValue(heap: *gc.Heap, a: Value, b: Value) StrResult {
    var buf_a: [64]u8 = undefined;
    var buf_b: [64]u8 = undefined;
    const pa = concatPartOf(a, &buf_a) orelse return .decline;
    const pb = concatPartOf(b, &buf_b) orelse return .decline;
    const len = std.math.add(usize, pa.bytes.len, pb.bytes.len) catch return .oom;
    armCharge(heap);
    defer disarmCharge(heap);
    if (len <= gc.nominal_object_bytes) {
        var buf: [gc.nominal_object_bytes]u8 = undefined;
        @memcpy(buf[0..pa.bytes.len], pa.bytes);
        @memcpy(buf[pa.bytes.len..len], pb.bytes);
        const s = heap.internKnown(buf[0..len], .{ .cp_len = pa.cp_len + pb.cp_len, .ascii = pa.ascii and pb.ascii }) catch return chargeFailure(heap);
        return .ok(&s.header);
    }
    heap.precheckTraceCharge(len) catch return chargeFailure(heap);
    var sb = string_mod.String.Builder.init(heap.gpa, len) catch return .oom;
    defer sb.deinit(heap.gpa);
    sb.append(pa.bytes, pa.cp_len, pa.ascii);
    sb.append(pb.bytes, pb.cp_len, pb.ascii);
    const s = heap.internBuilt(&sb) catch return chargeFailure(heap);
    return .ok(&s.header);
}

/// Fast `sconcat` body when native proved both operands are strings.
pub noinline fn sconcatStrRuntime(heap: *gc.Heap, sa: *object.GcHeader, sb: *object.GcHeader) callconv(.c) StrResult {
    if (string_mod.String.fromHeader(sa).len == 0) return .ok(sb);
    if (string_mod.String.fromHeader(sb).len == 0) return .ok(sa);
    armCharge(heap);
    defer disarmCharge(heap);
    const parts = [2]u64{ @intFromPtr(sa), @intFromPtr(sb) };
    const r = heap.internJoin(&parts) catch return chargeFailure(heap);
    return .ok(&r.header);
}

fn decodeRawVal(tag: u8, pay: u64) Value {
    const t: value.Tag = @enumFromInt(tag);
    return switch (t) {
        .nil => Value.nil(),
        .boolean => Value.boolean(pay != 0),
        .int => Value.int(@bitCast(pay)),
        .float => Value.float(@bitCast(pay)),
        .heap_ref => Value.heap(@ptrFromInt(@as(usize, @intCast(pay)))),
        .row_view => Value.nil(),
    };
}

/// General `sconcat` body when at least one operand is numeric (int/float).
pub noinline fn sconcatRuntime(heap: *gc.Heap, tag_a: u8, pay_a: u64, tag_b: u8, pay_b: u64) callconv(.c) StrResult {
    return sconcatValue(heap, decodeRawVal(tag_a, pay_a), decodeRawVal(tag_b, pay_b));
}

/// `sencode` body (`string.encode(s)`): make one fresh, compact `bytes`
/// object using the same exact-size copy as tier-0. Check the byte debt
/// before allocating: `guard_gc` accounts for the link, not its byte charge.
pub noinline fn sencodeRuntime(heap: *gc.Heap, s_hdr: *object.GcHeader) callconv(.c) StrResult {
    const s = string_mod.String.fromHeader(s_hdr).bytes();
    armCharge(heap);
    defer disarmCharge(heap);
    heap.precheckTraceCharge(s.len) catch return chargeFailure(heap);
    const b = heap.newBytesCopy(s) catch return .oom;
    return .ok(&b.header);
}

/// `sdecode` body (`string.decode(b)`, default strict mode). Read the current
/// bytes, validate and intern using tier-0's core. An intern hit links nothing;
/// on a miss the intern path checks byte debt before linking. Invalid UTF-8
/// and interrupts decline so the VM handles them at the proper boundary.
pub noinline fn sdecodeRuntime(heap: *gc.Heap, b_hdr: *object.GcHeader) callconv(.c) StrResult {
    return sdecode(heap, b_hdr, false);
}

/// `sdecode` body for an explicit `"replace"` mode. Repair uses tier-0's
/// scratch, then interns once with the same byte-debt check as strict decode.
pub noinline fn sdecodeReplaceRuntime(heap: *gc.Heap, b_hdr: *object.GcHeader) callconv(.c) StrResult {
    return sdecode(heap, b_hdr, true);
}

inline fn sdecode(heap: *gc.Heap, b_hdr: *object.GcHeader, replace: bool) StrResult {
    const data = Bytes.fromHeader(b_hdr).bytes();
    armCharge(heap);
    defer disarmCharge(heap);
    const s = bytes_std.decodeUtf8Core(heap, data, replace) catch |err| return switch (err) {
        error.InvalidUtf8, error.Interrupted => .decline,
        error.OutOfMemory => chargeFailure(heap),
    };
    return .ok(&s.header);
}

test "doc 94 §3: encode debt refusal and allocation failure never link" {
    var heap = gc.Heap.init(std.testing.allocator);
    defer heap.deinit();
    var data: [gc.nominal_object_bytes * 4]u8 = undefined;
    @memset(&data, 'a');
    const s = try heap.intern(&data);
    heap.trace_alloc_bound = 2;
    heap.setGcTarget(heap.object_count + heap.string_debt + heap.trace_alloc_bound + gc.stringUnits(data.len));

    const id = heap.next_obj_id;
    const count = heap.object_count;
    const debt = heap.string_debt;
    const refusal = sencodeRuntime(&heap, &s.header);
    try std.testing.expectEqual(StrResult.decline, refusal);
    try std.testing.expect(!heap.trace_callout);
    try std.testing.expectEqual(id, heap.next_obj_id);
    try std.testing.expectEqual(count, heap.object_count);
    try std.testing.expectEqual(debt, heap.string_debt);

    heap.setGcTarget(heap.object_count + heap.string_debt + 20);
    for (0..2) |fail_index| {
        // Both the descriptor allocation and its payload are fallible. If
        // the payload fails, the discarded descriptor must also be freed.
        const real = heap.gpa;
        var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = fail_index });
        const result = blk: {
            heap.gpa = failing.allocator();
            defer heap.gpa = real;
            break :blk sencodeRuntime(&heap, &s.header);
        };
        try std.testing.expectEqual(StrResult.oom, result);
        try std.testing.expect(!heap.trace_callout);
        try std.testing.expectEqual(id, heap.next_obj_id);
        try std.testing.expectEqual(count, heap.object_count);
        try std.testing.expectEqual(debt, heap.string_debt);
    }

    const first = Bytes.fromHeader(sencodeRuntime(&heap, &s.header).hdr() orelse return error.EncodeDeclined);
    const second = Bytes.fromHeader(sencodeRuntime(&heap, &s.header).hdr() orelse return error.EncodeDeclined);
    try std.testing.expect(first != second);
    first.mutBytes()[0] = 'b';
    try std.testing.expectEqualStrings(&data, second.bytes());
    try std.testing.expectEqualStrings(&data, s.bytes());
    try std.testing.expectEqual(id + 2, heap.next_obj_id);
    try std.testing.expectEqual(debt + 2 * gc.stringUnits(data.len), heap.string_debt);
}

test "doc 94 §3: strict decode reads current bytes, honors intern hits, and declines invalid UTF-8" {
    var heap = gc.Heap.init(std.testing.allocator);
    defer heap.deinit();
    var data: [gc.nominal_object_bytes * 2]u8 = undefined;
    @memset(&data, 'a');
    const b = try heap.newBytesCopy(&data);
    const s = try heap.intern(&data);
    const id = heap.next_obj_id;
    const debt = heap.string_debt;
    heap.trace_alloc_bound = 1;
    heap.setGcTarget(heap.object_count + debt + 2);
    // A charge would not fit, but an existing intern is still returned.
    try std.testing.expectEqual(&s.header, sdecodeRuntime(&heap, &b.header).hdr().?);
    b.mutBytes()[0] = 'b';
    try std.testing.expectEqual(StrResult.decline, sdecodeRuntime(&heap, &b.header));
    try std.testing.expect(heap.trace_charge_refused);
    b.mutBytes()[0] = 0xff;
    try std.testing.expectEqual(StrResult.decline, sdecodeRuntime(&heap, &b.header));
    try std.testing.expect(!heap.trace_charge_refused);
    try std.testing.expectEqual(id, heap.next_obj_id);
    try std.testing.expectEqual(debt, heap.string_debt);

    heap.setGcTarget(heap.object_count + debt + 10);
    b.mutBytes()[0] = 'b';
    const real = heap.gpa;
    var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = 0 });
    const result = blk: {
        heap.gpa = failing.allocator();
        defer heap.gpa = real;
        break :blk sdecodeRuntime(&heap, &b.header);
    };
    try std.testing.expectEqual(StrResult.oom, result);
    try std.testing.expectEqual(id, heap.next_obj_id);
    try std.testing.expectEqual(debt, heap.string_debt);
    const decoded = string_mod.String.fromHeader(sdecodeRuntime(&heap, &b.header).hdr() orelse return error.DecodeDeclined);
    data[0] = 'b';
    try std.testing.expectEqualStrings(&data, decoded.bytes());
    b.mutBytes()[0] = 'c';
    try std.testing.expectEqualStrings(&data, decoded.bytes());
    try std.testing.expectEqual(id + 1, heap.next_obj_id);
}

test "doc 94 §3: lossy decode charges repaired length and drops scratch on failure" {
    var heap = gc.Heap.init(std.testing.allocator);
    defer heap.deinit();
    // Replacing each 0xff with U+FFFD triples the input's length, so the
    // charge must be for the repaired string, not the original buffer.
    const input_len = gc.nominal_object_bytes;
    const b = try heap.newBytesFilled(input_len, 0xff);
    const id = heap.next_obj_id;
    const debt = heap.string_debt;
    heap.trace_alloc_bound = 1;
    heap.setGcTarget(heap.object_count + debt + heap.trace_alloc_bound + 3);
    try std.testing.expectEqual(StrResult.decline, sdecodeReplaceRuntime(&heap, &b.header));
    try std.testing.expect(heap.trace_charge_refused);
    try std.testing.expectEqual(id, heap.next_obj_id);
    try std.testing.expectEqual(debt, heap.string_debt);

    heap.setGcTarget(heap.object_count + debt + 10);
    const real = heap.gpa;
    var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = 0 });
    const result = blk: {
        heap.gpa = failing.allocator();
        defer heap.gpa = real;
        break :blk sdecodeReplaceRuntime(&heap, &b.header);
    };
    try std.testing.expectEqual(StrResult.oom, result);
    try std.testing.expect(!heap.trace_charge_refused);
    try std.testing.expectEqual(id, heap.next_obj_id);
    try std.testing.expectEqual(debt, heap.string_debt);

    const h = sdecodeReplaceRuntime(&heap, &b.header).hdr() orelse return error.DecodeDeclined;
    const decoded = string_mod.String.fromHeader(h);
    try std.testing.expectEqual(@as(usize, input_len * 3), decoded.bytes().len);
    for (0..input_len) |i| try std.testing.expectEqualStrings("\xEF\xBF\xBD", decoded.bytes()[i * 3 ..][0..3]);
    try std.testing.expectEqual(@as(usize, input_len), decoded.cpLen());
    try std.testing.expectEqual(id + 1, heap.next_obj_id);
    try std.testing.expectEqual(debt + 3, heap.string_debt);
    try std.testing.expectEqual(h, sdecodeReplaceRuntime(&heap, &b.header).hdr().?);
    try std.testing.expectEqual(id + 1, heap.next_obj_id);
}

/// `supper` body: `string.upper(s)` via the shared `caseCore` (doc 26 D2).
/// Deliberately heap-only — the Unicode-version pin is a committed-trace
/// invariant (doc 26 D1), never re-derived on trace.
pub noinline fn supperRuntime(heap: *gc.Heap, s: *object.GcHeader) callconv(.c) StrResult {
    const str = string_mod.String.fromHeader(s);
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.caseCore(heap, str, .upper) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `slower` body: `string.lower(s)`, ditto.
pub noinline fn slowerRuntime(heap: *gc.Heap, s: *object.GcHeader) callconv(.c) StrResult {
    const str = string_mod.String.fromHeader(s);
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.caseCore(heap, str, .lower) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `scp` body: single-result `string.codepoint(s, i, j)` via the shared
/// `codepointCore` (doc 26 D3) — the non-allocating reader. Returns the scalar
/// (0…0x10FFFF; U+0000 is a REAL result) or **−1** as the empty-range sentinel
/// (unreachable as a scalar) — the trace side-exits and tier-0's replay
/// produces the nil itself. No heap argument, no link, no error path.
pub noinline fn scpRuntime(s: *object.GcHeader, i: i64, j: i64) callconv(.c) i64 {
    const str = string_mod.String.fromHeader(s);
    return string_std.codepointCore(str, i, j) orelse -1;
}

/// `scodes_step` body: decode one UTF-8 codepoint of `s` at 0-based byte offset
/// `pos_raw`. Returns `(@as(i64, byte_len) << 32) | @as(i64, codepoint)`, or
/// `-1` when `pos_raw < 0` or `pos_raw >= s.len` (exhausted → side-exit so
/// tier-0 finishes the loop). Non-allocating, heap-free.
pub noinline fn scodesStepRuntime(s_hdr: *object.GcHeader, pos_raw: i64) callconv(.c) i64 {
    if (pos_raw < 0) return -1;
    const sobj = string_mod.String.fromHeader(s_hdr);
    const bytes = sobj.bytes();
    const pos: usize = @intCast(pos_raw);
    if (pos >= bytes.len) return -1;
    if (sobj.isAscii()) return (@as(i64, 1) << 32) | @as(i64, bytes[pos]);
    const d = string_std.decodeAt(bytes, pos);
    return (@as(i64, @intCast(d.len)) << 32) | @as(i64, d.cp);
}

/// Pure `coerceConcat` helper shared by `tconcatRuntime` (no `interp` import).
pub fn coerceConcatSlice(v: Value, buf: []u8) ?[]const u8 {
    return switch (v.tag) {
        .heap_ref => if (v.heapType() == .string)
            string_mod.String.fromHeader(v.asHeap()).bytes()
        else
            null,
        .int => std.fmt.bufPrint(buf, "{d}", .{v.asInt()}) catch unreachable,
        .float => io.formatFloat(buf, v.asFloat()),
        else => null,
    };
}

/// `tconcat` body: `table.concat(t[, sep[, lo[, hi]]])` into `heap.str_scratch`
/// followed by a single `Heap.intern` (≤1 `Heap.link`, budgeted by `guard_gc`).
/// `sep_hdr == tbl_hdr` encodes an omitted/nil separator (`""`).
/// `mode == 0`: default `1..#t`; `mode == 1`: explicit `lo..hi` in
/// `heap.join_parts[0..2]`; `mode == 2`: explicit `lo..#t` (`join_parts[0]`).
/// Any non-string/non-number element declines BEFORE interning so tier-0 raises
/// the exact located Lua error; OOM returns `.oom`.
pub noinline fn tconcatRuntime(heap: *gc.Heap, tbl_hdr: *object.GcHeader, sep_hdr: *object.GcHeader, mode: i64) callconv(.c) StrResult {
    const tbl = table_mod.Table.fromHeader(tbl_hdr);
    const sep: []const u8 = if (sep_hdr == tbl_hdr) "" else string_mod.String.fromHeader(sep_hdr).bytes();
    const lo: i64 = if (mode == 0) 1 else @bitCast(heap.join_parts[0]);
    const hi: i64 = if (mode == 1) @bitCast(heap.join_parts[1]) else tbl.length();

    const out = &heap.str_scratch;
    out.clearRetainingCapacity();

    if (lo <= hi) {
        var k = lo;
        while (true) {
            var buf: [64]u8 = undefined;
            const s = coerceConcatSlice(tbl.getInt(k), &buf) orelse return .decline;
            out.appendSlice(heap.gpa, s) catch return .oom;
            if (k == hi) break;
            if (sep.len > 0) out.appendSlice(heap.gpa, sep) catch return .oom;
            k += 1;
        }
    }
    armCharge(heap);
    defer disarmCharge(heap);
    const r = heap.intern(out.items) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `sgsub` body: `string.gsub(s, pat, repl)` for string or table replacement.
/// Fills `heap.str_scratch` and writes the match count to `heap.match_scratch.words[0]`
/// (read by `scap_int(sgsub_ref, 0)`), then performs a single `Heap.intern`
/// (≤1 `Heap.link`, budgeted by `guard_gc`). Any pattern/replacement error
/// declines BEFORE interning so tier-0 raises the exact located Lua error.
pub noinline fn sgsubRuntime(
    heap: *gc.Heap,
    s_hdr: *object.GcHeader,
    pat_hdr: *object.GcHeader,
    repl_hdr: *object.GcHeader,
) callconv(.c) StrResult {
    const status = string_std.sgsubFillScratch(
        heap,
        string_mod.String.fromHeader(s_hdr),
        string_mod.String.fromHeader(pat_hdr).bytes(),
        repl_hdr,
    );
    switch (status) {
        .ok => {},
        .decline => return .decline,
        .oom => return .oom,
    }
    armCharge(heap);
    defer disarmCharge(heap);
    const r = heap.intern(heap.str_scratch.items) catch return chargeFailure(heap);
    return .ok(&r.header);
}

/// `sfmt` body: `string.format(fmt, args[0..nargs])` where `sfmt_arg` staged
/// each argument into `heap.fmt_args[0..nargs]`. Formats into `heap.str_scratch`
/// and interns once (≤1 `Heap.link`, budgeted by `guard_gc`). Any spec/arg
/// error or `__tostring` metatable declines BEFORE interning so tier-0 runs
/// `sFormat` with full metamethod and located-error support.
pub noinline fn sfmtRuntime(heap: *gc.Heap, fmt_hdr: *object.GcHeader, nargs: i64) callconv(.c) StrResult {
    if (nargs < 0 or nargs > gc.fmt_max) return .decline;
    const status = string_std.sformatFillScratch(
        heap,
        string_mod.String.fromHeader(fmt_hdr).bytes(),
        heap.fmt_args[0..@intCast(nargs)],
    );
    switch (status) {
        .ok => {},
        .decline => return .decline,
        .oom => return .oom,
    }
    armCharge(heap);
    defer disarmCharge(heap);
    const r = heap.intern(heap.str_scratch.items) catch return chargeFailure(heap);
    return .ok(&r.header);
}

// ---------------------------------------------------------------------------
// Doc 30: the pattern-callout shims. Same shim discipline as above; the match
// ops are allocation-free (they only write the heap's `match_scratch`),
// `scapStrRuntime` is the ONE allocating projection (≤1 link, the snew
// `StrResult` protocol), and every matcher/protocol failure crosses the ABI as
// a distinct negative status (doc 30 M03), never a Zig error.
// ---------------------------------------------------------------------------

const table_mod = @import("table.zig");
const arith = @import("arith.zig");

/// `smatch` body (find/match flavor): locate + scratch fill. Status result:
/// 0 = matched (projections may read scratch), negative = side-exit.
pub noinline fn smatchRuntime(heap: *gc.Heap, s: *object.GcHeader, init_raw: i64, pat: *object.GcHeader) callconv(.c) i64 {
    return string_std.smatchCore(
        heap,
        string_mod.String.fromHeader(s),
        init_raw,
        string_mod.String.fromHeader(pat).bytes(),
    );
}

/// `sfindp` body: plain-substring find. `>= 1` = matched 1-based char index
/// (the end index is recorder arithmetic), negative = side-exit. Heap-free.
pub noinline fn sfindpRuntime(s: *object.GcHeader, init_raw: i64, pat: *object.GcHeader) callconv(.c) i64 {
    return string_std.sfindPlainCore(
        string_mod.String.fromHeader(s),
        init_raw,
        string_mod.String.fromHeader(pat).bytes(),
    );
}

/// `sgmatch` body (doc 30 §6): one composite gmatch-iterator step. READ-ONLY
/// on the state; the pos advance is `sgm_setpos`. `expected_pat` is the
/// record-time pattern (resolved from the konst pool by the emitter) — the
/// shim's identity check replaces `guard_sid` here (round-2 B02).
pub noinline fn sgmatchRuntime(heap: *gc.Heap, state: *object.GcHeader, expected_pat: *object.GcHeader) callconv(.c) i64 {
    const v = Value.heap(state);
    if (v.heapType() != .table) return string_std.MatchStatus.bad_type;
    return string_std.sgmatchCore(
        heap,
        table_mod.Table.fromHeader(state),
        string_mod.String.fromHeader(expected_pat),
    );
}

/// `scap_str` body: intern the span in scratch slot `slot`. A stale scratch
/// (the core's defense in depth) declines; an intern OOM is `.oom`.
pub noinline fn scapStrRuntime(heap: *gc.Heap, slot: i64) callconv(.c) StrResult {
    armCharge(heap);
    defer disarmCharge(heap);
    const r = string_std.scapStrCore(heap, @intCast(slot)) catch |e| return switch (e) {
        error.StaleScratch => .decline,
        error.OutOfMemory => chargeFailure(heap),
    };
    return .ok(&r.header);
}

test "doc 45 D5: scapStrRuntime maps stale scratch to decline and an intern OOM to oom" {
    var heap = gc.Heap.init(std.testing.allocator);
    defer heap.deinit();
    const slot: i64 = gc.MatchScratch.slot_cap0;
    // Virgin scratch: no fill to project from — tier-0 handles it.
    try std.testing.expectEqual(StrResult.decline, scapStrRuntime(&heap, slot));
    const subj = try heap.intern("key=val");
    try std.testing.expectEqual(string_std.MatchStatus.ok, string_std.smatchCore(&heap, subj, 1, "(%a+)=(%a+)"));
    // An intern miss under a failed allocation is an OOM, never a decline.
    var failing = std.testing.FailingAllocator.init(heap.gpa, .{ .fail_index = 0 });
    const real = heap.gpa;
    heap.gpa = failing.allocator();
    const r_oom = scapStrRuntime(&heap, slot);
    heap.gpa = real;
    try std.testing.expectEqual(StrResult.oom, r_oom);
    try std.testing.expectEqual(@as(u32, @intFromEnum(Status.out_of_memory)), r_oom.runtimeError());
    const got = scapStrRuntime(&heap, slot).hdr().?;
    try std.testing.expectEqual(&(try heap.intern("key")).header, got);
}

/// `sgm_setpos` body: commit the gmatch cursor into the state's slot 3 —
/// the deferred store, sunk below every guard (doc 30 §6). Re-verifies the
/// B03 cell shape; 0 = written, negative = side-exit (nothing written).
pub noinline fn sgmSetposRuntime(state: *object.GcHeader, pos: i64) callconv(.c) i64 {
    // Type-check INSIDE the shim (doc 30 c3): the native path proves only
    // `.heap`/`.ptr` on the state operand, so `Table.fromHeader` on a
    // non-table would be UB — fail closed with bad_type instead (nothing
    // written; tier-0 replays).
    if (Value.heap(state).heapType() != .table) return string_std.MatchStatus.bad_type;
    const t = table_mod.Table.fromHeader(state);
    // A frozen state (doc 76 §5) also writes nothing: tier-0 replays and raises.
    if (t.isReadonly()) return string_std.MatchStatus.bad_layout;
    return if (t.setInLaneValueInt(3, pos)) string_std.MatchStatus.ok else string_std.MatchStatus.bad_layout;
}

/// The `str2num_*` two-register result (SysV: rax = status, rdx = value).
/// status 0 = int (value: i64 bits), 1 = float (value: f64 bits), −1 = not a
/// number (tier-0's replay produces the nil / raises itself).
pub const Str2NumResult = extern struct { status: i64, value: u64 };

/// `str2num_i` / `str2num_f` body: the ONE `arith.toNumber` core on a string
/// operand — tier-0, the recorder's konst fold, and the trace can never
/// disagree (doc 30 §4). Heap-free, pure.
pub noinline fn str2numRuntime(s: *object.GcHeader) callconv(.c) Str2NumResult {
    const v = arith.toNumber(Value.heap(s), null);
    return switch (v.tag) {
        .int => .{ .status = 0, .value = @bitCast(v.asInt()) },
        .float => .{ .status = 1, .value = @bitCast(v.asFloat()) },
        else => .{ .status = -1, .value = 0 },
    };
}
