//! Self-contained x86-64-v3 VEX2/VEX3 AVX2 & scalar helper encoder for Phase 3
//! cross-call-loop-v1 (keeps `src/x64.zig` untouched per structural isolation).
//!
//! Covers:
//! - G1: 4-wide AVX2 integer ops (`vpmuldq` narrow / 3-`vpmuludq` 64-bit wrap,
//!   `vpaddq`, `vpsubq`, `vpand`, `vpor`, `vpxor`, `vpsrlq`, `vpsllq`, `vpsrlvq`,
//!   `vpsllvq`, `vpcmpgtq`, `vpcmpeqq`, lane fold).
//! - G2a/G2b: 4-wide AVX2 `4x vpmuludq` branchless signed floor division,
//!   exact AVX2 signed power-of-two arithmetic shift, `recip_init_rt` (`bsr` +
//!   128-bit `divq`), scalar `mulq` reciprocal floor-div, and fast `i32`/`i64`
//!   hardware `idiv` floor-div/mod.
//! - G3: Strict non-FMA IEEE-754 AVX2 `f64` (`vmulpd`, `vaddpd`, `vsubpd`,
//!   `vdivpd`, ordered quiet `vcmppd` + `vblendvpd` preserving NaN payloads and
//!   `-0.0`/`+0.0`) + strictly ordered left-to-right `vaddsd` scalar fold.
//! - G5: Leaf `cmov*` conditional moves and `vzeroupper` ABI barriers.
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
const L = x.Label;

pub const Ymm = enum(u4) {
    ymm0 = 0,
    ymm1 = 1,
    ymm2 = 2,
    ymm3 = 3,
    ymm4 = 4,
    ymm5 = 5,
    ymm6 = 6,
    ymm7 = 7,
    ymm8 = 8,
    ymm9 = 9,
    ymm10 = 10,
    ymm11 = 11,
    ymm12 = 12,
    ymm13 = 13,
    ymm14 = 14,
    ymm15 = 15,
};

pub const Scale = enum(u2) {
    x1 = 0,
    x2 = 1,
    x4 = 2,
    x8 = 3,
};

/// Ordered quiet IEEE-754 predicates for `vcmppd` (Lua NaN branch polarity).
pub const FpCmp = enum(u8) {
    eq_oq = 0x10,
    lt_oq = 0x11,
    le_oq = 0x12,
    neq_uq = 0x14,
    ge_oq = 0x1d,
    gt_oq = 0x1e,
};

pub const Cond = enum(u8) {
    o = 0x0,
    no = 0x1,
    b = 0x2,
    ae = 0x3,
    e = 0x4,
    ne = 0x5,
    be = 0x6,
    a = 0x7,
    s = 0x8,
    ns = 0x9,
    p = 0xa,
    np = 0xb,
    l = 0xc,
    ge = 0xd,
    le = 0xe,
    g = 0xf,
};

inline fn gprEnc(r: x.Reg) u4 {
    return @backingInt(r);
}

fn emitVex(a: *A, map: u5, pp: u2, l_bit: u1, w_bit: u1, reg_hi: u1, idx_hi: u1, rm_hi: u1, vvvv: u4) !void {
    if (idx_hi == 0 and rm_hi == 0 and w_bit == 0 and map == 1) {
        const b1: u8 = (@as(u8, ~reg_hi & 1) << 7) | (@as(u8, (~vvvv) & 0xf) << 3) | (@as(u8, l_bit) << 2) | @as(u8, pp);
        try rt.raw(a, &.{ 0xc5, b1 });
    } else {
        const b1: u8 = (@as(u8, ~reg_hi & 1) << 7) | (@as(u8, ~idx_hi & 1) << 6) | (@as(u8, ~rm_hi & 1) << 5) | @as(u8, map);
        const b2: u8 = (@as(u8, w_bit) << 7) | (@as(u8, (~vvvv) & 0xf) << 3) | (@as(u8, l_bit) << 2) | @as(u8, pp);
        try rt.raw(a, &.{ 0xc4, b1, b2 });
    }
}

fn emitModRmReg(a: *A, reg3: u3, rm3: u3) !void {
    try rt.raw(a, &.{0xc0 | (@as(u8, reg3) << 3) | @as(u8, rm3)});
}

fn emitMemBaseDisp(a: *A, reg3: u3, base: x.Reg, disp: i32) !void {
    const b3: u3 = @truncate(gprEnc(base));
    const need_sib = (b3 == 4); // rsp / r12
    const mod: u2 = if (disp == 0 and b3 != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
    try rt.raw(a, &.{(@as(u8, mod) << 6) | (@as(u8, reg3) << 3) | @as(u8, if (need_sib) 4 else b3)});
    if (need_sib) {
        try rt.raw(a, &.{0x24}); // scale=1, idx=none(4), base=4
    }
    if (mod == 1) {
        const d8: i8 = @intCast(disp);
        try rt.raw(a, &.{@bitCast(d8)});
    } else if (mod == 2) {
        const d32: [4]u8 = @bitCast(disp);
        try rt.raw(a, &d32);
    }
}

fn emitMemSib(a: *A, reg3: u3, base: x.Reg, idx: x.Reg, scale: Scale, disp: i32) !void {
    const b3: u3 = @truncate(gprEnc(base));
    const idx4: u4 = gprEnc(idx);
    std.debug.assert(idx4 != 4); // rsp cannot be SIB index
    const idx3: u3 = @truncate(idx4);
    const mod: u2 = if (disp == 0 and b3 != 5) 0 else if (disp >= -128 and disp <= 127) 1 else 2;
    const modrm: u8 = (@as(u8, mod) << 6) | (@as(u8, reg3) << 3) | 4;
    const sib: u8 = (@as(u8, @backingInt(scale)) << 6) | (@as(u8, idx3) << 3) | @as(u8, b3);
    try rt.raw(a, &.{ modrm, sib });
    if (mod == 1) {
        const d8: i8 = @intCast(disp);
        try rt.raw(a, &.{@bitCast(d8)});
    } else if (mod == 2) {
        const d32: [4]u8 = @bitCast(disp);
        try rt.raw(a, &d32);
    }
}

fn emitYmm3(a: *A, map: u5, pp: u2, l_bit: u1, w_bit: u1, op: u8, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    const d: u4 = @backingInt(dst);
    const s1: u4 = @backingInt(src1);
    const s2: u4 = @backingInt(src2);
    try emitVex(a, map, pp, l_bit, w_bit, @truncate(d >> 3), 0, @truncate(s2 >> 3), s1);
    try rt.raw(a, &.{op});
    try emitModRmReg(a, @truncate(d), @truncate(s2));
}

fn emitYmm2(a: *A, map: u5, pp: u2, l_bit: u1, w_bit: u1, op: u8, dst: Ymm, src: Ymm) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    try emitVex(a, map, pp, l_bit, w_bit, @truncate(d >> 3), 0, @truncate(s >> 3), 0);
    try rt.raw(a, &.{op});
    try emitModRmReg(a, @truncate(d), @truncate(s));
}

