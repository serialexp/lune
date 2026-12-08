//! Pure IR evaluation shared by execution and constant folding.
//! Depends on language semantics and IR vocabulary, never on execution or lifecycle.

const ir = @import("trace_ir.zig");
const arith = @import("arith.zig");
const fmath = @import("fmath.zig");
const Value = @import("value.zig").Value;

test "IR evaluator preserves wrapping, floor division, and error semantics" {
    const testing = @import("std").testing;
    try testing.expectEqual(@as(i64, -9223372036854775808), (try evalBinary(.add, Value.int(9223372036854775807), Value.int(1))).asInt());
    try testing.expectEqual(@as(i64, -3), (try evalBinary(.idiv, Value.int(-7), Value.int(3))).asInt());
    try testing.expectError(error.DivisionByZero, evalBinary(.idiv, Value.int(1), Value.int(0)));
    try testing.expectError(error.TypeError, evalUnary(.neg, Value.nil()));
    try testing.expectEqual(Value.boolean(true).payload.bits, (try evalUnary(.not, Value.nil())).payload.bits);
}

test "IR evaluator preserves mixed numeric tags and signed zero bits" {
    const testing = @import("std").testing;
    const mixed = try evalBinary(.add, Value.int(2), Value.float(0.5));
    try testing.expectEqual(Value.float(2.5).tag, mixed.tag);
    try testing.expectEqual(Value.float(2.5).payload.bits, mixed.payload.bits);
    const negative_zero = try evalUnary(.neg, Value.float(0.0));
    try testing.expectEqual(Value.float(-0.0).tag, negative_zero.tag);
    try testing.expectEqual(Value.float(-0.0).payload.bits, negative_zero.payload.bits);
    const exact = try evalBinary(.eq, Value.int(9007199254740993), Value.float(9007199254740992.0));
    try testing.expectEqual(Value.boolean(false).tag, exact.tag);
    try testing.expectEqual(Value.boolean(false).payload.bits, exact.payload.bits);
}

test "IR evaluator iabs/fabs/imin/imax/fmin/fmax preserve wrapping, signed zero, and NaN" {
    const std = @import("std");
    const testing = std.testing;
    const min_i = std.math.minInt(i64);
    try testing.expectEqual(@as(i64, 5), (try evalUnary(.iabs, Value.int(-5))).asInt());
    try testing.expectEqual(min_i, (try evalUnary(.iabs, Value.int(min_i))).asInt());
    const pos_zero = try evalUnary(.fabs, Value.float(-0.0));
    try testing.expectEqual(Value.float(0.0).payload.bits, pos_zero.payload.bits);
    try testing.expectEqual(@as(i64, -7), (try evalBinary(.imin, Value.int(3), Value.int(-7))).asInt());
    try testing.expectEqual(@as(i64, 9), (try evalBinary(.imax, Value.int(3), Value.int(9))).asInt());
    // Signed-zero ties and NaN keep `a` (the earlier argument), matching Lua pickExtremum.
    const mz = Value.float(-0.0);
    const pz = Value.float(0.0);
    try testing.expectEqual(pz.payload.bits, (try evalBinary(.fmin, pz, mz)).payload.bits);
    try testing.expectEqual(mz.payload.bits, (try evalBinary(.fmin, mz, pz)).payload.bits);
    try testing.expectEqual(pz.payload.bits, (try evalBinary(.fmax, pz, mz)).payload.bits);
    try testing.expectEqual(mz.payload.bits, (try evalBinary(.fmax, mz, pz)).payload.bits);
    const nan = Value.float(std.math.nan(f64));
    try testing.expectEqual(@as(f64, 2.5), (try evalBinary(.fmin, Value.float(2.5), nan)).asFloat());
    try testing.expect(std.math.isNan((try evalBinary(.fmin, nan, Value.float(2.5))).asFloat()));
}

