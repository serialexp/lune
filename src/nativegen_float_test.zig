//! Tests for `nativegen.zig` — float.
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

const is_x64_linux = nativegen.is_x64_linux;

const util = @import("nativegen_testutil.zig");
const expectBail = util.expectBail;
const expectMatch = util.expectMatch;

// --- Phase D / F1: float add/sub/mul native path -----------------------------

test "nativegen(F1): float-accumulate loop matches the strict-FP oracle (pool const + addsd + XMM carry + float flush)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // int-controlled loop, float body: while (i < limit) { acc += 0.1; i += 1 }
    // r0=i (int), r1=limit (int), r2=acc (float). The loop condition stays int
    // (float compares are F2), so the only float work is the carried accumulator.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4: i < limit
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc (float)
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 0.1 (float)
        .{ .op = .add, .a = 6, .b = 8, .ty = .float }, // 9: acc + 0.1 → float
        .{ .op = .konst, .aux = 1 }, // 10: 1 (int)
        .{ .op = .add, .a = 0, .b = 10 }, // 11: i + 1 (int)
        .{ .op = .phi, .b = 9, .aux = 2 },
        .{ .op = .phi, .b = 11, .aux = 0 },
        .{ .op = .loop }, // 12
    };
    var consts = [_]Value{ Value.float(0.1), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // 0.1 is not exactly representable: native must accumulate it bit-identically to
    // the oracle's strict-FP addsd (the classic 0.1-drift). 10 iterations.
    try expectMatch(&t, &.{ Value.int(0), Value.int(10), Value.float(0.0) });
    // 0 iterations: acc stays exactly 0.0, flushed as a float (tag must be 3).
    try expectMatch(&t, &.{ Value.int(7), Value.int(3), Value.float(0.0) });
}

test "nativegen(F1): mixed int+float add promotes the int operand via cvtsi2sd" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // while (i < limit) { acc += i; i += 1 }  — acc is float, i is int → the float
    // add reads an int operand, which must be cvtsi2sd-promoted at the use site.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc (float)
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .add, .a = 6, .b = 0, .ty = .float }, // 8: acc + i (int promoted)
        .{ .op = .konst, .aux = 0 }, // 9: 1
        .{ .op = .add, .a = 0, .b = 9 }, // 10: i + 1
        .{ .op = .phi, .b = 8, .aux = 2 },
        .{ .op = .phi, .b = 10, .aux = 0 },
        .{ .op = .loop }, // 11
    };
    var consts = [_]Value{Value.int(1)};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // i=1..4 → acc = 1+2+3+4 = 10.0 (exact). cvtsi2sd round-to-nearest matches @floatFromInt.
    try expectMatch(&t, &.{ Value.int(1), Value.int(5), Value.float(0.0) });
    // A larger run whose partial sums are non-exact once divided would also match,
    // but addition of small ints stays exact; verify a longer carry too.
    try expectMatch(&t, &.{ Value.int(1), Value.int(20), Value.float(100.0) });
}

test "nativegen(F1): float sub and mul preserve operand order, bit-exact" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // while (i < limit) { acc = acc * 1.5; acc = acc - 0.25; i += 1 }
    // Exercises mulsd then subsd (order matters: acc-0.25, not 0.25-acc).
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc (float)
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 1.5
        .{ .op = .mul, .a = 6, .b = 8, .ty = .float }, // 9: acc * 1.5
        .{ .op = .konst, .aux = 1 }, // 10: 0.25
        .{ .op = .sub, .a = 9, .b = 10, .ty = .float }, // 11: (acc*1.5) - 0.25
        .{ .op = .konst, .aux = 2 }, // 12: 1 (int)
        .{ .op = .add, .a = 0, .b = 12 }, // 13: i + 1
        .{ .op = .phi, .b = 11, .aux = 2 },
        .{ .op = .phi, .b = 13, .aux = 0 },
        .{ .op = .loop }, // 14
    };
    var consts = [_]Value{ Value.float(1.5), Value.float(0.25), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectMatch(&t, &.{ Value.int(0), Value.int(6), Value.float(1.0) });
    try expectMatch(&t, &.{ Value.int(0), Value.int(3), Value.float(-2.0) });
}