fn emitShiftImm(a: *A, l_bit: u1, ext: u3, dst: Ymm, src: Ymm, imm: u8) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    try emitVex(a, 1, 1, l_bit, 0, 0, 0, @truncate(s >> 3), d);
    try rt.raw(a, &.{0x73});
    try emitModRmReg(a, ext, @truncate(s));
    try rt.raw(a, &.{imm});
}

// ---------------------------------------------------------------------------
// Public VEX / AVX2 Instruction Encoders
// ---------------------------------------------------------------------------

pub fn vzeroupper(a: *A) !void {
    try rt.raw(a, &.{ 0xc5, 0xf8, 0x77 });
}

pub fn vmovdqa(a: *A, dst: Ymm, src: Ymm) !void {
    try emitYmm2(a, 1, 1, 1, 0, 0x6f, dst, src);
}

pub fn vmovdquLoad(a: *A, dst: Ymm, base: x.Reg, disp: i32) !void {
    const d: u4 = @backingInt(dst);
    const b: u4 = gprEnc(base);
    try emitVex(a, 1, 2, 1, 0, @truncate(d >> 3), 0, @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x6f});
    try emitMemBaseDisp(a, @truncate(d), base, disp);
}

pub fn vmovdquStore(a: *A, base: x.Reg, disp: i32, src: Ymm) !void {
    const s: u4 = @backingInt(src);
    const b: u4 = gprEnc(base);
    try emitVex(a, 1, 2, 1, 0, @truncate(s >> 3), 0, @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x7f});
    try emitMemBaseDisp(a, @truncate(s), base, disp);
}

pub fn vmovdquLoadIdx(a: *A, dst: Ymm, base: x.Reg, idx: x.Reg, scale: Scale, disp: i32) !void {
    const d: u4 = @backingInt(dst);
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    try emitVex(a, 1, 2, 1, 0, @truncate(d >> 3), @truncate(i >> 3), @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x6f});
    try emitMemSib(a, @truncate(d), base, idx, scale, disp);
}

pub fn vmovdquStoreIdx(a: *A, base: x.Reg, idx: x.Reg, scale: Scale, disp: i32, src: Ymm) !void {
    const s: u4 = @backingInt(src);
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    try emitVex(a, 1, 2, 1, 0, @truncate(s >> 3), @truncate(i >> 3), @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x7f});
    try emitMemSib(a, @truncate(s), base, idx, scale, disp);
}

pub fn vmovupdLoadIdx(a: *A, dst: Ymm, base: x.Reg, idx: x.Reg, scale: Scale, disp: i32) !void {
    const d: u4 = @backingInt(dst);
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    try emitVex(a, 1, 1, 1, 0, @truncate(d >> 3), @truncate(i >> 3), @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x10});
    try emitMemSib(a, @truncate(d), base, idx, scale, disp);
}

pub fn vmovupdStoreIdx(a: *A, base: x.Reg, idx: x.Reg, scale: Scale, disp: i32, src: Ymm) !void {
    const s: u4 = @backingInt(src);
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    try emitVex(a, 1, 1, 1, 0, @truncate(s >> 3), @truncate(i >> 3), @truncate(b >> 3), 0);
    try rt.raw(a, &.{0x11});
    try emitMemSib(a, @truncate(s), base, idx, scale, disp);
}

pub fn vmovqFromGpr(a: *A, dst: Ymm, src: x.Reg) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = gprEnc(src);
    try emitVex(a, 1, 1, 0, 1, @truncate(d >> 3), 0, @truncate(s >> 3), 0);
    try rt.raw(a, &.{0x6e});
    try emitModRmReg(a, @truncate(d), @truncate(s));
}

pub fn vmovqToGpr(a: *A, dst: x.Reg, src: Ymm) !void {
    const s: u4 = @backingInt(src);
    const d: u4 = gprEnc(dst);
    try emitVex(a, 1, 1, 0, 1, @truncate(s >> 3), 0, @truncate(d >> 3), 0);
    try rt.raw(a, &.{0x7e});
    try emitModRmReg(a, @truncate(s), @truncate(d));
}

pub fn vpbroadcastq(a: *A, dst: Ymm, src: Ymm) !void {
    try emitYmm2(a, 2, 1, 1, 0, 0x59, dst, src);
}