/// Evaluate a binary IR op (arithmetic / bitwise / comparison) over two values,
/// using the *exact* `arith.zig` functions tier-0 uses. This is the single
/// evaluator shared by the executor and the trace optimizer's constant
/// folder (`tropt.zig`) — so a folded constant has byte-identical bits to what
/// the executor would compute at runtime, by construction. It is **total**: it
/// only ever returns `arith.Error` (`TypeError` / `DivisionByZero`), never traps
/// (arith.zig wraps integer ops and masks shift counts), so the folder can call
/// it on any constants and merely refuse to fold on error. `op` must be one of
/// the binary ops in the executor switch (else unreachable).
pub fn evalBinary(op: ir.IrOp, a: Value, b: Value) arith.Error!Value {
    return switch (op) {
        .add => arith.add(a, b),
        .sub => arith.sub(a, b),
        .mul => arith.mul(a, b),
        .div => arith.div(a, b),
        .idiv => arith.floorDiv(a, b),
        .mod => arith.mod(a, b),
        .pow => arith.pow(a, b),
        .band => arith.band(a, b),
        .bor => arith.bor(a, b),
        .bxor => arith.bxor(a, b),
        .shl => arith.shl(a, b),
        .shr => arith.shr(a, b),
        .sar => arith.sar(a, b),
        .eq => Value.boolean(arith.eq(a, b)),
        .ne => Value.boolean(!arith.eq(a, b)),
        .lt => Value.boolean(try arith.lt(a, b)),
        .le => Value.boolean(try arith.le(a, b)),
        .imin => if (a.isInt() and b.isInt()) Value.int(if (b.asInt() < a.asInt()) b.asInt() else a.asInt()) else error.TypeError,
        .imax => if (a.isInt() and b.isInt()) Value.int(if (b.asInt() > a.asInt()) b.asInt() else a.asInt()) else error.TypeError,
        .fmin => if (a.isFloat() and b.isFloat()) Value.float(if (b.asFloat() < a.asFloat()) b.asFloat() else a.asFloat()) else error.TypeError,
        .fmax => if (a.isFloat() and b.isFloat()) Value.float(if (b.asFloat() > a.asFloat()) b.asFloat() else a.asFloat()) else error.TypeError,
        .flogb => if (a.isNumber() and b.isNumber()) Value.float(fmath.logBaseRuntime(a.toFloat(), b.toFloat())) else error.TypeError,
        .fatan2 => if (a.isNumber() and b.isNumber()) Value.float(fmath.atan2Runtime(a.toFloat(), b.toFloat())) else error.TypeError,
        .rem => blk: {
            if (a.isInt() and b.isInt()) {
                const yi = b.asInt();
                if (yi == 0) break :blk error.DivisionByZero;
                if (yi == -1) break :blk Value.int(0);
                break :blk Value.int(@rem(a.asInt(), yi));
            }
            if (a.isNumber() and b.isNumber()) break :blk Value.float(fmath.remRuntime(a.toFloat(), b.toFloat()));
            break :blk error.TypeError;
        },
        .ult => if (a.isInt() and b.isInt()) Value.boolean(@as(u64, @bitCast(a.asInt())) < @as(u64, @bitCast(b.asInt()))) else error.TypeError,
        else => unreachable,
    };
}

/// Evaluate a unary IR op (`neg`/`not`/`bnot`). Shared by the executor and the
/// folder, same contract as `evalBinary`. `not` is defined over Lua truthiness
/// (no type guard, like tier-0). `op` must be a unary op (else unreachable).
pub fn evalUnary(op: ir.IrOp, a: Value) arith.Error!Value {
    return switch (op) {
        .neg => arith.neg(a),
        .not => Value.boolean(!a.isTruthy()),
        .bnot => arith.bnot(a),
        .iabs => if (a.isInt()) Value.int(if (a.asInt() < 0) 0 -% a.asInt() else a.asInt()) else error.TypeError,
        .fabs => if (a.isFloat()) Value.float(@abs(a.asFloat())) else error.TypeError,
        else => unreachable,
    };
}
