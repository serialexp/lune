//! General x86-64-v3 arithmetic, exact reciprocal modulo, float, and comparison
//! helpers for Phase 2B call-closure-v1.
//! Zero benchmark-specific constants or range tricks (Rule Z-6).
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;

/// Emit `mul r64` (rdx:rax = rax * reg) using raw x86-64 encoding (`REX.W F7 /4`).
pub fn emitMulReg(a: *A, reg: x.Reg) !void {
    const r: u8 = @backingInt(reg);
    const rex: u8 = 0x48 | (r >> 3);
    const modrm: u8 = 0xe0 | (r & 7);
    try rt.raw(a, &.{ rex, 0xf7, modrm });
}

/// Emit `div r64` (unsigned rdx:rax / reg -> rax=quot, rdx=rem) (`REX.W F7 /6`).
pub fn emitDivReg(a: *A, reg: x.Reg) !void {
    const r: u8 = @backingInt(reg);
    const rex: u8 = 0x48 | (r >> 3);
    const modrm: u8 = 0xf0 | (r & 7);
    try rt.raw(a, &.{ rex, 0xf7, modrm });
}

/// Emit `bsr dst, src` (`REX.W 0F BD /r`) — bit scan reverse (index of highest set bit).
pub fn emitBsrRegReg(a: *A, dst: x.Reg, src: x.Reg) !void {
    const d: u8 = @backingInt(dst);
    const s: u8 = @backingInt(src);
    const rex: u8 = 0x48 | ((d >> 3) << 2) | (s >> 3);
    const modrm: u8 = 0xc0 | ((d & 7) << 3) | (s & 7);
    try rt.raw(a, &.{ rex, 0x0f, 0xbd, modrm });
}

/// Pure Zig reference of the Granlund-Montgomery exact 63-bit unsigned reciprocal
/// precomputation for any divisor `m >= 1` (`m < 2^63`).
/// Returns `{ shift, mult, is_pow2 }`:
/// - If `m` is a power of two (`(m & (m - 1)) == 0`): `u % m == u & (m - 1)` (stored in `mult = m - 1`).
/// - Otherwise: `s = bsr(m)` (`2^s < m < 2^(s+1)`), `mult = floor(2^(64 + s) / m)`.
///   For EVERY `0 <= u < 2^63`:
///     `q = mulhi_u64(u, mult) >> s`
///     `r = u - q * m`
///     `if (r >= m) r -= m`
///   is mathematically exact (`r == u % m`).
pub const Recip = struct {
    mult: u64,
    shift: u6,
    is_pow2: bool,
};

pub fn computeRecip(m: u64) Recip {
    std.debug.assert(m >= 1 and m < (@as(u64, 1) << 63));
    if ((m & (m - 1)) == 0) {
        return .{ .mult = m - 1, .shift = 0, .is_pow2 = true };
    }
    const s: u6 = @intCast(63 - @clz(m));
    const num: u128 = @as(u128, 1) << (@as(u7, 64) + s);
    const mult: u64 = @intCast(num / m);
    return .{ .mult = mult, .shift = s, .is_pow2 = false };
}

pub fn applyRecip(u: u64, m: u64, r: Recip) u64 {
    if (r.is_pow2) return u & r.mult;
    const prod: u128 = @as(u128, u) * @as(u128, r.mult);
    const q: u64 = @as(u64, @intCast(prod >> 64)) >> r.shift;
    var rem = u -% q *% m;
    if (rem >= m) rem -= m;
    return rem;
}