pub fn vbroadcastsd(a: *A, dst: Ymm, src: Ymm) !void {
    try emitYmm2(a, 2, 1, 1, 0, 0x19, dst, src);
}

pub fn vpbroadcastqGpr(a: *A, dst: Ymm, src: x.Reg) !void {
    try vmovqFromGpr(a, dst, src);
    try vpbroadcastq(a, dst, dst);
}

pub fn vpxor(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xef, dst, src1, src2);
}

pub fn vpand(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xdb, dst, src1, src2);
}

pub fn vpor(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xeb, dst, src1, src2);
}

/// `vpandn dst, src1, src2` -> `(~src1) & src2` (256-bit)
pub fn vpandn(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xdf, dst, src1, src2);
}

/// `vcvtsi2sd xmm_dst, xmm_src1, r64` (exact 64-bit signed int -> f64)
pub fn vcvtsi2sdGpr(a: *A, dst: Ymm, src1: Ymm, gpr: x.Reg) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(gpr);
    // VEX.LIG.F2.0F.W1 2A /r
    try emitVex(a, 1, 3, 0, 1, @truncate(d >> 3), 0, @truncate(s >> 3), @backingInt(src1));
    try rt.raw(a, &.{0x2a});
    try emitModRmReg(a, @truncate(d), @truncate(s));
}

/// `vunpcklpd xmm_dst, xmm_src1, xmm_src2` (128-bit: lane0=src1.0, lane1=src2.0)
pub fn vunpcklpdXmm(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 0, 0, 0x14, dst, src1, src2);
}

/// `vinsertf128 ymm_dst, ymm_src1, xmm_src2, imm` (256-bit)
pub fn vinsertf128(a: *A, dst: Ymm, src1: Ymm, src2: Ymm, imm: u1) !void {
    try emitYmm3(a, 3, 1, 1, 0, 0x18, dst, src1, src2);
    try rt.raw(a, &.{imm});
}

/// Exact 4-wide signed `i64 -> f64` conversion without AVX-512 (`vcvtsi2sd` x 4).
/// Clobbers `rax`, `t1`, `t2`, `t3`; `dst` may alias `src`.
pub fn emitCvtI64ToF64Avx2(a: *A, dst: Ymm, src: Ymm, t1: Ymm, t2: Ymm, t3: Ymm) !void {
    try vmovqToGpr(a, .rax, src);
    try vcvtsi2sdGpr(a, t1, t1, .rax);
    try vpsrldqXmm(a, t2, src, 8);
    try vmovqToGpr(a, .rax, t2);
    try vcvtsi2sdGpr(a, t2, t2, .rax);
    try vunpcklpdXmm(a, t1, t1, t2);

    try vextracti128(a, t3, src, 1);
    try vmovqToGpr(a, .rax, t3);
    try vcvtsi2sdGpr(a, t2, t2, .rax);
    try vpsrldqXmm(a, t3, t3, 8);
    try vmovqToGpr(a, .rax, t3);
    try vcvtsi2sdGpr(a, t3, t3, .rax);
    try vunpcklpdXmm(a, t2, t2, t3);

    try vinsertf128(a, dst, t1, t2, 1);
}

pub fn vpaddq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xd4, dst, src1, src2);
}

pub fn vpsubq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xfb, dst, src1, src2);
}

pub fn vpmuldq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 2, 1, 1, 0, 0x28, dst, src1, src2);
}

pub fn vpmuludq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xf4, dst, src1, src2);
}

pub fn vpsrlqImm(a: *A, dst: Ymm, src: Ymm, imm: u8) !void {
    try emitShiftImm(a, 1, 2, dst, src, imm);
}

pub fn vpsllqImm(a: *A, dst: Ymm, src: Ymm, imm: u8) !void {
    try emitShiftImm(a, 1, 6, dst, src, imm);
}

pub fn vpsrlvq(a: *A, dst: Ymm, src: Ymm, counts: Ymm) !void {
    try emitYmm3(a, 2, 1, 1, 1, 0x45, dst, src, counts);
}

pub fn vpsllvq(a: *A, dst: Ymm, src: Ymm, counts: Ymm) !void {
    try emitYmm3(a, 2, 1, 1, 1, 0x47, dst, src, counts);
}

pub fn vpcmpgtq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 2, 1, 1, 0, 0x37, dst, src1, src2);
}

pub fn vpcmpeqq(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 2, 1, 1, 0, 0x29, dst, src1, src2);
}

pub fn vmulpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x59, dst, src1, src2);
}

pub fn vaddpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x58, dst, src1, src2);
}

pub fn vsubpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x5c, dst, src1, src2);
}

pub fn vdivpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x5e, dst, src1, src2);
}

pub fn vxorpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x57, dst, src1, src2);
}

pub fn vandnpd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0x55, dst, src1, src2);
}

pub fn vsqrtpd(a: *A, dst: Ymm, src: Ymm) !void {
    try emitYmm2(a, 1, 1, 1, 0, 0x51, dst, src);
}

pub fn vcmppd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm, pred: FpCmp) !void {
    try emitYmm3(a, 1, 1, 1, 0, 0xc2, dst, src1, src2);
    try rt.raw(a, &.{@backingInt(pred)});
}

/// `dst = mask_sign_bit ? src_true : src_false` (exact bit-preserving IEEE-754 select).
pub fn vblendvpd(a: *A, dst: Ymm, src_false: Ymm, src_true: Ymm, mask: Ymm) !void {
    try emitYmm3(a, 3, 1, 1, 0, 0x4b, dst, src_false, src_true);
    try rt.raw(a, &.{@as(u8, @backingInt(mask)) << 4});
}