test "nativegen(F1): a carried slot loaded float but stored int bails (lk != sk)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // Slot 2 is loaded via guard_float (.float) but its exit_store references an int
    // value — the load/store classes disagree, so analyze must bail (RV-3) and the
    // whole trace falls back to tier-1a rather than miscompiling the home class.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: loaded as float...
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 1 (int)
        .{ .op = .add, .a = 0, .b = 8 }, // 9: i + 1 (int)
        .{ .op = .phi, .b = 9, .aux = 0 },
        .{ .op = .phi, .b = 9, .aux = 2 },
        .{ .op = .loop }, // 10
    };
    var consts = [_]Value{Value.int(1)};
    // slot 2 carried: load=float(ref6), store=int(ref9) → mismatch.
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectBail(&t);
}

test "nativegen(F1): a malformed int+int add stamped ty=.float bails (no float/int divergence)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // [review] Defensive: a hand-built/deserialized trace whose add has BOTH operands
    // int but ty=.float must NOT lower as a float op — the oracle (arith.zig) computes
    // int-wrap + TAG_INT, so a float lowering would diverge on side-exit. proveKinds
    // bails to tier-1a (it never trusts ins.ty alone). The recorder never emits this.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .konst, .aux = 0 }, // 6: 1 (int)
        .{ .op = .add, .a = 0, .b = 6, .ty = .float }, // 7: int+int but LIES ty=.float
        .{ .op = .phi, .b = 7, .aux = 0 },
        .{ .op = .loop }, // 8
    };
    var consts = [_]Value{Value.int(1)};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectBail(&t);
}

// --- float operand reuse (win 1) and in-place carried updates (win 2) ---------

test "nativegen float win2: carried float updates go in place exactly when the home is a usable operand" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // One update per op and operand side; the loop guard comes first (cond 1 holds).
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5  ← last body guard
        .{ .op = .slot_load, .aux = 2 }, // 6: a
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 0.5
        .{ .op = .add, .a = 6, .b = 8, .ty = .float }, // 9: a + 0.5
        .{ .op = .slot_load, .aux = 3 }, // 10: b
        .{ .op = .guard_float, .a = 10 }, // 11
        .{ .op = .sub, .a = 10, .b = 8, .ty = .float }, // 12: b - 0.5
        .{ .op = .slot_load, .aux = 4 }, // 13: c
        .{ .op = .guard_float, .a = 13 }, // 14
        .{ .op = .konst, .aux = 1 }, // 15: 1.5
        .{ .op = .mul, .a = 13, .b = 15, .ty = .float }, // 16: c * 1.5
        .{ .op = .slot_load, .aux = 5 }, // 17: d
        .{ .op = .guard_float, .a = 17 }, // 18
        .{ .op = .div, .a = 17, .b = 15, .ty = .float }, // 19: d / 1.5
        .{ .op = .slot_load, .aux = 6 }, // 20: e
        .{ .op = .guard_float, .a = 20 }, // 21
        .{ .op = .add, .a = 8, .b = 20, .ty = .float }, // 22: 0.5 + e (home on the right, commutative)
        .{ .op = .slot_load, .aux = 7 }, // 23: f
        .{ .op = .guard_float, .a = 23 }, // 24
        .{ .op = .sub, .a = 8, .b = 23, .ty = .float }, // 25: 0.5 - f (home on the right, not commutative)
        .{ .op = .konst, .aux = 2 }, // 26: 1
        .{ .op = .add, .a = 0, .b = 26 }, // 27: i + 1
        .{ .op = .phi, .b = 9, .aux = 2 },
        .{ .op = .phi, .b = 12, .aux = 3 },
        .{ .op = .phi, .b = 16, .aux = 4 },
        .{ .op = .phi, .b = 19, .aux = 5 },
        .{ .op = .phi, .b = 22, .aux = 6 },
        .{ .op = .phi, .b = 25, .aux = 7 },
        .{ .op = .phi, .b = 27, .aux = 0 },
        .{ .op = .loop },
    };
    var consts = [_]Value{ Value.float(0.5), Value.float(1.5), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try testing.expect(try util.slotCoalesced(&t, 2));
    try testing.expect(try util.slotCoalesced(&t, 3));
    try testing.expect(try util.slotCoalesced(&t, 4));
    try testing.expect(try util.slotCoalesced(&t, 5));
    try testing.expect(try util.slotCoalesced(&t, 6));
    try testing.expect(!(try util.slotCoalesced(&t, 7)));
    const start = [_]Value{ Value.int(0), Value.int(5), Value.float(1.0), Value.float(1.0), Value.float(1.0), Value.float(1.0), Value.float(1.0), Value.float(0.1) };
    try expectMatch(&t, &start);
    var none = start;
    none[0] = Value.int(9); // no iteration: every home flushes its entry value
    try expectMatch(&t, &none);
}

