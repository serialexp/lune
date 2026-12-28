//! Tests for `nativegen.zig` — core.
//!
//! Extracted verbatim from `nativegen.zig`; bodies are unchanged.
//! Shared harness lives in `nativegen_testutil.zig`.

const nativegen = @import("nativegen.zig");
const std = @import("std");
const builtin = @import("builtin");
const x64 = @import("x64.zig");
const trace = @import("trace.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const arr = @import("array.zig");
const Value = value.Value;
const RegWindow = @import("regwindow.zig").RegWindow;
const Trace = @import("trace_code.zig").TraceCode;
const Reg = x64.Reg;
const object = @import("object.zig");
const function = @import("function.zig");
const bytecode = @import("bytecode.zig");
const testing = std.testing;
const irinterp = @import("irinterp.zig");
const I = trace.IrInstr;
const S = trace.SlotStore;

const McodeArena = nativegen.McodeArena;
const NativeResult = nativegen.NativeResult;
const NativeResultLedgerLayout = nativegen.NativeResultLedgerLayout;
const compileInto = nativegen.compileInto;
const is_x64_linux = nativegen.is_x64_linux;
const mapExecutable = nativegen.mapExecutable;

const util = @import("nativegen_testutil.zig");
const expectMatch = util.expectMatch;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "McodeArena: freeing every live page never allocates; stale and repeated frees are ignored" {
    // Doc 61 §7.1: a collection retiring a batch of compiled traces frees
    // their pages on the collection path, so `free` must not allocate —
    // `alloc` reserves the free-list room up front. Arm the allocator to fail
    // after the pages exist: every free must still land on the free list.
    if (comptime !is_x64_linux) return error.SkipZigTest;
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var arena = McodeArena.init(failing.allocator());
    defer arena.deinit();
    const code: [40]u8 = @splat(0xc3); // `ret` padding
    var pages: [32]nativegen.ExecPage = undefined;
    for (&pages) |*p| p.* = try arena.alloc(&code);
    try testing.expectEqual(@as(u32, pages.len), arena.live_pages.count());

    failing.fail_index = failing.alloc_index; // the next allocation fails
    const stale = pages[3].owner.arena;
    for (&pages) |*p| p.deinit();
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(@as(u32, 0), arena.live_pages.count());
    try testing.expectEqual(pages.len, arena.free_list.items.len);

    // A repeated free of an already-freed generation is a no-op.
    arena.free(stale.region, stale.offset, stale.cap, stale.generation);
    try testing.expectEqual(pages.len, arena.free_list.items.len);

    // Reuse takes a free slot and keeps the reservation invariant.
    failing.fail_index = std.math.maxInt(usize);
    var again = try arena.alloc(&code);
    try testing.expectEqual(pages.len - 1, arena.free_list.items.len);
    try testing.expect(arena.free_list.capacity >= arena.free_list.items.len + arena.live_pages.count());
    again.deinit();
}

test "nativegen B-3a: NativeResult silent ABI tail preserves every ledger offset" {
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_len"), @offsetOf(NativeResult, "ledger_len"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_cum"), @offsetOf(NativeResult, "ledger_cum"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_id"), @offsetOf(NativeResult, "ledger_id"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_exit"), @offsetOf(NativeResult, "ledger_exit"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_reason"), @offsetOf(NativeResult, "ledger_reason"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_kind"), @offsetOf(NativeResult, "ledger_kind"));
    try testing.expectEqual(@offsetOf(NativeResultLedgerLayout, "ledger_outcome"), @offsetOf(NativeResult, "ledger_outcome"));
    try testing.expectEqual(@sizeOf(NativeResultLedgerLayout), @offsetOf(NativeResult, "silent_active"));
}

test "nativegen doc 55 §2d: link, linked-loop-done, and deopt exits carry a data-switched silent check" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena = McodeArena.init(gpa);
    defer arena.deinit();

    var link_code = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var link_proto = bytecode.Proto{ .code = &link_code, .name = "b3-link", .id = 501 };
    var link_instrs = [_]I{.{ .op = .link, .aux = 0 }};
    var link_trace = Trace{ .anchor = .{ .proto = &link_proto, .pc = 0, .proto_id = link_proto.id }, .instrs = &link_instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    var link_ct = compileInto(gpa, &arena, &link_trace, 501, null, null) orelse return error.NativeBailedUnexpectedly;
    defer link_ct.deinit();
    var saw_link = false;
    for (link_ct.silent_sites) |p| if (p.kind == .link_terminal) {
        saw_link = true;
        try util.expectSilentCheck(&link_ct, p);
        try testing.expectEqual(@as(usize, 0), p.metadata_cell.*);
    };
    try testing.expect(saw_link);
    var no_tags = [_]u8{};
    var no_payloads = [_]u64{};
    const unpromoted = link_ct.run(RegWindow.of(&no_tags, &no_payloads));
    try testing.expectEqual(@as(u64, 0), unpromoted.silent_active);
    try testing.expectEqual(@as(u64, 0), unpromoted.silent_transitions);
    try testing.expectEqual(@as(u64, 0), unpromoted.silent_cell);
    try testing.expectEqual(@as(u64, 0), unpromoted.silent_cum);

    var loop_code = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.opAx(.for_loop, 0, 0), bytecode.Instr.op0(.halt) };
    // Doc 61 §5 site 5: the linked loop-done exit needs a maskable proto with
    // `R[a+3]` in the window and dead after the loop.
    const loop_live: [3]u64 = @splat(0);
    var loop_proto = bytecode.Proto{ .code = &loop_code, .name = "b3-loopdone", .id = 502, .num_registers = 4, .reg_live = .{ .words = 1, .bits = &loop_live }, .maskable = true };
    var loop_instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .guard_int, .a = 0 },
        .{ .op = .guard_int, .a = 1 },
        .{ .op = .lt, .a = 0, .b = 1 },
        .{ .op = .guard_true, .a = 4, .aux = 2 },
        .{ .op = .loop },
    };
    var loop_trace = Trace{ .anchor = .{ .proto = &loop_proto, .pc = 1, .proto_id = loop_proto.id }, .instrs = &loop_instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    var loop_ct = compileInto(gpa, &arena, &loop_trace, 502, null, null) orelse return error.NativeBailedUnexpectedly;
    defer loop_ct.deinit();
    var saw_loopdone = false;
    for (loop_ct.silent_sites) |p| if (p.kind == .loop_done_linked) {
        saw_loopdone = true;
        try util.expectSilentCheck(&loop_ct, p);
        try testing.expectEqual(@as(usize, 0), p.metadata_cell.*);
    };
    try testing.expect(saw_loopdone);

    var deopt_code = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt) };
    var deopt_proto = bytecode.Proto{ .code = &deopt_code, .name = "b3-deopt", .id = 503 };
    loop_instrs[5].aux = 1;
    var deopt_trace = Trace{ .anchor = .{ .proto = &deopt_proto, .pc = 0, .proto_id = deopt_proto.id }, .instrs = &loop_instrs, .consts = &.{}, .entry_slots = &.{}, .entry_guards = &.{} };
    var deopt_ct = compileInto(gpa, &arena, &deopt_trace, 503, null, null) orelse return error.NativeBailedUnexpectedly;
    defer deopt_ct.deinit();
    var saw_deopt = false;
    for (deopt_ct.silent_sites) |p| if (p.kind == .deopt) {
        saw_deopt = true;
        try util.expectSilentCheck(&deopt_ct, p);
        // The deopt fall-through is the unchanged `jmp deopt_exit` (E9 rel32).
        try testing.expectEqual(@as(u8, 0xE9), deopt_ct.page.code[p.resume_off]);
        try testing.expectEqual(@as(usize, 0), p.metadata_cell.*);
    };
    try testing.expect(saw_deopt);
}

