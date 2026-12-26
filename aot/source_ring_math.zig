//! Small polynomial domain for the ring source proof. Each operation checks the
//! interval of the source expression before applying algebraic identities.
const ast = @import("../src/ast.zig");
const bound = @import("source_eval.zig").int_bound;

pub const Error = error{ UnsupportedRing, UnsafeIntermediate };
pub const Axis = enum { constant, length, triangle, rounds, round, carry, index, element, moment, sum, weighted };
const axes = [_]Axis{ .constant, .length, .triangle, .rounds, .round, .carry, .index, .element, .moment, .sum, .weighted };

pub const Range = struct {
    lo: i64,
    hi: i64,

    pub fn checked(lo: i128, hi: i128) Error!Range {
        if (lo <= -bound or hi >= bound) return error.UnsafeIntermediate;
        return .{ .lo = @intCast(lo), .hi = @intCast(hi) };
    }

    pub fn binary(a: Range, op: ast.BinaryOp, b: Range) Error!Range {
        return switch (op) {
            .add => checked(@as(i128, a.lo) + b.lo, @as(i128, a.hi) + b.hi),
            .sub => checked(@as(i128, a.lo) - b.hi, @as(i128, a.hi) - b.lo),
            .mul => blk: {
                const ll = @as(i128, a.lo) * b.lo;
                const lh = @as(i128, a.lo) * b.hi;
                const hl = @as(i128, a.hi) * b.lo;
                const hh = @as(i128, a.hi) * b.hi;
                break :blk checked(@min(ll, lh, hl, hh), @max(ll, lh, hl, hh));
            },
            else => error.UnsupportedRing,
        };
    }
};

pub const Number = struct {
    terms: [axes.len]i64 = @splat(0),
    // A symbolic pre-step accumulator is only live during a scan proof.
    // Different accumulator identities may not depend on each other.
    prior: usize = 0,
    prior_coeff: i64 = 0,
    range: Range,

    pub fn get(self: Number, axis: Axis) i64 {
        return self.terms[@backingInt(axis)];
    }

    pub fn term(axis: Axis, range: Range) Number {
        var result = Number{ .range = range };
        result.terms[@backingInt(axis)] = 1;
        return result;
    }

    pub fn literal(n: i64) Error!Number {
        var result = Number{ .range = try Range.checked(n, n) };
        result.terms[@backingInt(Axis.constant)] = n;
        return result;
    }

    pub fn only(self: Number, comptime allowed: []const Axis) bool {
        if (self.prior_coeff != 0) return false;
        inline for (axes) |axis| {
            const permit = comptime blk: {
                for (allowed) |a| if (axis == a) break :blk true;
                break :blk false;
            };
            if (!permit and self.get(axis) != 0) return false;
        }
        return true;
    }

    pub fn is(self: Number, comptime axis: Axis) bool {
        return self.only(&.{axis}) and self.get(axis) == 1;
    }

    pub fn constant(self: Number) ?i64 {
        return if (self.only(&.{.constant})) self.get(.constant) else null;
    }

    fn coefficient(v: i128) Error!i64 {
        // Bound symbolic coefficients too, so all proof products fit i128.
        if (v <= -bound or v >= bound) return error.UnsafeIntermediate;
        return @intCast(v);
    }

    pub fn binary(a: Number, op: ast.BinaryOp, b: Number) Error!Number {
        const range = try a.range.binary(op, b.range);
        var result = Number{ .range = range };
        if (op == .add or op == .sub) {
            const sign: i128 = if (op == .add) 1 else -1;
            if (a.prior_coeff != 0 and b.prior_coeff != 0 and a.prior != b.prior)
                return error.UnsupportedRing;
            result.prior = if (a.prior_coeff != 0) a.prior else b.prior;
            result.prior_coeff = try coefficient(@as(i128, a.prior_coeff) + sign * b.prior_coeff);
            for (a.terms, b.terms, &result.terms) |x, y, *out| out.* = try coefficient(@as(i128, x) + sign * y);
            return result;
        }
        if (a.constant()) |k| return b.scale(k, range);
        if (b.constant()) |k| return a.scale(k, range);
        const linear = if (a.only(&.{ .constant, .index })) a else b;
        const value = if (a.only(&.{ .constant, .index })) b else a;
        if (!linear.only(&.{ .constant, .index }) or !value.only(&.{ .constant, .element }))
            return error.UnsupportedRing;
        const c = linear.get(.constant);
        const i = linear.get(.index);
        const d = value.get(.constant);
        const e = value.get(.element);
        try result.put(.constant, @as(i128, c) * d);
        try result.put(.index, @as(i128, i) * d);
        try result.put(.element, @as(i128, c) * e);
        try result.put(.moment, @as(i128, i) * e);
        return result;
    }

    fn scale(self: Number, k: i64, range: Range) Error!Number {
        var result = Number{ .range = range, .prior = self.prior };
        result.prior_coeff = try coefficient(@as(i128, self.prior_coeff) * k);
        for (self.terms, &result.terms) |x, *out| out.* = try coefficient(@as(i128, x) * k);
        return result;
    }

    fn put(self: *Number, axis: Axis, value: i128) Error!void {
        self.terms[@backingInt(axis)] = try coefficient(value);
    }

    pub fn integrate(initial: Number, delta: Number, range: Range) Error!Number {
        var result = initial;
        result.range = range;
        try result.put(.length, @as(i128, initial.get(.length)) + delta.get(.constant));
        try result.put(.triangle, @as(i128, initial.get(.triangle)) + delta.get(.index));
        try result.put(.sum, @as(i128, initial.get(.sum)) + delta.get(.element));
        try result.put(.weighted, @as(i128, initial.get(.weighted)) + delta.get(.moment));
        return result;
    }

    pub fn scanPrefix(self: Number, length_max: i64, element_max: i64) Error!Range {
        // Bound every prefix, including the empty one. The index visits
        // each position once, so its total is triangular, not length².
        const triangle = @divExact(length_max * (length_max + 1), 2);
        var range = Range{ .lo = 0, .hi = 0 };
        for ([_]Axis{ .constant, .index, .element, .moment }) |axis| {
            const k = self.get(axis);
            const max: i64 = switch (axis) {
                .constant => length_max,
                .index => triangle,
                .element => length_max * element_max,
                .moment => triangle * element_max,
                else => unreachable,
            };
            range = try range.binary(.add, try (Range{ .lo = k, .hi = k }).binary(.mul, .{ .lo = 0, .hi = max }));
        }
        return range;
    }
};