test "nativegen float win2: an exit after the float update keeps it out of place (cond 1)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // acc * 1.5 precedes the loop test's guard_true, as in a while loop whose test
    // sits at the bottom: the guard's exit must still see the old acc in its home.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .slot_load, .aux = 2 }, // 4: acc
        .{ .op = .guard_float, .a = 4 }, // 5
        .{ .op = .konst, .aux = 0 }, // 6: 1.5
        .{ .op = .mul, .a = 4, .b = 6, .ty = .float }, // 7: acc * 1.5
        .{ .op = .konst, .aux = 1 }, // 8: 1
        .{ .op = .add, .a = 0, .b = 8 }, // 9: i + 1
        .{ .op = .lt, .a = 9, .b = 1 }, // 10
        .{ .op = .guard_true, .a = 10 }, // 11  ← after both updates
        .{ .op = .phi, .b = 7, .aux = 2 },
        .{ .op = .phi, .b = 9, .aux = 0 },
        .{ .op = .loop },
    };
    var consts = [_]Value{ Value.float(1.5), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try testing.expect(!(try util.slotCoalesced(&t, 2)));
    try expectMatch(&t, &.{ Value.int(0), Value.int(4), Value.float(2.0) });
}

test "nativegen float win1: a dying operand's XMM carries the chain; a home or a right sub operand does not" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // acc = ((acc * 1.5) + 0.25) / 2.0 ; w = 0.25 - (acc * 0.5)
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i
        .{ .op = .slot_load, .aux = 1 }, // 1: limit
        .{ .op = .guard_int, .a = 0 }, // 2
        .{ .op = .guard_int, .a = 1 }, // 3
        .{ .op = .lt, .a = 0, .b = 1 }, // 4
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .slot_load, .aux = 2 }, // 6: acc
        .{ .op = .guard_float, .a = 6 }, // 7
        .{ .op = .konst, .aux = 0 }, // 8: 1.5
        .{ .op = .mul, .a = 6, .b = 8, .ty = .float }, // 9: t = acc * 1.5 (acc is a home: fresh XMM)
        .{ .op = .konst, .aux = 1 }, // 10: 0.25
        .{ .op = .add, .a = 9, .b = 10, .ty = .float }, // 11: u = t + 0.25 (t dies: reuse)
        .{ .op = .konst, .aux = 2 }, // 12: 2.0
        .{ .op = .div, .a = 11, .b = 12, .ty = .float }, // 13: v = u / 2.0 (u dies: reuse)
        .{ .op = .konst, .aux = 3 }, // 14: 0.5
        .{ .op = .mul, .a = 6, .b = 14, .ty = .float }, // 15: s = acc * 0.5
        .{ .op = .sub, .a = 10, .b = 15, .ty = .float }, // 16: w = 0.25 - s (s on the right: no reuse)
        .{ .op = .konst, .aux = 4 }, // 17: 1
        .{ .op = .add, .a = 0, .b = 17 }, // 18: i + 1
        .{ .op = .phi, .b = 13, .aux = 2 },
        .{ .op = .phi, .b = 16, .aux = 3 },
        .{ .op = .phi, .b = 18, .aux = 0 },
        .{ .op = .loop },
    };
    var consts = [_]Value{ Value.float(1.5), Value.float(0.25), Value.float(2.0), Value.float(0.5), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    const gpa = testing.allocator;
    const kinds = try gpa.alloc(Kind, t.instrs.len);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, t.instrs.len);
    defer gpa.free(slot_of);
    try testing.expect(nativegen.proveKinds(gpa, &t, kinds, slot_of));
    var al = nativegen.analyze(gpa, &t, kinds, slot_of) orelse return error.AnalyzeBailed;
    defer al.deinit(gpa);
    try testing.expect(al.loc[6] == .xmm and al.loc[9] == .xmm);
    try testing.expect(al.loc[9].xmm != al.loc[6].xmm);
    try testing.expectEqual(al.loc[9].xmm, al.loc[11].xmm);
    try testing.expectEqual(al.loc[11].xmm, al.loc[13].xmm);
    try testing.expect(al.loc[15] == .xmm and al.loc[16] == .xmm);
    try testing.expect(al.loc[15].xmm != al.loc[16].xmm);
    try expectMatch(&t, &.{ Value.int(0), Value.int(3), Value.float(1.0), Value.float(0.0) });
}