/// Emit loop-preheader reciprocal precomputation for divisor in `rdi` (`1 <= m < 2^63`),
/// storing `{ mult: u64, shift: u64, is_pow2: u64 }` at `[base + off .. +24]`.
/// Clobbers rax, rcx, rdx, rsi, rdi.
pub fn emitRecipPrecompute(a: *A, base: x.Reg, off: i32) !void {
    const pow2 = try a.label();
    const done = try a.label();
    // Check if (m & (m - 1)) == 0
    try a.movRegReg(.rax, .rdi);
    try a.subRegImm32(.rax, 1);
    try a.movRegReg(.rsi, .rax);
    try a.andRegReg(.rsi, .rdi);
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.e, pow2);

    // Non-power-of-two: s = bsr(m), rdx = 1 << s, rax = 0, div rdi -> mult in rax.
    try emitBsrRegReg(a, .rcx, .rdi);
    try a.movRegImm32(.rdx, 1);
    try a.shlRegCl(.rdx);
    try a.xorRegReg(.rax, .rax);
    try emitDivReg(a, .rdi);
    try a.movMemReg(base, off, .rax); // mult
    try a.movMemReg(base, off + 8, .rcx); // shift
    try a.movMemImm32(base, off + 16, 0); // is_pow2 = 0
    try a.jmp(done);

    a.bind(pow2);
    try a.movMemReg(base, off, .rax); // mask = m - 1
    try a.movMemImm32(base, off + 8, 0);
    try a.movMemImm32(base, off + 16, 1); // is_pow2 = 1

    a.bind(done);
}

/// Emit fast exact `rax = u % m` given `rax = u` (`0 <= u < 2^63`), `r10 = m`,
/// and precomputed `{ mult, shift, is_pow2 }` at `[base + off]`.
/// Clobbers ONLY rax, rcx, rdx, r11 (preserves all LoopRegCache GP regs).
pub fn emitFastUmod(a: *A, base: x.Reg, off: i32) !void {
    const pow2 = try a.label();
    const done = try a.label();
    try a.cmpQwordMemImm8(base, off + 16, 0);
    try a.jcc(.ne, pow2);

    try a.movRegReg(.r11, .rax); // save u
    try a.movRegMem(.rcx, base, off); // mult
    try emitMulReg(a, .rcx); // rdx = mulhi(u, mult)
    try a.movRegMem(.rcx, base, off + 8); // shift
    try a.shrRegCl(.rdx); // q = rdx >> shift
    try a.imulRegReg(.rdx, .r10); // q * m
    try a.movRegReg(.rax, .r11);
    try a.subRegReg(.rax, .rdx); // rem = u - q * m
    try a.movRegReg(.rdx, .rax);
    try a.subRegReg(.rdx, .r10); // rem - m
    try a.cmpRegReg(.rax, .r10);
    try a.cmovccRegReg(.ae, .rax, .rdx);
    try a.jmp(done);

    a.bind(pow2);
    try a.andRegMem(.rax, base, off); // u & (m - 1)
    a.bind(done);
}

/// Compute exact ceiling reciprocal `(mult, shift)` for non-power-of-two `k >= 3` such that
/// `floor(u / k) == (mulhi_u64(u, mult) >> shift)` with ZERO off-by-one for ALL `0 <= u <= 2^63`
/// (including `|minInt(i64)| = 2^63`).
/// Proof: let `s = floor(log2(k))` (so `2^s < k < 2^(s+1)`), `M = ceil(2^(64+s) / k) < 2^64`,
/// `e = M*k - 2^(64+s) <= k - 1 <= 2^(s+1) - 2`. For `u <= 2^63`, `u*e <= 2^(64+s) - 2^64 < 2^(64+s)`.
pub fn computeExactCeilRecip(k: u64) struct { mult: u64, shift: u6 } {
    std.debug.assert(k >= 3 and (k & (k - 1)) != 0);
    const shift: u6 = @intCast(63 - @clz(k));
    const num: u128 = (@as(u128, 1) << (@as(u7, 64) + shift)) + (k - 1);
    const mult: u64 = @intCast(num / k);
    return .{ .mult = mult, .shift = shift };
}