pub fn vaddsd(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 3, 0, 0, 0x58, dst, src1, src2);
}

pub fn vunpckhpdXmm(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 0, 0, 0x15, dst, src1, src2);
}

pub fn vextractf128(a: *A, dst_xmm: Ymm, src_ymm: Ymm, imm: u1) !void {
    const s: u4 = @backingInt(src_ymm);
    const d: u4 = @backingInt(dst_xmm);
    try emitVex(a, 3, 1, 1, 0, @truncate(s >> 3), 0, @truncate(d >> 3), 0);
    try rt.raw(a, &.{0x19});
    try emitModRmReg(a, @truncate(s), @truncate(d));
    try rt.raw(a, &.{imm});
}

pub fn vextracti128(a: *A, dst_xmm: Ymm, src_ymm: Ymm, imm: u1) !void {
    const s: u4 = @backingInt(src_ymm);
    const d: u4 = @backingInt(dst_xmm);
    try emitVex(a, 3, 1, 1, 0, @truncate(s >> 3), 0, @truncate(d >> 3), 0);
    try rt.raw(a, &.{0x39});
    try emitModRmReg(a, @truncate(s), @truncate(d));
    try rt.raw(a, &.{imm});
}

pub fn vpsrldqXmm(a: *A, dst: Ymm, src: Ymm, imm: u8) !void {
    try emitShiftImm(a, 0, 3, dst, src, imm);
}

pub fn vpaddqXmm(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 0, 0, 0xd4, dst, src1, src2);
}

pub fn vpxorXmm(a: *A, dst: Ymm, src1: Ymm, src2: Ymm) !void {
    try emitYmm3(a, 1, 1, 0, 0, 0xef, dst, src1, src2);
}

// ---------------------------------------------------------------------------
// Scalar helpers not in `src/x64.zig` (cmov, mul r64, div r64, idiv r32, dword tag check)
// ---------------------------------------------------------------------------

pub fn cmov(a: *A, cc: Cond, dst: x.Reg, src: x.Reg) !void {
    const d: u4 = gprEnc(dst);
    const s: u4 = gprEnc(src);
    const rex: u8 = 0x48 | (@as(u8, @truncate(d >> 3)) << 2) | @as(u8, @truncate(s >> 3));
    try rt.raw(a, &.{ rex, 0x0f, 0x40 | @backingInt(cc) });
    try emitModRmReg(a, @truncate(d), @truncate(s));
}

pub fn mul64(a: *A, src: x.Reg) !void {
    const s: u4 = gprEnc(src);
    const rex: u8 = 0x48 | @as(u8, @truncate(s >> 3));
    try rt.raw(a, &.{ rex, 0xf7 });
    try emitModRmReg(a, 4, @truncate(s));
}

pub fn div64(a: *A, src: x.Reg) !void {
    const s: u4 = gprEnc(src);
    const rex: u8 = 0x48 | @as(u8, @truncate(s >> 3));
    try rt.raw(a, &.{ rex, 0xf7 });
    try emitModRmReg(a, 6, @truncate(s));
}

pub fn idiv32(a: *A, src: x.Reg) !void {
    const s: u4 = gprEnc(src);
    if (s >= 8) try rt.raw(a, &.{0x41});
    try rt.raw(a, &.{0xf7});
    try emitModRmReg(a, 7, @truncate(s));
}

pub fn cdq(a: *A) !void {
    try rt.raw(a, &.{0x99});
}

pub fn movsxd(a: *A, dst: x.Reg, src: x.Reg) !void {
    const d: u4 = gprEnc(dst);
    const s: u4 = gprEnc(src);
    const rex: u8 = 0x48 | (@as(u8, @truncate(d >> 3)) << 2) | @as(u8, @truncate(s >> 3));
    try rt.raw(a, &.{ rex, 0x63 });
    try emitModRmReg(a, @truncate(d), @truncate(s));
}

/// `cmp dword ptr [base + idx*1 + disp], imm32` (checks 4 consecutive 1-byte tags in 1 op!).
pub fn cmpDwordIdxImm32(a: *A, base: x.Reg, idx: x.Reg, disp: i32, imm: u32) !void {
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    const rex: u8 = 0x40 | (@as(u8, @truncate(i >> 3)) << 1) | @as(u8, @truncate(b >> 3));
    if (rex != 0x40) try rt.raw(a, &.{rex});
    try rt.raw(a, &.{0x81});
    try emitMemSib(a, 7, base, idx, .x1, disp);
    const bytes: [4]u8 = @bitCast(imm);
    try rt.raw(a, &bytes);
}

/// `mov dword ptr [base + idx*1 + disp], imm32` (writes 4 consecutive 1-byte tags in 1 op!).
pub fn movDwordIdxImm32(a: *A, base: x.Reg, idx: x.Reg, disp: i32, imm: u32) !void {
    const b: u4 = gprEnc(base);
    const i: u4 = gprEnc(idx);
    const rex: u8 = 0x40 | (@as(u8, @truncate(i >> 3)) << 1) | @as(u8, @truncate(b >> 3));
    if (rex != 0x40) try rt.raw(a, &.{rex});
    try rt.raw(a, &.{0xc7});
    try emitMemSib(a, 0, base, idx, .x1, disp);
    const bytes: [4]u8 = @bitCast(imm);
    try rt.raw(a, &bytes);
}

// ---------------------------------------------------------------------------
// Composite Proven AVX2 Kernels (Unit-Tested Bit-For-Bit Against search.zig)
// ---------------------------------------------------------------------------

