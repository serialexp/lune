//! Shared transcendental float kernels (doc 23 D4).
//!
//! ONE `noinline` routine per function, used by EVERY tier — tier-0's math
//! builtins (`stdlib/math.zig`), the tier-1a IR arms (`irinterp.zig`), and the
//! native body callout (`nativegen.zig` calls through the same function
//! pointer). Cross-tier bit-identity then holds **by construction**: there is
//! exactly one compiled body of `sin`, so no two inlinings of `@sin` can be
//! lowered differently (vectorized here, libm-called there) and silently
//! disagree in the last ulp. `callconv(.c)` because the native JIT calls it
//! through a raw pointer with SysV argument passing (xmm0 in, xmm0 out).
//!
//! Determinism note (doc 02): these are pure functions of their argument — no
//! errno, no global rounding-mode dependence beyond the default MXCSR mahina
//! never changes — so replay and 8-mode equivalence are safe by the same
//! argument as `fsqrt`'s.

const std = @import("std");

/// `^` / `math.pow` kernel — the single body all tiers execute (tier-0 and
/// the tier-1a fold/eval reach it through `arith.pow`; the native JIT calls
/// it directly as a two-arg body callout). `std.math.pow` is a pure software
/// implementation — deterministic, no libm — and `@setFloatMode(.strict)`
/// matches `arith.zig`'s pin.
pub noinline fn powRuntime(x: f64, y: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return std.math.pow(f64, x, y);
}

/// Float `%` kernel (doc 25 D2) — Lua 5.4's floored float modulo
/// (`luai_nummod`): the C `fmod` remainder, moved into the divisor's sign
/// when the two differ. The single body all tiers execute (tier-0 and
/// tier-1a reach it through `arith.mod`'s float path; the native JIT calls it
/// directly as a two-arg body callout). `x - floor(x/y) * y` is not the
/// same: it is NaN for an infinite `y` (`5 % math.huge` is `5.0`) and loses
/// the remainder of a large `x` (`1e300 % 7` is `1.0`). Total: `y == 0`
/// yields NaN through IEEE — no error, no side-exit. `@rem` is compiler-rt's
/// software `fmod`, exact and the same on every target.
pub noinline fn fmodRuntime(x: f64, y: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    var m = @rem(x, y);
    if (if (m > 0) y < 0 else (m < 0 and y > 0)) m += y;
    return m;
}

/// Float `//` kernel (doc 25 D2) — `floor(x / y)`, the single body all tiers
/// execute (through `arith.floorDiv`'s float path / the native callout).
/// Total: IEEE inf/NaN fall out identically everywhere.
pub noinline fn floordivRuntime(x: f64, y: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return @floor(x / y);
}

/// `math.sin` kernel — the single body all tiers execute.
pub noinline fn sinRuntime(x: f64) callconv(.c) f64 {
    return @sin(x);
}

/// `math.cos` kernel — the single body all tiers execute.
pub noinline fn cosRuntime(x: f64) callconv(.c) f64 {
    return @cos(x);
}

/// `math.exp` kernel — the single body all tiers execute.
pub noinline fn expRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return @exp(x);
}

/// `math.log(x)` (natural log) kernel — the single body all tiers execute.
pub noinline fn logRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return @log(x);
}

/// `math.log(x, base)` kernel — bases 2 and 10 use `@log2`/`@log10` for
/// accuracy (matching Lua 5.4), shared across all tiers.
pub noinline fn logBaseRuntime(x: f64, base: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    if (base == 2.0) return @log2(x);
    if (base == 10.0) return @log10(x);
    return @log(x) / @log(base);
}

/// `math.tan` kernel — the single body all tiers execute.
pub noinline fn tanRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return std.math.tan(x);
}

/// `math.asin` kernel — the single body all tiers execute.
pub noinline fn asinRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return std.math.asin(x);
}

/// `math.acos` kernel — the single body all tiers execute.
pub noinline fn acosRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return std.math.acos(x);
}

/// `math.atan(y, x)` kernel — the single body all tiers execute.
pub noinline fn atan2Runtime(y: f64, x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return std.math.atan2(y, x);
}

/// `math.fmod(x, y)` float kernel (C `fmod` / truncated remainder `@rem`),
/// shared across all tiers. Total: `y == 0` yields NaN.
pub noinline fn remRuntime(x: f64, y: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return @rem(x, y);
}

/// `math.modf(x)` integral part (`@trunc(x)`), shared across all tiers.
pub noinline fn truncRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return @trunc(x);
}

/// `math.modf(x)` fractional part (`0.0` for `±inf`, `x - @trunc(x)` otherwise),
/// shared across all tiers.
pub noinline fn modfFracRuntime(x: f64) callconv(.c) f64 {
    @setFloatMode(.strict);
    return if (std.math.isInf(x)) 0.0 else x - @trunc(x);
}

/// `math.floor` kernel (doc 35). Returns the floor as i64, or `minInt(i64)`
/// as a sentinel on NaN / inf / out-of-range (the caller side-exits on
/// that sentinel). All three tiers call this body, so bit-identity holds
/// by construction.
pub noinline fn floorRuntime(x: f64) callconv(.c) i64 {
    return floatToInt(@floor(x));
}

/// `math.ceil` kernel (doc 35). Same contract as `floorRuntime`.
pub noinline fn ceilRuntime(x: f64) callconv(.c) i64 {
    return floatToInt(@ceil(x));
}

/// Shared float→i64 conversion with out-of-range sentinel. Mirrors
/// `stdlib/math.zig:floatToIntValue` but returns a sentinel instead of
/// an error, so the native callout can branch on it.
pub const FLOOR_CEIL_SENTINEL: i64 = std.math.minInt(i64);

fn floatToInt(f: f64) i64 {
    const two_pow_63 = 9223372036854775808.0; // 2^63, exact in f64
    if (!std.math.isFinite(f) or f >= two_pow_63 or f < -two_pow_63) return FLOOR_CEIL_SENTINEL;
    return @intFromFloat(f);
}