test "nativegen: ?RecordedBuiltin is laid out [payload, has_value] (guard_builtin prologue contract)" {
    // The native `guard_builtin` prologue reads the callee's `pure` field with two byte
    // compares relative to NATIVE_PURE_OFF: the payload ordinal at +0 and the non-null
    // flag at +1. Pin that `[payload, has_value]` order here so a toolchain change to
    // the optional-enum layout fails this test instead of silently miscompiling the
    // identity guard (the size is comptime-asserted next to the constant above).
    var p: ?function.RecordedBuiltin = .sqrt;
    const bytes = std.mem.asBytes(&p);
    try std.testing.expectEqual(@as(u8, @intFromEnum(function.RecordedBuiltin.sqrt)), bytes[0]); // payload at +0
    try std.testing.expectEqual(@as(u8, 1), bytes[1]); // has_value flag at +1
    p = null;
    try std.testing.expectEqual(@as(u8, 0), bytes[1]); // flag clears on null
}

test "nativegen: clean integer counting loop matches the interpreter" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // while (i < limit) { acc += i; i += 1; }  — regs: r0=i, r1=limit, r2=acc.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4: i < limit
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc
        .{ .op = .guard_int, .a = 6 }, // 7
        .{ .op = .add, .a = 6, .b = 0 }, // 8: acc + i
        .{ .op = .konst, .aux = 0 }, // 9: 1
        .{ .op = .add, .a = 0, .b = 9 }, // 10: i + 1
        .{ .op = .phi, .b = 8, .aux = 2 },
        .{ .op = .phi, .b = 10, .aux = 0 },
        .{ .op = .loop }, // 11
    };
    var consts = [_]Value{Value.int(1)};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };

    // i=1..5: commits 4 iterations (1+2+3+4=10), exits when i==5 (5<5 false).
    try expectMatch(&t, &.{ Value.int(1), Value.int(5), Value.int(0) });
    // A tighter limit: 0 commits.
    try expectMatch(&t, &.{ Value.int(7), Value.int(3), Value.int(100) });
}

/// Build a one-iteration-shaped loop whose body computes `acc = X <op> N` with X and N
/// integer constants, carrying the result into slot 2. The native `emitShift` lowering
/// is differential-checked against the tier-1a oracle (`arith.shl`/`arith.shr`), which is
/// the source of truth for Lua's shift semantics — so this exercises every count regime
/// (in-range, ≥64 → 0, negative → reverse direction, INT64_MIN) without re-deriving the
/// expected bits here.
fn expectShiftMatch(op: trace.IrOp, x: i64, n: i64) !void {
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4: i < limit
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc (overwritten each iter)
        .{ .op = .guard_int, .a = 6 }, // 7
        .{ .op = .konst, .aux = 1 }, // 8: X
        .{ .op = .konst, .aux = 2 }, // 9: N
        .{ .op = op, .a = 8, .b = 9, .ty = .int }, // 10: X <op> N
        .{ .op = .konst, .aux = 0 }, // 11: 1
        .{ .op = .add, .a = 0, .b = 11, .ty = .int }, // 12: i + 1
        .{ .op = .phi, .b = 10, .aux = 2 }, // 13: acc <- X <op> N
        .{ .op = .phi, .b = 12, .aux = 0 }, // 14: i carry
        .{ .op = .loop }, // 15
    };
    var consts = [_]Value{ Value.int(1), Value.int(x), Value.int(n) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // i=0, limit=3 → 3 iterations, each storing the same X<op>N into acc.
    try expectMatch(&t, &.{ Value.int(0), Value.int(3), Value.int(0) });
}