/// 4-wide exact 64x64->64 wrapping integer multiply using 3x `vpmuludq`:
/// `dst = a * b (mod 2^64)`. Uses `t1`, `t2` scratch YMMs (must be distinct from a, b, dst).
pub fn emitMul64Wrap(a: *A, dst: Ymm, lhs: Ymm, rhs: Ymm, t1: Ymm, t2: Ymm) !void {
    // t1 = (lhs >> 32) * rhs_lo
    try vpsrlqImm(a, t1, lhs, 32);
    try vpmuludq(a, t1, t1, rhs);
    // t2 = lhs_lo * (rhs >> 32)
    try vpsrlqImm(a, t2, rhs, 32);
    try vpmuludq(a, t2, lhs, t2);
    try vpaddq(a, t1, t1, t2);
    try vpsllqImm(a, t1, t1, 32);
    // dst = lhs_lo * rhs_lo + ((lhs_hi*rhs_lo + lhs_lo*rhs_hi) << 32)
    try vpmuludq(a, dst, lhs, rhs);
    try vpaddq(a, dst, dst, t1);
}

/// 4-wide exact unsigned 64x64->64 HIGH product (`mulhi_u64(u, m)`) using 4x `vpmuludq`.
/// Inputs: `u`, `ml` (m & 0xffffffff), `mh` (m >> 32), `vmask32` (0xffffffff).
/// Clobbers: `t1`, `t2`, `t3`, `t4`. Writes result to `dst`.
pub fn emitMulHiU64(a: *A, dst: Ymm, u: Ymm, ml: Ymm, mh: Ymm, vmask32: Ymm, t1: Ymm, t2: Ymm, t3: Ymm, t4: Ymm) !void {
    // t1 = uh = u >> 32
    try vpsrlqImm(a, t1, u, 32);
    // t2 = ll = ul * ml
    try vpmuludq(a, t2, u, ml);
    // t3 = hl = uh * ml
    try vpmuludq(a, t3, t1, ml);
    // t4 = lh = ul * mh
    try vpmuludq(a, t4, u, mh);
    // dst = hh = uh * mh
    try vpmuludq(a, dst, t1, mh);

    // t2 = t = hl + (ll >> 32)
    try vpsrlqImm(a, t2, t2, 32);
    try vpaddq(a, t2, t3, t2);
    // t3 = t >> 32
    try vpsrlqImm(a, t3, t2, 32);
    // dst = hh + (t >> 32)
    try vpaddq(a, dst, dst, t3);
    // t2 = t & 0xffffffff
    try vpand(a, t2, t2, vmask32);
    // t4 = w = lh + (t & 0xffffffff)
    try vpaddq(a, t4, t4, t2);
    // t4 = w >> 32
    try vpsrlqImm(a, t4, t4, 32);
    // dst = hh + (t >> 32) + (w >> 32)
    try vpaddq(a, dst, dst, t4);
}

/// 4-wide exact signed 64-bit floor division for `d > 0` (`|d| >= 3`, non-pow2):
/// `s = (0 > x) ? -1 : 0`; `q = (mulhi(x ^ s, m) >> sh) ^ s`.
/// Inputs: `x`, `vzero`, `vml`, `vmh`, `vmask32`, `vshift`.
/// Clobbers: `s_reg`, `t1`, `t2`, `t3`, `t4`. Output: `dst`.
pub fn emitFloorDivPosAvx2(
    a: *A,
    dst: Ymm,
    x_reg: Ymm,
    vzero: Ymm,
    vml: Ymm,
    vmh: Ymm,
    vmask32: Ymm,
    vshift: Ymm,
    s_reg: Ymm,
    t1: Ymm,
    t2: Ymm,
    t3: Ymm,
    t4: Ymm,
) !void {
    try vpcmpgtq(a, s_reg, vzero, x_reg); // s = (0 > x) ? -1 : 0
    try vpxor(a, dst, x_reg, s_reg); // u = x ^ s in [0, 2^63-1]; u == dst is safe (written only after all reads)
    try emitMulHiU64(a, dst, dst, vml, vmh, vmask32, t1, t2, t3, t4);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor(a, dst, dst, s_reg);
}

/// 4-wide exact signed 64-bit floor division for `d < 0` (`|d| >= 3`, non-pow2):
/// `s = (x > 0) ? -1 : 0`; `y = -x`; `q = (mulhi(y ^ s, m) >> sh) ^ s`.
pub fn emitFloorDivNegAvx2(
    a: *A,
    dst: Ymm,
    x_reg: Ymm,
    vzero: Ymm,
    vml: Ymm,
    vmh: Ymm,
    vmask32: Ymm,
    vshift: Ymm,
    s_reg: Ymm,
    t1: Ymm,
    t2: Ymm,
    t3: Ymm,
    t4: Ymm,
) !void {
    try vpcmpgtq(a, s_reg, x_reg, vzero); // s = (x > 0) ? -1 : 0
    try vpsubq(a, dst, vzero, x_reg); // y = 0 - x
    try vpxor(a, dst, dst, s_reg); // y ^ s
    try emitMulHiU64(a, dst, dst, vml, vmh, vmask32, t1, t2, t3, t4);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor(a, dst, dst, s_reg);
}

/// 4-wide exact signed 64-bit floor division by power-of-two `d = +2^k` (k >= 1):
/// `s = (0 > x) ? -1 : 0`; `q = ((x ^ s) >> k) ^ s`. Exact for ALL `i64` including `INT64_MIN`!
pub fn emitFloorDivPow2PosAvx2(a: *A, dst: Ymm, x_reg: Ymm, vzero: Ymm, vshift: Ymm, s_reg: Ymm) !void {
    try vpcmpgtq(a, s_reg, vzero, x_reg);
    try vpxor(a, dst, x_reg, s_reg);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor(a, dst, dst, s_reg);
}