// --- Phase D / F2: float comparisons (ucomisd + NaN-aware combine) ------------

/// Run a single float comparison `x <op> y` through both tiers and assert the boolean
/// result matches bit-for-bit. The trace: an int counter drives exactly one iteration;
/// the body loads two float slots (x, y), computes `x <op> y` into a write-only bool
/// slot, then bumps the counter. expectMatch compares regs[], so the committed bool
/// (slot 3) is checked against the arith.zig oracle — including its NaN semantics.
fn expectFloatCmp(op: trace.IrOp, x: f64, y: f64) !void {
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i (int counter)
        .{ .op = .guard_int, .a = 0 }, // 1
        .{ .op = .konst, .aux = 0 }, // 2: 1 (int limit)
        .{ .op = .lt, .a = 0, .b = 2 }, // 3: i < 1 (int compare — loop control)
        .{ .op = .guard_true, .a = 3 }, // 4
        .{ .op = .slot_load, .aux = 1 }, // 5: x (float)
        .{ .op = .guard_float, .a = 5 }, // 6
        .{ .op = .slot_load, .aux = 2 }, // 7: y (float)
        .{ .op = .guard_float, .a = 7 }, // 8
        .{ .op = op, .a = 5, .b = 7 }, // 9: x <op> y → bool (the float compare)
        .{ .op = .konst, .aux = 1 }, // 10: 1
        .{ .op = .add, .a = 0, .b = 10 }, // 11: i + 1
        .{ .op = .phi, .b = 9, .aux = 3 },
        .{ .op = .phi, .b = 11, .aux = 0 },
        .{ .op = .loop }, // 12
    };
    var consts = [_]Value{ Value.int(1), Value.int(1) };
    // slot 3 = the bool result (write-only); slot 0 = the counter (carried).
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectMatch(&t, &.{ Value.int(0), Value.float(x), Value.float(y), Value.nil() });
}

test "nativegen(F2): float lt/le/eq/ne match the oracle on finite, equal, and ±inf operands" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const inf = std.math.inf(f64);
    const cases = [_]struct { x: f64, y: f64 }{
        .{ .x = 1.5, .y = 2.5 }, // x < y
        .{ .x = 2.5, .y = 1.5 }, // x > y
        .{ .x = 3.0, .y = 3.0 }, // x == y
        .{ .x = -0.0, .y = 0.0 }, // signed zeros compare equal
        .{ .x = inf, .y = 1.0 }, // +inf > finite
        .{ .x = -inf, .y = inf }, // -inf < +inf
        .{ .x = inf, .y = inf }, // +inf == +inf
    };
    for (cases) |c| {
        try expectFloatCmp(.lt, c.x, c.y);
        try expectFloatCmp(.le, c.x, c.y);
        try expectFloatCmp(.eq, c.x, c.y);
        try expectFloatCmp(.ne, c.x, c.y);
    }
}

test "nativegen(F2): NaN in either operand → lt/le/eq false, ne true (ucomisd unordered)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const others = [_]f64{ 0.0, 1.5, -1.5, inf, -inf, nan };
    for (others) |o| {
        // NaN on the left.
        try expectFloatCmp(.lt, nan, o);
        try expectFloatCmp(.le, nan, o);
        try expectFloatCmp(.eq, nan, o);
        try expectFloatCmp(.ne, nan, o);
        // NaN on the right.
        try expectFloatCmp(.lt, o, nan);
        try expectFloatCmp(.le, o, nan);
        try expectFloatCmp(.eq, o, nan);
        try expectFloatCmp(.ne, o, nan);
    }
}

test "nativegen(F2): a float-controlled while loop compiles (ucomisd drives guard_true)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // while (x < limit) { x = x + 1.5 }  — the loop condition is a FLOAT compare whose
    // bool feeds guard_true; x is a carried float. Exercises the compare in the hot
    // position (not just a stored result).
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: x (float)
        .{ .op = .guard_float, .a = 0 }, // 1
        .{ .op = .slot_load, .aux = 1 }, // 2: limit (float)
        .{ .op = .guard_float, .a = 2 }, // 3
        .{ .op = .lt, .a = 0, .b = 2 }, // 4: x < limit (FLOAT compare)
        .{ .op = .guard_true, .a = 4 }, // 5
        .{ .op = .konst, .aux = 0 }, // 6: 1.5
        .{ .op = .add, .a = 0, .b = 6, .ty = .float }, // 7: x + 1.5
        .{ .op = .phi, .b = 7, .aux = 0 },
        .{ .op = .loop }, // 8
    };
    var consts = [_]Value{Value.float(1.5)};
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    // x: 0.0, 1.5, 3.0, 4.5 (<5), then 6.0 (>=5) → 4 commits.
    try expectMatch(&t, &.{ Value.float(0.0), Value.float(5.0) });
    // Already past the limit → 0 commits, x flushed unchanged as a float.
    try expectMatch(&t, &.{ Value.float(9.0), Value.float(5.0) });
}