test "nativegen: shl/shr native lowering matches the Lua shift oracle across count regimes" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const MIN = std.math.minInt(i64);
    // shl: logical left for n≥0, logical right by |n| for n<0, 0 for |n|≥64.
    try expectShiftMatch(.shl, 1, 0); // identity
    try expectShiftMatch(.shl, 1, 5); // 32
    try expectShiftMatch(.shl, 1, 63); // sign bit set → INT64_MIN pattern
    try expectShiftMatch(.shl, 1, 64); // ≥64 → 0
    try expectShiftMatch(.shl, 1, 100); // ≥64 → 0
    try expectShiftMatch(.shl, 0x1234, -4); // negative → logical >>4
    try expectShiftMatch(.shl, -1, -1); // all-ones, logical >>1 → 0x7FFF…F
    try expectShiftMatch(.shl, -1, -64); // |n|=64 → 0
    try expectShiftMatch(.shl, 1, MIN); // INT64_MIN count (neg wraps) → 0
    try expectShiftMatch(.shl, -1, MIN); // INT64_MIN count, all-ones value → 0
    // shr: mirror — logical right for n≥0, logical left by |n| for n<0.
    try expectShiftMatch(.shr, 256, 4); // 16
    try expectShiftMatch(.shr, -1, 63); // logical >>63 → 1
    try expectShiftMatch(.shr, -1, 64); // ≥64 → 0
    try expectShiftMatch(.shr, 1, -5); // negative → logical <<5 → 32
    try expectShiftMatch(.shr, 1, -64); // |n|=64 → 0
    try expectShiftMatch(.shr, -1, MIN); // INT64_MIN count → 0
    // sar (~>>): arithmetic right for n≥0 (sign-extends), logical left by |n| for n<0,
    // sign-fill for n≥64, 0 for |n|≥64 on the reverse leg.
    try expectShiftMatch(.sar, 256, 4); // 16 (positive operand == logical)
    try expectShiftMatch(.sar, -1, 1); // sign-extend → -1
    try expectShiftMatch(.sar, -1, 63); // sign-extend → -1 (NOT 1 like shr)
    try expectShiftMatch(.sar, -4, 1); // -2
    try expectShiftMatch(.sar, -1, 64); // ≥64 → sign fill -1
    try expectShiftMatch(.sar, -1, 100); // ≥64 → sign fill -1
    try expectShiftMatch(.sar, 1, 64); // ≥64, positive → 0
    try expectShiftMatch(.sar, MIN, 100); // ≥64, negative → -1
    try expectShiftMatch(.sar, MIN, 63); // sign-extend INT64_MIN → -1
    try expectShiftMatch(.sar, 1, -5); // negative count → logical <<5 → 32
    try expectShiftMatch(.sar, 1, -64); // |n|=64 → 0
    try expectShiftMatch(.sar, -1, MIN); // INT64_MIN count → 0
}

test "nativegen(E2): an internal φ (slot-less carry) matches the oracle and is never flushed" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // A hand-built trace shaped like an SR product (no source trigger yet): a
    // slot-less internal φ `m` is initialised in the preheader to 100 and steps
    // +10 each iteration; the body accumulates it into a real slot.
    //   m = 100;  while (i < limit) { acc += m; i += 1; m += 10; }
    // regs: r0=i, r1=limit, r2=acc. `m` backs NO register (aux = PHI_INTERNAL) —
    // it lives in a computed home, is excluded from the prologue tag-checks, and
    // is NEVER written to regs[] at deopt. A wrong home/flush corrupts r0/r1/r2,
    // which the oracle compares bit-for-bit.
    var instrs = [_]I{
        .{ .op = .konst, .aux = 0 }, // 0: 100 — m init (run-once region)
        .{ .op = .preheader }, // 1: marker
        .{ .op = .slot_load, .aux = 0 }, // 2: i
        .{ .op = .slot_load, .aux = 1 }, // 3: limit
        .{ .op = .phi, .a = 0, .b = 15, .aux = trace.PHI_INTERNAL, .ty = .int }, // 4: m (b → node 15, m+10)
        .{ .op = .guard_int, .a = 2 }, // 5
        .{ .op = .guard_int, .a = 3 }, // 6
        .{ .op = .lt, .a = 2, .b = 3 }, // 7: i < limit
        .{ .op = .guard_true, .a = 7 }, // 8
        .{ .op = .slot_load, .aux = 2 }, // 9: acc
        .{ .op = .guard_int, .a = 9 }, // 10
        .{ .op = .add, .a = 9, .b = 4, .ty = .int }, // 11: acc + m
        .{ .op = .konst, .aux = 1 }, // 12: 1
        .{ .op = .add, .a = 2, .b = 12, .ty = .int }, // 13: i + 1
        .{ .op = .konst, .aux = 2 }, // 14: 10
        .{ .op = .add, .a = 4, .b = 14, .ty = .int }, // 15: m + 10  (m back-edge)
        .{ .op = .phi, .b = 11, .aux = 2 }, // 16: acc carry  (b → node 11, acc+m)
        .{ .op = .phi, .b = 13, .aux = 0 }, // 17: i carry
        .{ .op = .loop }, // 18
    };
    var consts = [_]Value{ Value.int(100), Value.int(1), Value.int(10) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };

    // i=0..5, limit=5: m runs 100,110,...,140; acc = 100+110+120+130+140 = 600.
    try expectMatch(&t, &.{ Value.int(0), Value.int(5), Value.int(0) });
    // Mid-loop exit after 3 commits (limit=3): m never reaches regs[].
    try expectMatch(&t, &.{ Value.int(0), Value.int(3), Value.int(0) });
    // Immediate exit (i >= limit on entry): 0 commits, regs untouched.
    try expectMatch(&t, &.{ Value.int(7), Value.int(3), Value.int(0) });

    // Hand-check the oracle itself against expected regs — expectMatch only
    // proves tier-1a ≡ tier-1b, so a shared wrong Δ would pass it. Pin the
    // actual values so the internal-φ carry arithmetic is independently correct.
    {
        var regs = [_]Value{ Value.int(0), Value.int(5), Value.int(0) };
        const values = try testing.allocator.alloc(Value, instrs.len);
        defer testing.allocator.free(values);
        const completed = irinterp.executeValues(&t, &regs, values).completed;
        try testing.expectEqual(@as(usize, 5), completed);
        try testing.expectEqual(@as(i64, 5), regs[0].asInt()); // i
        try testing.expectEqual(@as(i64, 5), regs[1].asInt()); // limit
        try testing.expectEqual(@as(i64, 600), regs[2].asInt()); // acc
    }
}