/// 4-wide exact signed 64-bit floor division by negative power-of-two `d = -2^k` (k >= 1):
/// `s = (x > 0) ? -1 : 0`; `y = -x`; `q = ((y ^ s) >> k) ^ s`. Exact for ALL `i64` including `INT64_MIN`!
pub fn emitFloorDivPow2NegAvx2(a: *A, dst: Ymm, x_reg: Ymm, vzero: Ymm, vshift: Ymm, s_reg: Ymm) !void {
    try vpcmpgtq(a, s_reg, x_reg, vzero);
    try vpsubq(a, dst, vzero, x_reg);
    try vpxor(a, dst, dst, s_reg);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor(a, dst, dst, s_reg);
}

/// Horizontally sum 4 `i64` lanes in `v` into GPR `dst` (wrapping mod 2^64). Clobbers `t1`, `t2`.
pub fn emitHsumI64(a: *A, dst: x.Reg, v: Ymm, t1: Ymm, t2: Ymm) !void {
    try vextracti128(a, t1, v, 1);
    try vpaddqXmm(a, t1, t1, v);
    try vpsrldqXmm(a, t2, t1, 8);
    try vpaddqXmm(a, t1, t1, t2);
    try vmovqToGpr(a, dst, t1);
}

/// Horizontally XOR 4 `i64` lanes in `v` into GPR `dst`. Clobbers `t1`, `t2`.
pub fn emitHxorI64(a: *A, dst: x.Reg, v: Ymm, t1: Ymm, t2: Ymm) !void {
    try vextracti128(a, t1, v, 1);
    try vpxorXmm(a, t1, t1, v);
    try vpsrldqXmm(a, t2, t1, 8);
    try vpxorXmm(a, t1, t1, t2);
    try vmovqToGpr(a, dst, t1);
}

/// Strictly ordered left-to-right IEEE-754 fold: `acc_xmm = (((acc_xmm + v[0]) + v[1]) + v[2]) + v[3]`.
/// Zero reassociation, exact bit identity with scalar loop! Clobbers `t1`, `t2`.
pub fn emitOrderedSumFoldF64(a: *A, acc_xmm: Ymm, v: Ymm, t1: Ymm, t2: Ymm) !void {
    try vaddsd(a, acc_xmm, acc_xmm, v); // + lane 0
    try vunpckhpdXmm(a, t1, v, v); // lane 1 in low
    try vaddsd(a, acc_xmm, acc_xmm, t1); // + lane 1
    try vextractf128(a, t2, v, 1); // [lane 2, lane 3]
    try vaddsd(a, acc_xmm, acc_xmm, t2); // + lane 2
    try vunpckhpdXmm(a, t1, t2, t2); // lane 3 in low
    try vaddsd(a, acc_xmm, acc_xmm, t1); // + lane 3
}

/// Emit standalone `recip_init_rt`:
/// Input:  `rdi = d` (i64, caller guarantees `|d| >= 2`)
/// Output: `rax = magic` (u64, 0 if pow2), `rcx = shift` (u64, 0..63), `rdx = kind`
///         (`0 = pos_pow2, 1 = neg_pow2, 2 = pos_gen, 3 = neg_gen`).
/// Clobbers: `rax, rcx, rdx, r8, r9`. Preserves `rdi, rsi, rbx, rbp, r10..r15`.
pub fn emitRecipInitRt(a: *A, lbl: L) !void {
    const is_pos = try a.label();
    const is_pow2 = try a.label();

    a.bind(lbl);
    // r8 = abs_d, r9 = neg_bit (0 or 1)
    try a.movRegReg(.r8, .rdi);
    try a.xorRegReg(.r9, .r9);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.g, is_pos);
    try a.negReg(.r8);
    try a.movRegImm32(.r9, 1);

    a.bind(is_pos);
    // Check pow2: (r8 & (r8 - 1)) == 0
    try a.movRegReg(.rax, .r8);
    try a.subRegImm32(.rax, 1);
    try a.movRegReg(.rdx, .rax);
    try a.andRegReg(.rdx, .r8);
    try a.jcc(.e, is_pow2);

    // Non-pow2: l = 64 - clz(abs_d - 1) = bsr(abs_d - 1) + 1 (since abs_d >= 3, abs_d - 1 >= 2)
    // shift = l - 1 = bsr(abs_d - 1) in [1..62].
    // num = 2^(63 + l) = 2^(64 + shift) -> high qword rdx = 1 << shift, low qword rax = 0!
    // Wait: if shift == 63? abs_d <= 2^63, and 2^63 is pow2, so non-pow2 abs_d <= 2^63 - 1,
    // thus abs_d - 1 <= 2^63 - 2, so bsr(abs_d - 1) <= 62!
    // And 1 << shift < abs_d because abs_d > 2^(l-1) = 2^shift! So `div r8` NEVER overflows!
    try @import("table_fallback_alloc.zig").bsr64(a, .rcx, .rax); // rcx = shift = bsr(abs_d - 1) in [1..62]
    try a.movRegImm32(.rdx, 1);
    try a.shlRegCl(.rdx); // rdx = 1 << shift
    try a.xorRegReg(.rax, .rax); // rdx:rax = 2^(64 + shift)
    try div64(a, .r8); // rax = floor(2^(64 + shift) / abs_d)
    try a.addRegImm32(.rax, 1); // magic = quot + 1
    try a.movRegReg(.rdx, .r9);
    try a.addRegImm32(.rdx, 2); // kind = 2 (pos_gen) or 3 (neg_gen)
    try a.ret();

    a.bind(is_pow2);
    try @import("table_fallback_alloc.zig").bsr64(a, .rcx, .r8); // shift = ctz(abs_d) = bsr(abs_d)
    try a.xorRegReg(.rax, .rax); // magic = 0
    try a.movRegReg(.rdx, .r9); // kind = 0 (pos_pow2) or 1 (neg_pow2)
    try a.ret();
}