test "nativegen(F2): a mixed int/float compare bails (oracle compares exactly, not via cvtsi2sd)" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    // x is float, y is int → value.compareNumeric uses an EXACT int-vs-float compare,
    // which a cvtsi2sd-then-ucomisd lowering cannot reproduce for large ints. proveKinds
    // must bail the whole trace to tier-1a rather than risk a divergence.
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: i (counter)
        .{ .op = .guard_int, .a = 0 }, // 1
        .{ .op = .konst, .aux = 0 }, // 2: 1
        .{ .op = .lt, .a = 0, .b = 2 }, // 3: i < 1
        .{ .op = .guard_true, .a = 3 }, // 4
        .{ .op = .slot_load, .aux = 1 }, // 5: x (float)
        .{ .op = .guard_float, .a = 5 }, // 6
        .{ .op = .slot_load, .aux = 2 }, // 7: y (int)
        .{ .op = .guard_int, .a = 7 }, // 8
        .{ .op = .lt, .a = 5, .b = 7 }, // 9: float < int — MIXED → bail
        .{ .op = .konst, .aux = 1 }, // 10: 1
        .{ .op = .add, .a = 0, .b = 10 }, // 11
        .{ .op = .phi, .b = 9, .aux = 3 },
        .{ .op = .phi, .b = 11, .aux = 0 },
        .{ .op = .loop }, // 12
    };
    var consts = [_]Value{ Value.int(1), Value.int(1) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectBail(&t);
}