test "nativegen(E2): a FLOAT internal φ (the SR `denom` shape) carries in an XMM computed home" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // The actual strength-reduction target shape (pi_leibniz's `denom`): a float
    // internal φ initialised in the preheader and stepped by a float constant.
    //   denom = 1.0;  while (i < limit) { acc += denom; i += 1; denom += 2.0; }
    // r0=i (int), r1=limit (int), r2=acc (FLOAT). `denom` lives in an XMM computed
    // home — it is seeded once before loop_top and shuffled at the back-edge, never
    // flushed at deopt. acc is a carried FLOAT slot (XMM home, TAG_FLOAT flush), so
    // the test also exercises a float computed home alongside a float carried slot.
    var instrs = [_]I{
        .{ .op = .konst, .aux = 0 }, // 0: 1.0 — denom init (run-once)
        .{ .op = .preheader }, // 1
        .{ .op = .slot_load, .aux = 0 }, // 2: i
        .{ .op = .slot_load, .aux = 1 }, // 3: limit
        .{ .op = .phi, .a = 0, .b = 15, .aux = trace.PHI_INTERNAL, .ty = .float }, // 4: denom
        .{ .op = .guard_int, .a = 2 }, // 5
        .{ .op = .guard_int, .a = 3 }, // 6
        .{ .op = .lt, .a = 2, .b = 3 }, // 7: i < limit
        .{ .op = .guard_true, .a = 7 }, // 8
        .{ .op = .slot_load, .aux = 2 }, // 9: acc
        .{ .op = .guard_float, .a = 9 }, // 10
        .{ .op = .add, .a = 9, .b = 4, .ty = .float }, // 11: acc + denom
        .{ .op = .konst, .aux = 1 }, // 12: 1
        .{ .op = .add, .a = 2, .b = 12, .ty = .int }, // 13: i + 1
        .{ .op = .konst, .aux = 2 }, // 14: 2.0
        .{ .op = .add, .a = 4, .b = 14, .ty = .float }, // 15: denom + 2.0 (back-edge)
        .{ .op = .phi, .b = 11, .aux = 2 }, // 16: acc carry
        .{ .op = .phi, .b = 13, .aux = 0 }, // 17: i carry
        .{ .op = .loop }, // 18
    };
    var consts = [_]Value{ Value.float(1.0), Value.int(1), Value.float(2.0) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };

    // i=0..4, limit=4: denom = 1,3,5,7; acc = 1+3+5+7 = 16.0.
    try expectMatch(&t, &.{ Value.int(0), Value.int(4), Value.float(0.0) });
    // Mid-loop exit (limit=2): denom carried, acc=1+3=4.0; denom never in regs[].
    try expectMatch(&t, &.{ Value.int(0), Value.int(2), Value.float(0.0) });

    // Hand-check the oracle's actual float values (expectMatch is Δ-blind).
    {
        var regs = [_]Value{ Value.int(0), Value.int(4), Value.float(0.0) };
        const values = try testing.allocator.alloc(Value, instrs.len);
        defer testing.allocator.free(values);
        const completed = irinterp.executeValues(&t, &regs, values).completed;
        try testing.expectEqual(@as(usize, 4), completed);
        try testing.expectEqual(@as(i64, 4), regs[0].asInt());
        try testing.expectEqual(@as(f64, 16.0), regs[2].asFloat());
    }
}

test "nativegen: a guard_int failure side-exits with completed==0" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit (will be a float at runtime)
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3 — fails: limit is float
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .konst, .aux = 0 }, // 6: 1
        .{ .op = .add, .a = 0, .b = 6 }, // 7: i+1
        .{ .op = .phi, .b = 7, .aux = 0 },
        .{ .op = .loop }, // 8
    };
    var consts = [_]Value{Value.int(1)};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // limit is a float → guard_int #3 fails on the very first iteration.
    try expectMatch(&t, &.{ Value.int(0), Value.float(5.0) });
}

test "nativegen: a loop-carried boolean is boxed with the boolean tag" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // r1 := (i < 10) each iteration; r0 := i+1. Exits when i==10.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .guard_int, .a = 0 }, // 1
        .{ .op = .konst, .aux = 0 }, // 2: 10
        .{ .op = .lt, .a = 0, .b = 2 }, // 3: i < 10  (BOOL, loop-carried)
        .{ .op = .konst, .aux = 1 }, // 4: 1
        .{ .op = .add, .a = 0, .b = 4 }, // 5: i + 1
        .{ .op = .guard_true, .a = 3 }, // 6
        .{ .op = .phi, .b = 5, .aux = 0 },
        .{ .op = .phi, .b = 3, .aux = 1 },
        .{ .op = .loop }, // 7
    };
    var consts = [_]Value{ Value.int(10), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // r1 must end as boolean(true) (tag=1), NOT int(1) (tag=2) — the oracle catches it.
    try expectMatch(&t, &.{ Value.int(0), Value.nil() });
}

test "nativegen: guard_true on an integer always passes (int 0 is truthy)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i (starts at 0)
        .{ .op = .guard_int, .a = 0 }, // 1
        .{ .op = .guard_true, .a = 0 }, // 2: truthy-guard on the int itself
        .{ .op = .konst, .aux = 0 }, // 3: 3
        .{ .op = .lt, .a = 0, .b = 3 }, // 4: i < 3
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .konst, .aux = 1 }, // 6: 1
        .{ .op = .add, .a = 0, .b = 6 }, // 7: i+1
        .{ .op = .phi, .b = 7, .aux = 0 },
        .{ .op = .loop }, // 8
    };
    var consts = [_]Value{ Value.int(3), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // i=0,1,2 commit (guard_true on int 0 must NOT exit); exits at i=3. completed==3.
    try expectMatch(&t, &.{Value.int(0)});
}

test "nativegen: guard_false on an integer side-exits immediately" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0
        .{ .op = .guard_int, .a = 0 }, // 1
        .{ .op = .guard_false, .a = 0 }, // 2: int is truthy → guard_false fails
        .{ .op = .phi, .b = 0, .aux = 0 },
        .{ .op = .loop }, // 3
    };
    var consts = [_]Value{};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectMatch(&t, &.{Value.int(5)}); // completed==0, regs unchanged
}