/// Emit standalone `fdiv_recip_scalar_rt`:
/// Input:  `rdi = x (i64)`, `rsi = magic (u64)`, `rcx = shift (u64)`, `r8 = kind (0..3)`
/// Output: `rax = floor(x / d)` (i64).
/// Clobbers: `rax, rdx, r9`. Preserves `rdi, rsi, rcx, r8, rbx, rbp, r10..r15`.
pub fn emitFloorDivRecipScalarRt(a: *A, lbl: L) !void {
    const k_neg_pow2 = try a.label();
    const k_pos_gen = try a.label();
    const k_neg_gen = try a.label();

    a.bind(lbl);
    try a.cmpRegImm32(.r8, 2);
    try a.jcc(.e, k_pos_gen);
    try a.jcc(.a, k_neg_gen);
    try a.cmpRegImm32(.r8, 1);
    try a.jcc(.e, k_neg_pow2);

    // kind 0: d = +2^k -> arithmetic shift right
    try a.movRegReg(.rax, .rdi);
    try a.sarRegCl(.rax);
    try a.ret();

    // kind 1: d = -2^k -> s = (x > 0) ? -1 : 0; y = -x; q = ((y ^ s) >> k) ^ s
    a.bind(k_neg_pow2);
    try a.xorRegReg(.r9, .r9);
    try a.movRegImm64(.rdx, @bitCast(@as(i64, -1)));
    try a.cmpRegImm32(.rdi, 0);
    try cmov(a, .g, .r9, .rdx);
    try a.movRegReg(.rax, .rdi);
    try a.negReg(.rax);
    try a.xorRegReg(.rax, .r9);
    try a.shrRegCl(.rax);
    try a.xorRegReg(.rax, .r9);
    try a.ret();

    // kind 2: d > 0 non-pow2 -> s = x >> 63; q = (mulhi(x ^ s, magic) >> shift) ^ s
    a.bind(k_pos_gen);
    try a.movRegReg(.r9, .rdi);
    try a.sarRegImm8(.r9, 63);
    try a.movRegReg(.rax, .rdi);
    try a.xorRegReg(.rax, .r9);
    try mul64(a, .rsi); // rdx = mulhi(x ^ s, magic)
    try a.movRegReg(.rax, .rdx);
    try a.shrRegCl(.rax);
    try a.xorRegReg(.rax, .r9);
    try a.ret();

    // kind 3: d < 0 non-pow2 -> s = (x > 0) ? -1 : 0; y = -x; q = (mulhi(y ^ s, magic) >> shift) ^ s
    a.bind(k_neg_gen);
    try a.xorRegReg(.r9, .r9);
    try a.movRegImm64(.rdx, @bitCast(@as(i64, -1)));
    try a.cmpRegImm32(.rdi, 0);
    try cmov(a, .g, .r9, .rdx);
    try a.movRegReg(.rax, .rdi);
    try a.negReg(.rax);
    try a.xorRegReg(.rax, .r9);
    try mul64(a, .rsi); // rdx = mulhi(y ^ s, magic)
    try a.movRegReg(.rax, .rdx);
    try a.shrRegCl(.rax);
    try a.xorRegReg(.rax, .r9);
    try a.ret();
}

/// Emit standalone `fdiv_var_scalar_rt` (fast `i32` `idiv r32` + 64-bit `cqo; idiv` fallback):
/// Input:  `rdi = x (i64)`, `rsi = d (i64, caller already checked d != 0)`
/// Output: `rax = floor(x / d)`, `rdx = x - q * d` (exact Lua floor div + mod).
/// Clobbers: `rax, rcx, rdx, r8`. Preserves `rdi, rsi, rbx, rbp, r9..r15`.
pub fn emitFloorDivVarScalarRt(a: *A, lbl: L) !void {
    const slow64 = try a.label();
    const min_neg1 = try a.label();
    const adjust = try a.label();
    const done = try a.label();

    a.bind(lbl);
    // Fast 32-bit check: both x and d fit in i32 AND (d != -1 || x != INT32_MIN)
    try movsxd(a, .rax, .rdi);
    try a.cmpRegReg(.rax, .rdi);
    try a.jcc(.ne, slow64);
    try movsxd(a, .rcx, .rsi);
    try a.cmpRegReg(.rcx, .rsi);
    try a.jcc(.ne, slow64);
    // Avoid INT32_MIN / -1 #DE in 32-bit idiv
    try a.cmpRegImm32(.rsi, -1);
    try a.jcc(.e, slow64);
    try cdq(a);
    try idiv32(a, .rsi); // eax = trunc quot, edx = trunc rem
    try movsxd(a, .rax, .rax);
    try movsxd(a, .rdx, .rdx);
    try a.jmp(adjust);

    const do64 = try a.label();
    a.bind(slow64);
    try a.movRegReg(.rax, .rdi);
    try a.cmpRegImm32(.rsi, -1);
    try a.jcc(.ne, do64);
    try a.movRegImm64(.rcx, @bitCast(@as(i64, std.math.minInt(i64))));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.e, min_neg1);
    a.bind(do64);
    try a.cqo();
    try a.idivReg(.rsi);

    a.bind(adjust);
    // Lua floor adjust: if (rdx != 0 && (rdx ^ rsi) < 0) { rax -= 1; rdx += rsi; }
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, done);
    try a.movRegReg(.r8, .rdx);
    try a.xorRegReg(.r8, .rsi);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.ge, done);
    try a.subRegImm32(.rax, 1);
    try a.addRegReg(.rdx, .rsi);

    a.bind(done);
    try a.ret();

    a.bind(min_neg1);
    // INT64_MIN // -1 == INT64_MIN, INT64_MIN % -1 == 0
    try a.xorRegReg(.rdx, .rdx);
    try a.ret();
}