/// Emit branchless exact `rax = u % k` for compile-time positive non-power-of-two
/// constant `3 <= k <= maxInt(i32)` and proven non-negative `0 <= u <= 2^63`.
/// Clobbers ONLY rax, rcx, rdx, r11.
pub fn emitConstUmod(a: *A, k: i32) !void {
    const r = computeExactCeilRecip(@intCast(k));
    try a.movRegReg(.r11, .rax); // save u
    try a.movRegImm64(.rcx, @bitCast(r.mult));
    try emitMulReg(a, .rcx); // rdx = mulhi(u, mult)
    if (r.shift > 0) try a.shrRegImm8(.rdx, r.shift); // exact q
    try a.imulRegRegImm32(.rdx, .rdx, k); // q * k
    try a.movRegReg(.rax, .r11);
    try a.subRegReg(.rax, .rdx); // exact rem = u - q * k in [0, k - 1]
}

/// Emit branchless exact `rax = u // k` for compile-time positive non-power-of-two
/// constant `3 <= k <= maxInt(i32)` and proven non-negative `0 <= u <= 2^63`.
/// Clobbers ONLY rax, rcx, rdx.
pub fn emitConstUidiv(a: *A, k: i32) !void {
    const r = computeExactCeilRecip(@intCast(k));
    try a.movRegImm64(.rcx, @bitCast(r.mult));
    try emitMulReg(a, .rcx); // rdx = mulhi(u, mult)
    if (r.shift > 0) try a.shrRegImm8(.rdx, r.shift); // exact q
    try a.movRegReg(.rax, .rdx);
}

/// Emit branchless exact Lua floor-modulo `rax = x % k` for ANY signed `i64` `x`
/// (including negative numbers and `minInt(i64)`) and non-power-of-two `3 <= k <= maxInt(i32)`.
/// Clobbers ONLY rax, rcx, rdx, r10, r11 (ZERO `loop_gp_pool` registers!).
pub fn emitConstSmod(a: *A, k: i32) !void {
    const r = computeExactCeilRecip(@intCast(k));
    // r10 = original signed x; rax = u = |x| (exact in u64 even for minInt(i64) = 2^63!)
    try a.movRegReg(.r10, .rax);
    try a.movRegReg(.rcx, .rax);
    try a.negReg(.rcx);
    try a.cmpRegImm32(.rax, 0);
    try a.cmovccRegReg(.l, .rax, .rcx);
    try a.movRegReg(.r11, .rax); // save u
    try a.movRegImm64(.rcx, @bitCast(r.mult));
    try emitMulReg(a, .rcx); // rdx = mulhi(u, mult)
    if (r.shift > 0) try a.shrRegImm8(.rdx, r.shift); // exact q = floor(|x| / k)
    try a.imulRegRegImm32(.rdx, .rdx, k); // q * k
    try a.movRegReg(.rax, .r11);
    try a.subRegReg(.rax, .rdx); // exact rem = |x| % k in [0, k - 1]
    try a.movRegImm32(.rcx, @intCast(k));
    try a.subRegReg(.rcx, .rax); // rcx = k - rem
    try a.cmpRegImm32(.rax, 0);
    try a.cmovccRegReg(.e, .rcx, .rax); // if rem == 0, keep 0
    try a.cmpRegImm32(.r10, 0);
    try a.cmovccRegReg(.l, .rax, .rcx); // if x < 0, use (rem == 0 ? 0 : k - rem)
}