test "nativegen(F2): mixed float vs exact-in-f64 int constant lowers identically to oracle" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const max_exact: i64 = @as(i64, 1) << 53;
    const ops = [_]trace.IrOp{ .lt, .le, .eq, .ne };
    const ks = [_]i64{ 0, -1, 42, max_exact, -max_exact };
    const xs = [_]f64{
        0.0,
        -0.0,
        -1.0,
        -1.5,
        42.0,
        41.5,
        42.5,
        @as(f64, @floatFromInt(max_exact)),
        @as(f64, @floatFromInt(max_exact)) - 1.0,
        @as(f64, @floatFromInt(max_exact)) + 2.0,
        -@as(f64, @floatFromInt(max_exact)),
        std.math.inf(f64),
        -std.math.inf(f64),
        std.math.nan(f64),
    };
    for (ops) |op| {
        for (ks) |k| {
            // float <op> konst_int (materialized)
            var instrs_lr = [_]I{
                .{ .op = .slot_load, .aux = 0 }, // 0: i
                .{ .op = .guard_int, .a = 0 }, // 1
                .{ .op = .konst, .aux = 0 }, // 2: 1
                .{ .op = .lt, .a = 0, .b = 2 }, // 3: i < 1
                .{ .op = .guard_true, .a = 3 }, // 4
                .{ .op = .slot_load, .aux = 1 }, // 5: x (float)
                .{ .op = .guard_float, .a = 5 }, // 6
                .{ .op = .konst, .aux = 1 }, // 7: k (exact int)
                .{ .op = op, .a = 5, .b = 7 }, // 8: x <op> k
                .{ .op = .add, .a = 0, .b = 2 }, // 9
                .{ .op = .phi, .b = 8, .aux = 2 }, // 10: result bool
                .{ .op = .phi, .b = 9, .aux = 0 }, // 11
                .{ .op = .loop }, // 12
            };
            // konst_int <op> float (materialized)
            var instrs_rl = instrs_lr;
            instrs_rl[8] = .{ .op = op, .a = 7, .b = 5 };
            var consts = [_]Value{ Value.int(1), Value.int(k) };
            var es = [_]u16{};
            const t_lr = Trace{ .anchor = undefined, .instrs = &instrs_lr, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
            const t_rl = Trace{ .anchor = undefined, .instrs = &instrs_rl, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
            for (xs) |x| {
                try expectMatch(&t_lr, &.{ Value.int(0), Value.float(x), Value.boolean(false) });
                try expectMatch(&t_rl, &.{ Value.int(0), Value.float(x), Value.boolean(false) });
            }
        }
    }
    // Flags-fused float < 0 and 0 <= float (guards directly on ucomisd flags)
    var instrs_flags = [_]I{
        .{ .op = .slot_load, .aux = 0 }, // 0: x (float)
        .{ .op = .guard_float, .a = 0 }, // 1
        .{ .op = .konst, .aux = 0 }, // 2: int 0
        .{ .op = .lt, .a = 2, .b = 0 }, // 3: 0 < x (flags)
        .{ .op = .guard_true, .a = 3 }, // 4
        .{ .op = .konst, .aux = 1 }, // 5: 1.0
        .{ .op = .sub, .a = 0, .b = 5, .ty = .float }, // 6
        .{ .op = .phi, .b = 6, .aux = 0 }, // 7
        .{ .op = .loop }, // 8
    };
    var consts_f = [_]Value{ Value.int(0), Value.float(1.0) };
    var es_f = [_]u16{};
    const tf = Trace{ .anchor = undefined, .instrs = &instrs_flags, .consts = &consts_f, .entry_slots = &es_f, .entry_guards = &.{} };
    try expectMatch(&tf, &.{Value.float(5.5)});
    try expectMatch(&tf, &.{Value.float(-0.0)});
    try expectMatch(&tf, &.{Value.float(std.math.nan(f64))});
}

test "nativegen(F2): mixed float vs inexact (> 2^53) int constant still bails" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const inexact: i64 = (@as(i64, 1) << 53) + 1;
    var instrs = [_]I{
        .{ .op = .slot_load, .aux = 0 },
        .{ .op = .guard_int, .a = 0 },
        .{ .op = .konst, .aux = 0 },
        .{ .op = .lt, .a = 0, .b = 2 },
        .{ .op = .guard_true, .a = 3 },
        .{ .op = .slot_load, .aux = 1 },
        .{ .op = .guard_float, .a = 5 },
        .{ .op = .konst, .aux = 1 },
        .{ .op = .lt, .a = 5, .b = 7 },
        .{ .op = .add, .a = 0, .b = 2 },
        .{ .op = .phi, .b = 8, .aux = 2 },
        .{ .op = .phi, .b = 9, .aux = 0 },
        .{ .op = .loop },
    };
    var consts = [_]Value{ Value.int(1), Value.int(inexact) };
    var es = [_]u16{};
    const t = Trace{ .anchor = undefined, .instrs = &instrs, .consts = &consts, .entry_slots = &es, .entry_guards = &.{} };
    try expectBail(&t);
}

// --- two-address float lowering (emitFloatBinOp / emitFloatCompare) -----------
//
// These run the emitter directly on chosen placements, because the allocator
// decides which of them a real trace reaches. The one that must not go wrong is
// `pb` living in `dst`'s own register: copying `pa` there first would clobber it.

const ngemit = @import("nativegen_emit.zig");
const Place = @import("nativegen_alloc.zig").Place;
const Kind = nativegen.Kind;

/// The cells the probe reads and writes, addressed off rdi.
const Probe = extern struct {
    xmm: [4]f64, // xmm2..xmm5 on entry
    int: i64, // r8 on entry
    cell: f64, // a memory operand, [rdi + 40]
    out: f64, // the float result
    out_int: i64, // a compare's bool
};
const probe_cell: Place = .{ .mem = .{ .base = .rdi, .disp = @offsetOf(Probe, "cell") } };

/// Assemble `xmm2..5 = p.xmm; r8 = p.int; body; ret`, run it on `p`.
fn runProbe(p: *Probe, body: anytype) !void {
    var a = x64.Assembler.init(testing.allocator);
    defer a.deinit();
    const xs = [_]Reg{ x64.xmm2, x64.xmm3, x64.xmm4, x64.xmm5 };
    for (xs, 0..) |x, k| try a.movsdRegMem(x, .rdi, @intCast(k * 8));
    try a.movRegMem(.r8, .rdi, @offsetOf(Probe, "int"));
    try a.subRegImm32(.rsp, 24);
    try body.emit(&a);
    try a.addRegImm32(.rsp, 24);
    try a.ret();
    try a.resolve();
    var page = try nativegen.mapExecutable(a.code.items);
    defer page.deinit();
    page.entry(fn (*Probe) callconv(.c) void)(p);
}