/// Helper `recip_store_rt`:
/// Input: `rdi = d` (ANY nonzero i64, including +-1 and INT64_MIN), `rsi = &slot32`
/// Writes `[rsi+0]=d, [rsi+8]=magic, [rsi+16]=shift, [rsi+24]=kind (0..3)`.
/// Clobbers: `rax, rcx, rdx, r8, r9`. Preserves `rdi, rsi, rbx, rbp, r10..r15`.
pub fn emitRecipStoreRt(a: *A, lbl: L, recip_init_lbl: L) !void {
    a.bind(lbl);
    try rt.call(a, recip_init_lbl);
    try a.movMemReg(.rsi, 0, .rdi);
    try a.movMemReg(.rsi, 8, .rax);
    try a.movMemReg(.rsi, 16, .rcx);
    try a.movMemReg(.rsi, 24, .rdx);
    try a.ret();
}

/// Out-of-line 4-wide AVX2 signed 64-bit floor-div/mod runtime helper.
/// Handles ALL nonzero `i64` divisors (including 1, -1, +-2^k, INT64_MIN, general).
/// Inputs:
///   ymm0 = 4-lane signed `i64` numerator `x`
///   rdi  = pointer to 32-byte `div_recip` (`+0=d, +8=magic, +16=shift, +24=kind`)
/// Outputs:
///   ymm0 = `floor(x / d)`
///   ymm1 = `x % d` (exact Lua floor-mod)
/// Clobbers: `ymm0..ymm7`, `ymm12..ymm15`, `rax`, `rcx`, `rdx`, `rsi`.
/// Preserves: `ymm8..ymm11`, `rbx`, `rbp`, `r10`, `r11`, `r12..r15`.
pub fn emitVecFloorDivModRt(a: *A, lbl: L) !void {
    const is_gen = try a.label();
    const pow2_neg = try a.label();
    const gen_neg = try a.label();
    const do_mod = try a.label();

    a.bind(lbl);
    try a.movRegMem(.rax, .rdi, 24); // kind: 0=pos_pow2, 1=neg_pow2, 2=pos_gen, 3=neg_gen
    try a.cmpRegImm32(.rax, 2);
    try a.jcc(.ae, is_gen);

    // kind 0 or 1: |d| = 2^k (including k=0 for d=+-1 and k=63 for d=INT64_MIN)
    try vpxor(a, .ymm4, .ymm4, .ymm4);
    try a.movRegMem(.rcx, .rdi, 16); // shift
    try vpbroadcastqGpr(a, .ymm5, .rcx);
    try a.cmpRegImm32(.rax, 1);
    try a.jcc(.e, pow2_neg);

    try emitFloorDivPow2PosAvx2(a, .ymm15, .ymm0, .ymm4, .ymm5, .ymm6);
    try vpsllvq(a, .ymm2, .ymm15, .ymm5);
    try vpsubq(a, .ymm1, .ymm0, .ymm2);
    try vmovdqa(a, .ymm0, .ymm15);
    try a.ret();

    a.bind(pow2_neg);
    try emitFloorDivPow2NegAvx2(a, .ymm15, .ymm0, .ymm4, .ymm5, .ymm6);
    try vpsllvq(a, .ymm2, .ymm15, .ymm5);
    try vpaddq(a, .ymm1, .ymm0, .ymm2);
    try vmovdqa(a, .ymm0, .ymm15);
    try a.ret();

    a.bind(is_gen);
    try a.movRegMem(.rcx, .rdi, 8); // magic
    try a.movRegImm64(.rdx, 0xffff_ffff);
    try vpbroadcastqGpr(a, .ymm3, .rdx); // vmask32
    try a.movRegReg(.rsi, .rcx);
    try a.andRegReg(.rsi, .rdx);
    try vpbroadcastqGpr(a, .ymm1, .rsi); // ml
    try a.shrRegImm8(.rcx, 32);
    try vpbroadcastqGpr(a, .ymm2, .rcx); // mh
    try vpxor(a, .ymm4, .ymm4, .ymm4); // vzero
    try a.movRegMem(.rcx, .rdi, 16); // shift
    try vpbroadcastqGpr(a, .ymm5, .rcx); // vshift

    try a.cmpRegImm32(.rax, 3);
    try a.jcc(.e, gen_neg);

    try emitFloorDivPosAvx2(a, .ymm15, .ymm0, .ymm4, .ymm1, .ymm2, .ymm3, .ymm5, .ymm14, .ymm6, .ymm7, .ymm12, .ymm13);
    try a.jmp(do_mod);

    a.bind(gen_neg);
    try emitFloorDivNegAvx2(a, .ymm15, .ymm0, .ymm4, .ymm1, .ymm2, .ymm3, .ymm5, .ymm14, .ymm6, .ymm7, .ymm12, .ymm13);

    a.bind(do_mod);
    try a.movRegMem(.rcx, .rdi, 0); // d
    try vpbroadcastqGpr(a, .ymm2, .rcx);
    try emitMul64Wrap(a, .ymm3, .ymm15, .ymm2, .ymm6, .ymm7);
    try vpsubq(a, .ymm1, .ymm0, .ymm3);
    try vmovdqa(a, .ymm0, .ymm15);
    try a.ret();
}