test "nativegen: guard_step_up/down pass exactly when tier-0 counts that way" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // tier-0 counts upward iff 0 < step (Lua 5.4): a NaN or ±0 step counts
    // down. (A zero step raises in `for_prep`, but the guard is still exact.)
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const Case = struct { step: Value, up: bool };
    const cases = [_]Case{
        .{ .step = Value.int(1), .up = true },          .{ .step = Value.int(0), .up = false },
        .{ .step = Value.int(-1), .up = false },        .{ .step = Value.int(std.math.minInt(i64)), .up = false },
        .{ .step = Value.int(std.math.maxInt(i64)), .up = true }, .{ .step = Value.float(0.5), .up = true },
        .{ .step = Value.float(-0.5), .up = false },    .{ .step = Value.float(0.0), .up = false },
        .{ .step = Value.float(-0.0), .up = false },    .{ .step = Value.float(nan), .up = false },
        .{ .step = Value.float(inf), .up = true },      .{ .step = Value.float(-inf), .up = false },
        .{ .step = Value.float(std.math.floatTrueMin(f64)), .up = true },
    };
    for (cases) |c| {
        for ([_]trace.IrOp{ .guard_step_up, .guard_step_down }) |op| {
            var instrs = [_]I{
                .{ .op = .slot_load, .aux = 0 }, // 0: i (starts at 0)
                .{ .op = .guard_int, .a = 0 }, // 1
                .{ .op = .slot_load, .aux = 1 }, // 2: step
                .{ .op = if (c.step.isInt()) .guard_int else .guard_float, .a = 2 }, // 3
                .{ .op = op, .a = 2 }, // 4
                .{ .op = .konst, .aux = 0 }, // 5: 3
                .{ .op = .lt, .a = 0, .b = 5 }, // 6: i < 3
                .{ .op = .guard_true, .a = 6 }, // 7
                .{ .op = .konst, .aux = 1 }, // 8: 1
                .{ .op = .add, .a = 0, .b = 8 }, // 9: i + 1
                .{ .op = .phi, .b = 9, .aux = 0 },
                .{ .op = .loop },
            };
            var consts = [_]Value{ Value.int(3), Value.int(1) };
            var es = [_]u16{};
            const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
            // A passing guard lets all three iterations commit; a failing one
            // exits before the first.
            var regs = [_]Value{ Value.int(0), c.step };
            var values: [instrs.len]Value = undefined;
            const passes = c.up == (op == .guard_step_up);
            try testing.expectEqual(@as(usize, if (passes) 3 else 0), irinterp.executeValues(&t, &regs, &values).completed);
            try expectMatch(&t, &.{ Value.int(0), c.step });
        }
    }
}

test "nativegen: guard_for_nov passes exactly when bound + step does not overflow" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const Case = struct { bound: i64, step: i64, passes: bool };
    const cases = [_]Case{
        .{ .bound = max - 1, .step = 1, .passes = true }, .{ .bound = max, .step = 1, .passes = false },
        .{ .bound = min + 1, .step = -1, .passes = true }, .{ .bound = min, .step = -1, .passes = false },
        .{ .bound = 0, .step = max, .passes = true },      .{ .bound = 1, .step = max, .passes = false },
        .{ .bound = 0, .step = min, .passes = true },      .{ .bound = -1, .step = min, .passes = false },
        .{ .bound = max, .step = -1, .passes = true },     .{ .bound = min, .step = 1, .passes = true },
    };
    for (cases) |c| {
        var instrs = [_]I{
            .{ .op = .slot_load, .aux = 0 }, // 0: i (starts at 0)
            .{ .op = .guard_int, .a = 0 }, // 1
            .{ .op = .slot_load, .aux = 1 }, // 2: bound
            .{ .op = .guard_int, .a = 2 }, // 3
            .{ .op = .slot_load, .aux = 2 }, // 4: step
            .{ .op = .guard_int, .a = 4 }, // 5
            .{ .op = .guard_for_nov, .a = 2, .b = 4 }, // 6
            .{ .op = .konst, .aux = 0 }, // 7: 3
            .{ .op = .lt, .a = 0, .b = 7 }, // 8: i < 3
            .{ .op = .guard_true, .a = 8 }, // 9
            .{ .op = .konst, .aux = 1 }, // 10: 1
            .{ .op = .add, .a = 0, .b = 10 }, // 11: i + 1
            .{ .op = .phi, .b = 11, .aux = 0 },
            .{ .op = .loop },
        };
        var consts = [_]Value{ Value.int(3), Value.int(1) };
        var es = [_]u16{};
        const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
        // A passing guard lets all three iterations commit; a failing one
        // exits before the first.
        var regs = [_]Value{ Value.int(0), Value.int(c.bound), Value.int(c.step) };
        var values: [instrs.len]Value = undefined;
        try testing.expectEqual(@as(usize, if (c.passes) 3 else 0), irinterp.executeValues(&t, &regs, &values).completed);
        try expectMatch(&t, &.{ Value.int(0), Value.int(c.bound), Value.int(c.step) });
    }
}

test "Closure.upvalues' length sits where the inline seed prologue reads it" {
    const layout = @import("nativegen_layout.zig");
    var cells: [3]*function.Upvalue = undefined;
    var cl: function.Closure = undefined;
    cl.upvalues = &cells;
    const at: *const usize = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(&cl)) + @as(usize, @intCast(layout.CLOSURE_UPVALUES_LEN_OFF))));
    try std.testing.expectEqual(@as(usize, 3), at.*);
}