fn binOp(op: trace.IrOp, dst: Place, pa: Place, ka: Kind, pb: Place, kb: Kind, p: Probe) !f64 {
    var probe = p;
    try runProbe(&probe, struct {
        op: trace.IrOp,
        dst: Place,
        pa: Place,
        ka: Kind,
        pb: Place,
        kb: Kind,
        fn emit(s: @This(), a: *x64.Assembler) !void {
            try ngemit.emitFloatBinOp(a, s.op, s.dst, s.pa, s.ka, s.pb, s.kb);
            switch (s.dst) {
                .xmm => |x| try a.movsdMemReg(.rdi, @offsetOf(Probe, "out"), x),
                .mem => |m| {
                    try a.movsdRegMem(x64.xmm0, .rsp, m.disp);
                    try a.movsdMemReg(.rdi, @offsetOf(Probe, "out"), x64.xmm0);
                },
                else => unreachable,
            }
        }
    }{ .op = op, .dst = dst, .pa = pa, .ka = ka, .pb = pb, .kb = kb });
    return probe.out;
}

test "nativegen float binop: every operand placement computes pa <op> pb" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const p: Probe = .{ .xmm = .{ 10.0, 4.0, 0, 0 }, .int = 7, .cell = 0.5, .out = 0, .out_int = 0 };
    const x2: Place = .{ .xmm = x64.xmm2 };
    const x3: Place = .{ .xmm = x64.xmm3 };
    const x4: Place = .{ .xmm = x64.xmm4 };
    const r8: Place = .{ .reg = .r8 };
    // pb lives in dst, pa does not: non-commutative ops must not clobber pb.
    try testing.expectEqual(@as(f64, 6.0), try binOp(.sub, x3, x2, .float, x3, .float, p));
    try testing.expectEqual(@as(f64, 2.5), try binOp(.div, x3, x2, .float, x3, .float, p));
    try testing.expectEqual(@as(f64, 1.75), try binOp(.div, x3, r8, .int, x3, .float, p));
    // ... and commutative ones swap.
    try testing.expectEqual(@as(f64, 14.0), try binOp(.add, x3, x2, .float, x3, .float, p));
    try testing.expectEqual(@as(f64, 40.0), try binOp(.mul, x3, x2, .float, x3, .float, p));
    // pa lives in dst; x*x in place.
    try testing.expectEqual(@as(f64, 6.0), try binOp(.sub, x2, x2, .float, x3, .float, p));
    try testing.expectEqual(@as(f64, 100.0), try binOp(.mul, x2, x2, .float, x2, .float, p));
    // A memory pb is read in place; an int pa is promoted.
    try testing.expectEqual(@as(f64, 6.5), try binOp(.sub, x4, r8, .int, probe_cell, .float, p));
    try testing.expectEqual(@as(f64, 14.0), try binOp(.div, x4, r8, .int, probe_cell, .float, p));
    // An int pb (register and immediate), and a spilled dst.
    try testing.expectEqual(@as(f64, 3.0), try binOp(.sub, x4, x2, .float, r8, .int, p));
    try testing.expectEqual(@as(f64, 7.0), try binOp(.sub, .{ .mem = .frame(8) }, x2, .float, .{ .imm = 3 }, .int, p));
    try testing.expectEqual(@as(f64, 5.0), try binOp(.div, .{ .mem = .frame(0) }, x2, .float, .{ .imm = 2 }, .int, p));
}

/// A float konst's place: its bits, read from the constant pool.
fn fk(v: f64) Place {
    return .{ .fk = @bitCast(v) };
}