/// Emit branchless exact Lua floor-division `rax = x // k` for ANY signed `i64` `x`
/// (including negative numbers and `minInt(i64)`) and non-power-of-two `3 <= k <= maxInt(i32)`.
/// Clobbers ONLY rax, rcx, rdx, r10, r11 (ZERO `loop_gp_pool` registers!).
pub fn emitConstSidiv(a: *A, k: i32) !void {
    const r = computeExactCeilRecip(@intCast(k));
    try a.movRegReg(.r10, .rax);
    try a.movRegReg(.rcx, .rax);
    try a.negReg(.rcx);
    try a.cmpRegImm32(.rax, 0);
    try a.cmovccRegReg(.l, .rax, .rcx);
    try a.movRegReg(.r11, .rax); // save u
    try a.movRegImm64(.rcx, @bitCast(r.mult));
    try emitMulReg(a, .rcx); // rdx = mulhi(u, mult)
    if (r.shift > 0) try a.shrRegImm8(.rdx, r.shift); // exact q = floor(|x| / k)
    try a.imulRegRegImm32(.rcx, .rdx, k); // q * k
    try a.subRegReg(.r11, .rcx); // exact rem = |x| % k in [0, k - 1]
    try a.movRegReg(.rax, .rdx); // positive result = q
    try a.negReg(.rdx); // -q
    try a.movRegReg(.rcx, .rdx);
    try a.subRegImm32(.rcx, 1); // -q - 1
    try a.cmpRegImm32(.r11, 0);
    try a.cmovccRegReg(.ne, .rdx, .rcx); // if rem != 0, -q - 1 else -q
    try a.cmpRegImm32(.r10, 0);
    try a.cmovccRegReg(.l, .rax, .rdx); // if x < 0, use rdx
}

/// Emit exact Lua integer modulo `rax = rax % rcx` (floored, sign follows divisor rcx).
/// Caller must guarantee `rcx != 0` (or jump to zero_lbl before calling).
/// Clobbers ONLY rax, rdx, r11.
pub fn emitIntMod(a: *A, zero_lbl: x.Label) !void {
    const done = try a.label();
    const normal = try a.label();
    const no_adjust = try a.label();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, zero_lbl);
    // Guard i64_min % -1 == 0 (hardware idiv would trap #DE).
    try a.cmpRegImm32(.rcx, -1);
    try a.jcc(.ne, normal);
    try a.xorRegReg(.rax, .rax);
    try a.jmp(done);

    a.bind(normal);
    try a.cqo();
    try a.idivReg(.rcx); // rdx = truncated remainder
    try a.movRegReg(.rax, .rdx);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.e, no_adjust);
    try a.movRegReg(.r11, .rax);
    try a.xorRegReg(.r11, .rcx);
    try a.cmpRegImm32(.r11, 0);
    try a.jcc(.ge, no_adjust);
    try a.addRegReg(.rax, .rcx);
    a.bind(no_adjust);
    a.bind(done);
}

/// Emit exact Lua integer floor division `rax = rax // rcx`.
/// Clobbers ONLY rax, rdx, r11.
pub fn emitIntIdiv(a: *A, zero_lbl: x.Label) !void {
    const done = try a.label();
    const normal = try a.label();
    const no_adjust = try a.label();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, zero_lbl);
    try a.cmpRegImm32(.rcx, -1);
    try a.jcc(.ne, normal);
    try a.negReg(.rax);
    try a.jmp(done);

    a.bind(normal);
    try a.cqo();
    try a.idivReg(.rcx); // rax = quot, rdx = rem
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, no_adjust);
    try a.movRegReg(.r11, .rdx);
    try a.xorRegReg(.r11, .rcx);
    try a.cmpRegImm32(.r11, 0);
    try a.jcc(.ge, no_adjust);
    try a.subRegImm32(.rax, 1);
    a.bind(no_adjust);
    a.bind(done);
}