test "nativegen_alloc: AbiEvict shadows sunk stores under snapshotless linked_loop_done" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;

    const string = @import("string.zig");
    const tbl = try table.Table.create(gpa);
    defer tbl.destroy(gpa);
    const key = try string.String.create(gpa, "k");
    defer key.destroy(gpa);
    const key_val = Value.heap(&key.header);
    try tbl.set(gpa, key_val, Value.int(0));
    const sm = tbl.hashSlotOf(key_val).?;

    var live = [_]u64{ 0, 0, 0 };
    var code = [_]bytecode.Instr{
        bytecode.Instr.op0(.ret),
        bytecode.Instr.opAx(.for_loop, 1, -2),
        bytecode.Instr.op0(.ret),
    };
    const proto = bytecode.Proto{
        .code = &code,
        .name = "abi_evict_lld",
        .num_registers = 6,
        .reg_live = .{ .words = 1, .bits = &live },
        .maskable = true,
    };

    var consts_arr = [_]Value{ Value.int(10), key_val };
    const n_vals: usize = 8;

    // Layout: slot_loads + guards, href + guard_hash, mod (enables divides / rdx eviction),
    // then 8 distinct live `add` values (with no intervening callout/div) overflowing the
    // 9 GP alloc regs into ABI regs {.rdx, .rdi, .rsi}, then lt + guard_true (aux=2),
    // then 8 sunk hstores (writing the ABI-evicted value last), phi + loop.
    // Zero exit_snapshots simulates SnapshotLimit compaction.
    var instrs: std.ArrayList(I) = .empty;
    defer instrs.deinit(gpa);

    try instrs.appendSlice(gpa, &.{
        .{ .op = .slot_load, .aux = 0 }, // 0: table
        .{ .op = .guard_table, .a = 0 }, // 1
        .{ .op = .slot_load, .aux = 1 }, // 2: i
        .{ .op = .guard_int, .a = 2 }, // 3
        .{ .op = .slot_load, .aux = 2 }, // 4: limit
        .{ .op = .guard_int, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 3 }, // 6: divisor
        .{ .op = .guard_int, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 10
        .{ .op = .konst, .aux = 1 }, // 9: key 42
        .{ .op = .mod, .a = 2, .b = 6, .ty = .int }, // 10: evicts .rdx via divides
    });
    const href_ref: u16 = @intCast(instrs.items.len);
    try instrs.append(gpa, .{ .op = .href, .a = 0, .b = 9, .aux = @import("trace_ir.zig").HrefAux.encode(sm.slot, sm.mask).? });
    try instrs.append(gpa, .{ .op = .guard_hash, .a = href_ref, .aux = 1 });

    var vals: [n_vals]u16 = undefined;
    var prev: u16 = 2; // start from `i` (= 1)
    for (0..n_vals) |k| {
        const val_ref: u16 = @intCast(instrs.items.len);
        try instrs.append(gpa, .{ .op = .add, .a = prev, .b = 8 }); // prev + 10
        vals[k] = val_ref;
        prev = val_ref;
    }
    const lt_ref: u16 = @intCast(instrs.items.len);
    try instrs.append(gpa, .{ .op = .lt, .a = 2, .b = 4 });
    const guard_idx: usize = instrs.items.len;
    try instrs.append(gpa, .{ .op = .guard_true, .a = lt_ref, .aux = 2 }); // exit_pc 2 -> source pc 1 (for_loop)
    for (0..n_vals) |k| {
        try instrs.append(gpa, .{ .op = .hstore, .a = href_ref, .b = vals[k], .ord = 1 });
    }
    try instrs.append(gpa, .{ .op = .phi, .b = 2, .aux = 1 });
    try instrs.append(gpa, .{ .op = .loop });

    var es = [_]u16{};
    const t = Trace{
        .anchor = .{ .proto = &proto, .pc = 0, .proto_id = 0 },
        .instrs = instrs.items,
        .consts = &consts_arr,
        .entry_slots = &es,
        .entry_guards = &.{},
        .exit_snapshots = &.{},
    };
    try testing.expect(t.nativeLinkedLoopDone(guard_idx));

    const kinds = try gpa.alloc(nativegen.Kind, t.instrs.len);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, t.instrs.len);
    defer gpa.free(slot_of);
    try testing.expect(nativegen.proveKinds(gpa, &t, kinds, slot_of));
    var alloc = nativegen.analyze(gpa, &t, kinds, slot_of) orelse return error.AnalyzeBailed;
    defer alloc.deinit(gpa);
    // At least one value was placed in an ABI register AND shadowed for exit stubs.
    try testing.expect(alloc.abi_shadow[0] != null or alloc.abi_shadow[1] != null or alloc.abi_shadow[2] != null);
    const xalloc = (try alloc.exitView(gpa)) orelse return error.ExpectedAbiShadow;
    defer gpa.free(xalloc.loc);
    switch (xalloc.loc[href_ref]) {
        .reg => |r| try testing.expect(r != .rdi and r != .rsi and r != .rdx),
        else => {},
    }
    for (vals) |vr| {
        switch (xalloc.loc[vr]) {
            .reg => |r| try testing.expect(r != .rdi and r != .rsi and r != .rdx),
            else => {},
        }
    }

    var arena = McodeArena.init(gpa);
    defer arena.deinit();
    var ct = compileInto(gpa, &arena, &t, 0, null, null) orelse return error.NativeBailedUnexpectedly;
    defer ct.deinit();

    const regs = [_]Value{ Value.heap(&tbl.header), Value.int(1), Value.int(1), Value.int(3), Value.nil(), Value.nil() };
    var tags: [regs.len]u8 = undefined;
    var pays: [regs.len]u64 = undefined;
    for (regs, 0..) |v, idx| {
        tags[idx] = @backingInt(v.tag);
        pays[idx] = v.payload.bits;
    }
    const res = ct.runLinkedLoopDone(RegWindow.of(&tags, &pays));
    try testing.expectEqual(@as(usize, 0), res.local_completed);
    const got = tbl.get(key_val);
    try testing.expect(got.isInt());
    try testing.expectEqual(@as(i64, 81), got.asInt());
}

test "nativegen: emitCopyReturn masks ABI-undefined upper bits for every narrow return width" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const ngemit = @import("nativegen_emit.zig");
    const trt = @import("table_runtime.zig");
    const gpa = testing.allocator;

    const run = struct {
        fn copy(alloc: std.mem.Allocator, comptime Ret: type, raw_rax: u64) !u64 {
            var a = x64.Assembler.init(alloc);
            defer a.deinit();
            // SysV arg0 (rdi) = poisoned raw_rax -> rax; emitCopyReturn -> rcx -> rax; ret.
            try a.movRegReg(.rax, .rdi);
            try ngemit.emitCopyReturn(&a, .rcx, .rax, Ret);
            try a.movRegReg(.rax, .rcx);
            try a.ret();
            try a.resolve();
            var page = try mapExecutable(a.code.items);
            defer page.deinit();
            const f: *const fn (u64) callconv(.c) u64 = @ptrCast(page.code.ptr);
            return f(raw_rax);
        }
    }.copy;

    // u32 enum (MutStatus / Status): upper 32 bits must be zeroed.
    try testing.expectEqual(@as(u64, 0), try run(gpa, trt.MutStatus, 0xDEAD_BEEF_0000_0000));
    try testing.expectEqual(@as(u64, 1), try run(gpa, trt.MutStatus, 0xDEAD_BEEF_0000_0001));
    try testing.expectEqual(@as(u64, 0x100), try run(gpa, trt.MutStatus, 0xDEAD_BEEF_0000_0100));
    try testing.expectEqual(@as(u64, 0x8000_0005), try run(gpa, trt.Status, 0xCAFE_BABE_8000_0005));
    // bool / u8 / i8 / u16 / i16 / i32 / u64 / i64:
    try testing.expectEqual(@as(u64, 0), try run(gpa, bool, 0xFFFF_FFFF_FFFF_FF00));
    try testing.expectEqual(@as(u64, 1), try run(gpa, bool, 0xFFFF_FFFF_FFFF_FF01));
    try testing.expectEqual(@as(u64, 0xAB), try run(gpa, u8, 0xFFFF_FFFF_FFFF_FFAB));
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), try run(gpa, i8, 0x1234_5678_9ABC_DEFB));
    try testing.expectEqual(@as(u64, 0x1234), try run(gpa, u16, 0xFFFF_FFFF_FFFF_1234));
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -2))), try run(gpa, i16, 0x1234_5678_9ABC_FFFE));
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -1))), try run(gpa, i32, 0x0000_0000_FFFF_FFFF));
    try testing.expectEqual(@as(u64, 0x1234_5678_9ABC_DEF0), try run(gpa, u64, 0x1234_5678_9ABC_DEF0));
}