test "nativegen float binop: a pool konst operand on either side, in place or staged" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const p: Probe = .{ .xmm = .{ 10.0, 4.0, 0, 0 }, .int = 7, .cell = 0.5, .out = 0, .out_int = 0 };
    const x2: Place = .{ .xmm = x64.xmm2 };
    const x3: Place = .{ .xmm = x64.xmm3 };
    const x4: Place = .{ .xmm = x64.xmm4 };
    const r8: Place = .{ .reg = .r8 };
    // pb from the pool, read in place.
    try testing.expectEqual(@as(f64, 7.5), try binOp(.sub, x4, x2, .float, fk(2.5), .float, p));
    try testing.expectEqual(@as(f64, 9.75), try binOp(.sub, .{ .mem = .frame(8) }, x2, .float, fk(0.25), .float, p));
    // pa from the pool: a non-commutative op loads it, keeping the order.
    try testing.expectEqual(@as(f64, -9.0), try binOp(.sub, x4, fk(1.0), .float, x2, .float, p));
    try testing.expectEqual(@as(f64, -10.0), try binOp(.sub, x4, fk(0.0), .float, x2, .float, p)); // +0.0: xorps
    try testing.expectEqual(@as(f64, 5.0), try binOp(.div, x3, fk(20.0), .float, x3, .float, p)); // pb in dst
    // ... a commutative one swaps it to the right.
    try testing.expectEqual(@as(f64, 14.0), try binOp(.mul, x3, fk(2.0), .float, r8, .int, p));
    try testing.expectEqual(@as(f64, 6.0), try binOp(.add, x3, fk(2.0), .float, x3, .float, p)); // pb in dst
    try testing.expectEqual(@as(f64, 10.0), try binOp(.add, x4, fk(0.0), .float, x2, .float, p));
    // Both sides the same konst: one pool cell serves both.
    try testing.expectEqual(@as(f64, 9.0), try binOp(.mul, x4, fk(3.0), .float, fk(3.0), .float, p));
}

fn compare(op: trace.IrOp, pa: Place, ka: Kind, pb: Place, kb: Kind, p: Probe) !i64 {
    var probe = p;
    try runProbe(&probe, struct {
        op: trace.IrOp,
        pa: Place,
        ka: Kind,
        pb: Place,
        kb: Kind,
        fn emit(s: @This(), a: *x64.Assembler) !void {
            try ngemit.emitFloatCompare(a, s.op, .{ .reg = .rax }, s.ka, s.kb, s.pa, s.pb);
            try a.movMemReg(.rdi, @offsetOf(Probe, "out_int"), .rax);
        }
    }{ .op = op, .pa = pa, .ka = ka, .pb = pb, .kb = kb });
    return probe.out_int;
}

test "nativegen float compare: operands read in place keep their order and NaN rule" {
    if (comptime !is_x64_linux) return error.SkipZigTest;
    const nan = std.math.nan(f64);
    const p: Probe = .{ .xmm = .{ 10.0, 4.0, nan, 4.0 }, .int = 7, .cell = 0.5, .out = 0, .out_int = 0 };
    const x2: Place = .{ .xmm = x64.xmm2 };
    const x3: Place = .{ .xmm = x64.xmm3 };
    const x4: Place = .{ .xmm = x64.xmm4 };
    const x5: Place = .{ .xmm = x64.xmm5 };
    try testing.expectEqual(@as(i64, 1), try compare(.lt, probe_cell, .float, x2, .float, p)); // 0.5 < 10
    try testing.expectEqual(@as(i64, 0), try compare(.lt, x2, .float, probe_cell, .float, p)); // 10 < 0.5
    try testing.expectEqual(@as(i64, 1), try compare(.le, x3, .float, x5, .float, p)); // 4 <= 4
    try testing.expectEqual(@as(i64, 1), try compare(.lt, x3, .float, .{ .reg = .r8 }, .int, p)); // 4 < 7
    try testing.expectEqual(@as(i64, 0), try compare(.lt, .{ .imm = 7 }, .int, x3, .float, p)); // 7 < 4
    try testing.expectEqual(@as(i64, 1), try compare(.eq, x3, .float, x5, .float, p));
    try testing.expectEqual(@as(i64, 0), try compare(.eq, x4, .float, x4, .float, p)); // NaN == NaN
    try testing.expectEqual(@as(i64, 1), try compare(.ne, x4, .float, x2, .float, p));
    try testing.expectEqual(@as(i64, 0), try compare(.lt, x4, .float, x2, .float, p));
    try testing.expectEqual(@as(i64, 0), try compare(.le, x2, .float, x4, .float, p));
    // A pool konst on either side.
    try testing.expectEqual(@as(i64, 1), try compare(.lt, x2, .float, fk(11.0), .float, p)); // 10 < 11
    try testing.expectEqual(@as(i64, 0), try compare(.lt, fk(11.0), .float, x2, .float, p)); // 11 < 10
    try testing.expectEqual(@as(i64, 1), try compare(.le, fk(4.0), .float, x3, .float, p)); // 4 <= 4
    try testing.expectEqual(@as(i64, 0), try compare(.eq, x4, .float, fk(nan), .float, p)); // NaN == NaN
    try testing.expectEqual(@as(i64, 1), try compare(.ne, fk(nan), .float, x4, .float, p));
}