/// Emit exact Lua integer shift (`shl`/`shr`/`sar`) with shift count in `rcx` (i64).
/// Lua 5.4 / Mahina: negative shift reverses direction; |shift| >= 64 yields 0 (or sign-fill for sar).
pub fn emitIntShift(a: *A, op: enum { shl, shr, sar }) !void {
    const done = try a.label();
    const zero_out = try a.label();
    const neg_shift = try a.label();
    const sar_sat = try a.label();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.l, neg_shift);
    if (op == .sar) {
        try a.cmpRegImm32(.rcx, 63);
        try a.jcc(.ae, sar_sat);
        try a.sarRegCl(.rax);
        try a.jmp(done);
        a.bind(sar_sat);
        try a.sarRegImm8(.rax, 63);
        try a.jmp(done);
    } else {
        try a.cmpRegImm32(.rcx, 64);
        try a.jcc(.ae, zero_out);
        switch (op) {
            .shl => try a.shlRegCl(.rax),
            .shr => try a.shrRegCl(.rax),
            .sar => unreachable,
        }
        try a.jmp(done);
    }

    a.bind(neg_shift);
    try a.negReg(.rcx);
    try a.cmpRegImm32(.rcx, 64);
    try a.jcc(.ae, zero_out);
    switch (op) {
        .shl => try a.shrRegCl(.rax),
        .shr => try a.shlRegCl(.rax),
        .sar => try a.shlRegCl(.rax),
    }
    try a.jmp(done);

    a.bind(zero_out);
    try a.xorRegReg(.rax, .rax);
    a.bind(done);
}

/// Emit `xmm0 = -xmm0` preserving exact IEEE `-0.0` and `NaN` sign flip via XOR with sign bit.
pub fn emitFloatNeg(a: *A, xmm: x.Reg, tmp_gp: x.Reg, tmp_xmm: x.Reg) !void {
    try a.movRegImm64(tmp_gp, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
    try a.movqXmmReg(tmp_xmm, tmp_gp);
    try a.xorpdRegReg(xmm, tmp_xmm);
}

/// Emit `xmm0 = abs(xmm0)` via AND with 0x7fffffffffffffff (exact IEEE, clears sign bit).
pub fn emitFloatAbs(a: *A, xmm: x.Reg, tmp_gp: x.Reg) !void {
    try a.movqRegXmm(tmp_gp, xmm);
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0x7fff_ffff_ffff_ffff)));
    try a.andRegReg(tmp_gp, .rax);
    try a.movqXmmReg(xmm, tmp_gp);
}

/// Emit `dst = base_reg + idx_reg * stride` without clobbering `base_reg` or `idx_reg`.
pub fn emitScaledAddr(a: *A, dst: x.Reg, base_reg: x.Reg, idx_reg: x.Reg, stride: u16) !void {
    std.debug.assert(dst != base_reg and dst != idx_reg);
    switch (stride) {
        0 => try a.movRegReg(dst, base_reg),
        1 => try a.leaRegMemSib(dst, base_reg, idx_reg, 1, 0),
        2 => try a.leaRegMemSib(dst, base_reg, idx_reg, 2, 0),
        4 => try a.leaRegMemSib(dst, base_reg, idx_reg, 4, 0),
        8 => try a.leaRegMemSib(dst, base_reg, idx_reg, 8, 0),
        16 => {
            try a.leaRegMemSib(dst, idx_reg, idx_reg, 1, 0);
            try a.leaRegMemSib(dst, base_reg, dst, 8, 0);
        },
        24 => {
            try a.leaRegMemSib(dst, idx_reg, idx_reg, 2, 0);
            try a.leaRegMemSib(dst, base_reg, dst, 8, 0);
        },
        32 => {
            try a.movRegReg(dst, idx_reg);
            try a.shlRegImm8(dst, 5);
            try a.addRegReg(dst, base_reg);
        },
        40 => {
            try a.leaRegMemSib(dst, idx_reg, idx_reg, 4, 0);
            try a.leaRegMemSib(dst, base_reg, dst, 8, 0);
        },
        48 => {
            try a.leaRegMemSib(dst, idx_reg, idx_reg, 2, 0);
            try a.shlRegImm8(dst, 4);
            try a.addRegReg(dst, base_reg);
        },
        64 => {
            try a.movRegReg(dst, idx_reg);
            try a.shlRegImm8(dst, 6);
            try a.addRegReg(dst, base_reg);
        },
        else => {
            try a.imulRegRegImm32(dst, idx_reg, @intCast(stride));
            try a.addRegReg(dst, base_reg);
        },
    }
}