test "nativegen: MutStatus and Status callouts emit 32-bit zero-extending copy after call" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const gc = @import("gc.zig");
    const trt = @import("table_runtime.zig");
    const gpa = testing.allocator;

    var heap = gc.Heap.init(gpa);
    defer heap.deinit();

    var code_words = [_]bytecode.Instr{ bytecode.Instr.op0(.halt), bytecode.Instr.op0(.halt) };
    var proto = bytecode.Proto{
        .code = &code_words,
        .name = "mut_status_width",
        .id = 9101,
        .num_registers = 4,
    };

    // Precise loop trace calling `tinsertAppend` (MutStatus = enum(u32)) and
    // `tnew` (Status = enum(u32)), verifying the emitted instruction immediately
    // after `call rax; add rsp, 8` is 32-bit `mov ecx, eax` (0x89 0xC1) rather
    // than 64-bit `mov rcx, rax` (0x48 0x89 0xC1) or 8-bit `movzx rcx, al`.
    var instrs = [_]I{
        .{ .op = .guard_gc, .aux = 2, .snap = 1 },
        .{ .op = .tnew, .aux = 0, .snap = 1 },
        .{ .op = .konst, .aux = 0 },
        .{ .op = .tinsert, .a = 1, .b = 1, .aux = 2, .snap = 2 },
        .{ .op = .loop },
    };
    var consts_arr = [_]Value{Value.int(7)};
    var snaps = [_]@import("trace_snapshot.zig").Snapshot{
        .{ .resume_pc = 0, .slots_begin = 0, .slots_len = 0, .register_count = 4 },
        .{ .resume_pc = 1, .slots_begin = 0, .slots_len = 0, .register_count = 4 },
    };
    var t = Trace{
        .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .instrs = &instrs,
        .consts = &consts_arr,
        .entry_slots = &.{},
        .entry_guards = &.{},
        .deopt_mode = .committed,
        .inline_effects = true,
        .exit_snapshots = &snaps,
        .exit_snapshot_slots = &.{},
    };
    var arena = McodeArena.init(gpa);
    defer arena.deinit();
    var ct = compileInto(gpa, &arena, &t, 0, null, &heap) orelse return error.NativeBailedUnexpectedly;
    defer ct.deinit();

    // Locate `movabs rax, <fn_addr>; call rax; add rsp, 8` for both `tnew` and `tinsertAppend`,
    // and assert the very next instruction is `mov ecx, eax` (89 C1).
    const code = ct.page.code;
    for ([_]usize{ @intFromPtr(&trt.tnew), @intFromPtr(&trt.tinsertAppend) }) |fn_addr| {
        var pat: [19]u8 = undefined;
        // 48 B8 <imm64>  (movabs rax, fn_addr)
        pat[0] = 0x48;
        pat[1] = 0xB8;
        std.mem.writeInt(u64, pat[2..10], fn_addr, .little);
        // FF D0          (call rax)
        pat[10] = 0xFF;
        pat[11] = 0xD0;
        // 48 81 C4 08 00 00 00  (add rsp, 8)
        pat[12] = 0x48;
        pat[13] = 0x81;
        pat[14] = 0xC4;
        std.mem.writeInt(u32, pat[15..19], 8, .little);
        const pos = std.mem.indexOf(u8, code, &pat) orelse return error.CalloutSequenceNotFound;
        const after = code[pos + pat.len ..];
        try testing.expect(after.len >= 2);
        try testing.expectEqualSlices(u8, &.{ 0x89, 0xC1 }, after[0..2]);
    }
}

test "nativegen: homeless, pin_only, and snapshot-only slots keep explicit Loc.none through callout mask" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const ngalloc = @import("nativegen_alloc.zig");
    const ngart = @import("nativegen_artifact.zig");
    const prove = @import("nativegen_prove.zig");
    const snap_mod = @import("trace_snapshot.zig");
    const gpa = testing.allocator;

    var code_words = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var proto = bytecode.Proto{
        .code = &code_words,
        .name = "loc_none_callout",
        .id = 9102,
        .num_registers = 4,
    };

    // Slot 0: carried float input to `fsin` (body callout -> runs `noteLoc` over all slots).
    // Slot 1: invariant `pin_only` (`guard_is_nil` only; no body reads).
    // Slot 2: invariant `.none`-kinded snapshot-only load (referenced only in exit snapshot).
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_float, .a = 0, .aux = 0, .snap = 1 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .guard_is_nil, .a = 2, .aux = 0, .snap = 1 },
        .{ .op = .slot_load, .aux = 2 },
        .{ .op = .fsin, .a = 0 },
        .{ .op = .phi, .a = 0, .b = 5, .aux = 0 },
        .{ .op = .loop },
    };
    var snap_slots = [_]snap_mod.SnapshotSlot{
        .{ .slot = 2, .ref = 4 },
    };
    var snaps = [_]snap_mod.Snapshot{
        .{ .resume_pc = 0, .slots_begin = 0, .slots_len = 1, .register_count = 4 },
    };
    var t = Trace{
        .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .instrs = &instrs,
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
        .deopt_mode = .committed,
        .exit_snapshots = &snaps,
        .exit_snapshot_slots = &snap_slots,
    };

    const kinds = try gpa.alloc(ngart.Kind, instrs.len);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, instrs.len);
    defer gpa.free(slot_of);
    try testing.expect(prove.proveKinds(gpa, &t, kinds, slot_of));
    var alloc = ngalloc.analyze(gpa, &t, kinds, slot_of) orelse return error.NativeBailedUnexpectedly;
    defer alloc.deinit(gpa);

    try testing.expect(alloc.callout_save_count != 0);
    var saw_pin = false;
    var saw_dead = false;
    for (alloc.slots) |s| {
        if (s.slot == 1) {
            try testing.expect(s.pin_only);
            try testing.expectEqual(ngalloc.Loc.none, s.home);
            saw_pin = true;
        } else if (s.slot == 2) {
            try testing.expectEqual(ngart.Kind.none, s.kind);
            try testing.expectEqual(ngalloc.Loc.none, s.home);
            saw_dead = true;
        }
    }
    try testing.expect(saw_pin);
    try testing.expect(saw_dead);
    try testing.expectEqual(ngalloc.Loc.none, alloc.loc[2]);
    try testing.expectEqual(ngalloc.Loc.none, alloc.loc[4]);
    try testing.expect(!ngalloc.locEql(.none, .none));
    try testing.expect(!ngalloc.locEql(.none, .{ .spill = 0 }));

    var arena = McodeArena.init(gpa);
    defer arena.deinit();
    var ct = compileInto(gpa, &arena, &t, 0, null, null) orelse return error.NativeBailedUnexpectedly;
    defer ct.deinit();
}

test "nativegen: one-shot lane_in_body still emits prologue NOT_GRID check" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;

    var code = [_]bytecode.Instr{.{ .op = .ret }};
    var proto = bytecode.Proto{ .code = &code, .num_registers = 3 };
    // One-shot (`FUNC_HEAD_PC`), `!inline_effects` trace with a default
    // `guard_table` (`aux = 0` -> `s.not_grid = true`) and a later `guard_lane`
    // (`s.lane = .i64`, `s.lane_in_body = true`). A body guard (`guard_true` #6)
    // precedes `guard_lane` #7: when entered with a grid table and `r1 = 99`,
    // the prologue MUST reject the grid table (`.prologue_fail`) before the
    // body runs and reaches `guard_true` #6 (`.normal`).
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: t (table)
        .{ .op = .slot_load, .aux = 1 }, // 1: x (int)
        .{ .op = .guard_table, .a = 0, .aux = 0 }, // 2: not_grid = true
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .konst, .aux = 0 }, // 4: 10
        .{ .op = .lt, .a = 1, .b = 4 }, // 5: x < 10
        .{ .op = .guard_true, .a = 5 }, // 6: body guard before guard_lane
        .{ .op = .guard_lane, .a = 0, .aux = @intFromEnum(arr.Lane.i64) }, // 7: lane_in_body
        .{ .op = .konst, .aux = 1 }, // 8: 1
        .{ .op = .aref, .a = 0, .b = 8, .aux = @intFromEnum(arr.Lane.i64) }, // 9
        .{ .op = .guard_bounds, .a = 9 }, // 10
        .{ .op = .guard_present, .a = 9 }, // 11
        .{ .op = .aload, .a = 9, .aux = @intFromEnum(arr.Lane.i64), .ty = .int }, // 12
        .{ .op = .phi, .b = 12, .aux = 2 }, // 13
        .{ .op = .terminal, .a = 0, .aux = 0 }, // 14
    };
    var consts_arr = [_]Value{ Value.int(10), Value.int(1) };
    var t = Trace{
        .anchor = .{ .proto = &proto, .pc = trace.FUNC_HEAD_PC, .proto_id = proto.id },
        .instrs = &instrs,
        .consts = &consts_arr,
        .entry_slots = &.{},
        .entry_guards = &.{},
    };

    // Confirm analyze places the table slot into the Bug 8 regime
    // (`s.not_grid and !s.no_grid and s.lane >= 0 and s.lane != GRID_LANE and s.lane_in_body`).
    const kinds = try gpa.alloc(@import("nativegen_artifact.zig").Kind, instrs.len);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, instrs.len);
    defer gpa.free(slot_of);
    try testing.expect(nativegen.proveKinds(gpa, &t, kinds, slot_of));
    var al = nativegen.analyze(gpa, &t, kinds, slot_of) orelse return error.AnalyzeBailed;
    defer al.deinit(gpa);
    const s0 = al.slots[@intCast(al.slot_id_of_ref[0])];
    try testing.expect(s0.not_grid);
    try testing.expect(!s0.no_grid);
    try testing.expectEqual(@as(i32, @intFromEnum(arr.Lane.i64)), s0.lane);
    try testing.expect(s0.lane_in_body);

    var arena = McodeArena.init(gpa);
    defer arena.deinit();
    var ct = compileInto(gpa, &arena, &t, 0, null, null) orelse return error.NativeBailedUnexpectedly;
    defer ct.deinit();

    const tbl = try table.Table.create(gpa);
    defer tbl.destroy(gpa);
    tbl.array = try arr.ArrayPart.initGrid(gpa, 2, 4, .f64);

    var regs = [_]Value{ Value.heap(&tbl.header), Value.int(99), Value.nil() };
    const res = try util.runNative(ct, &regs);
    // Without `or s.lane_in_body` in nativegen.zig's prologue NOT_GRID gate,
    // execution skips the grid check and fails at body `guard_true` #6 with `.normal`.
    try testing.expectEqual(@TypeOf(res.exit_reason).prologue_fail, res.exit_reason);

    // Control: a non-grid table passes the prologue NOT_GRID check and exits
    // at body `guard_true` #6 (`.normal`), proving the prologue check specifically
    // rejected the `.grid` lane.
    const plain = try table.Table.create(gpa);
    defer plain.destroy(gpa);
    try plain.set(gpa, Value.int(1), Value.int(42));
    var plain_regs = [_]Value{ Value.heap(&plain.header), Value.int(99), Value.nil() };
    const plain_res = try util.runNative(ct, &plain_regs);
    try testing.expectEqual(@TypeOf(plain_res.exit_reason).normal, plain_res.exit_reason);
    try testing.expectEqual(@as(u32, 6), plain_res.exit_instr);
}
