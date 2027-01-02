//! Stratum 5: Typed AVX2 / VEX 256-bit & 128-bit Encoder (strictly built on `u_cache.CheckedAsm`).
//!
//! Zero direct `x64.zig` import. Every VEX instruction emits through `CheckedAsm.emitVexBytes`
//! so the register cache always sees writes to `ymm`/`xmm` destinations.
//! Strictly non-FMA IEEE-754 operations (`vaddpd`, `vsubpd`, `vmulpd`, `vdivpd`, `vminpd`,
//! `vmaxpd`) plus 64-bit integer lane ops (`vpaddq`, `vpsubq`) and ordered lane extracts.

const std = @import("std");
const cache = @import("u_cache.zig");

pub const Reg = cache.Reg;
pub const CheckedAsm = cache.CheckedAsm;

fn vex3(reg: u4, idx: u4, rm: u4, mmmmm: u5, w: u1, vvvv: u4, l: u1, pp: u2) [3]u8 {
    const r_inv: u8 = if (reg >= 8) 0 else 0x80;
    const x_inv: u8 = if (idx >= 8) 0 else 0x40;
    const b_inv: u8 = if (rm >= 8) 0 else 0x20;
    const b1: u8 = r_inv | x_inv | b_inv | @as(u8, mmmmm);
    const v_inv: u8 = (@as(u8, (~vvvv) & 0xF)) << 3;
    const b2: u8 = (@as(u8, w) << 7) | v_inv | (@as(u8, l) << 2) | @as(u8, pp);
    return .{ 0xC4, b1, b2 };
}

fn emitVexRegRegRegW(
    a: *CheckedAsm,
    mmmmm: u5,
    w: u1,
    pp: u2,
    l: u1,
    opcode: u8,
    dst: Reg,
    src1: Reg,
    src2: Reg,
) !void {
    const d: u4 = @backingInt(dst);
    const s1: u4 = @backingInt(src1);
    const s2: u4 = @backingInt(src2);
    const v = vex3(d, 0, s2, mmmmm, w, s1, l, pp);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s2)));
    const buf = [_]u8{ v[0], v[1], v[2], opcode, modrm };
    try a.emitVexBytes(&buf, dst);
}

fn emitVexRegRegReg(
    a: *CheckedAsm,
    mmmmm: u5,
    pp: u2,
    l: u1,
    opcode: u8,
    dst: Reg,
    src1: Reg,
    src2: Reg,
) !void {
    const d: u4 = @backingInt(dst);
    const s1: u4 = @backingInt(src1);
    const s2: u4 = @backingInt(src2);
    const v = vex3(d, 0, s2, mmmmm, 0, s1, l, pp);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u3, @truncate(s2));
    const buf = [_]u8{ v[0], v[1], v[2], opcode, modrm };
    try a.emitVexBytes(&buf, dst);
}

fn emitVexMem(
    a: *CheckedAsm,
    mmmmm: u5,
    pp: u2,
    l: u1,
    opcode: u8,
    reg_op: Reg,
    base: Reg,
    disp: i32,
    dst_invalidate: ?Reg,
) !void {
    const r: u4 = @backingInt(reg_op);
    const b: u4 = @backingInt(base);
    const r_lo: u3 = @truncate(r);
    const b_lo: u3 = @truncate(b);
    const v = vex3(r, 0, b, mmmmm, 0, 0, l, pp);

    var buf: [16]u8 = undefined;
    var n: usize = 0;
    buf[n] = v[0];
    n += 1;
    buf[n] = v[1];
    n += 1;
    buf[n] = v[2];
    n += 1;
    buf[n] = opcode;
    n += 1;

    const needs_sib = (b_lo == 4); // rsp / r12
    const force_disp = (b_lo == 5); // rbp / r13

    if (disp == 0 and !force_disp) {
        buf[n] = (@as(u8, r_lo) << 3) | b_lo;
        n += 1;
        if (needs_sib) {
            buf[n] = 0x24;
            n += 1;
        }
    } else if (disp >= -128 and disp <= 127) {
        buf[n] = 0x40 | (@as(u8, r_lo) << 3) | b_lo;
        n += 1;
        if (needs_sib) {
            buf[n] = 0x24;
            n += 1;
        }
        buf[n] = @bitCast(@as(i8, @intCast(disp)));
        n += 1;
    } else {
        buf[n] = 0x80 | (@as(u8, r_lo) << 3) | b_lo;
        n += 1;
        if (needs_sib) {
            buf[n] = 0x24;
            n += 1;
        }
        std.mem.writeInt(i32, buf[n..][0..4], disp, .little);
        n += 4;
    }
    try a.emitVexBytes(buf[0..n], dst_invalidate);
}

fn emitVexSib8(
    a: *CheckedAsm,
    mmmmm: u5,
    pp: u2,
    l: u1,
    opcode: u8,
    reg_op: Reg,
    base: Reg,
    index: Reg,
    disp: i32,
    dst_invalidate: ?Reg,
) !void {
    const r: u4 = @backingInt(reg_op);
    const b: u4 = @backingInt(base);
    const x: u4 = @backingInt(index);
    const r_lo: u3 = @truncate(r);
    const b_lo: u3 = @truncate(b);
    const x_lo: u3 = @truncate(x);
    if (x == 4) return error.InvalidSibIndex; // rsp cannot be SIB index

    const v = vex3(r, x, b, mmmmm, 0, 0, l, pp);
    const sib: u8 = (3 << 6) | (@as(u8, x_lo) << 3) | b_lo; // scale = 8

    var buf: [16]u8 = undefined;
    var n: usize = 0;
    buf[n] = v[0];
    n += 1;
    buf[n] = v[1];
    n += 1;
    buf[n] = v[2];
    n += 1;
    buf[n] = opcode;
    n += 1;

    const force_disp = (b_lo == 5);
    if (disp == 0 and !force_disp) {
        buf[n] = (@as(u8, r_lo) << 3) | 4;
        n += 1;
        buf[n] = sib;
        n += 1;
    } else if (disp >= -128 and disp <= 127) {
        buf[n] = 0x40 | (@as(u8, r_lo) << 3) | 4;
        n += 1;
        buf[n] = sib;
        n += 1;
        buf[n] = @bitCast(@as(i8, @intCast(disp)));
        n += 1;
    } else {
        buf[n] = 0x80 | (@as(u8, r_lo) << 3) | 4;
        n += 1;
        buf[n] = sib;
        n += 1;
        std.mem.writeInt(i32, buf[n..][0..4], disp, .little);
        n += 4;
    }
    try a.emitVexBytes(buf[0..n], dst_invalidate);
}

// ---------------------------------------------------------------------------
// 256-bit Floating-Point Loads / Stores / Broadcasts / Strictly Non-FMA Ops
// ---------------------------------------------------------------------------

pub fn vmovupdLoad(a: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
    try emitVexMem(a, 1, 1, 1, 0x10, dst, base, disp, dst);
}

pub fn vmovsdLoad(a: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
    try emitVexMem(a, 1, 3, 0, 0x10, dst, base, disp, dst); // VEX.LIG.F2.0F.WIG 10 /r
}

pub fn vmovupdStore(a: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
    try emitVexMem(a, 1, 1, 1, 0x11, src, base, disp, null);
}

pub fn vmovupdLoadSib8(a: *CheckedAsm, dst: Reg, base: Reg, index: Reg, disp: i32) !void {
    try emitVexSib8(a, 1, 1, 1, 0x10, dst, base, index, disp, dst);
}

pub fn vmovupdStoreSib8(a: *CheckedAsm, base: Reg, index: Reg, disp: i32, src: Reg) !void {
    try emitVexSib8(a, 1, 1, 1, 0x11, src, base, index, disp, null);
}

pub fn vbroadcastsd(a: *CheckedAsm, dst_ymm: Reg, src_xmm: Reg) !void {
    const d: u4 = @backingInt(dst_ymm);
    const s: u4 = @backingInt(src_xmm);
    const v = vex3(d, 0, s, 2, 0, 0, 1, 1); // 0F 38, 66, L=1
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u3, @truncate(s));
    const buf = [_]u8{ v[0], v[1], v[2], 0x19, modrm };
    try a.emitVexBytes(&buf, dst_ymm);
}

pub fn vaddpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x58, dst, src1, src2);
}

pub fn vsubpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x5C, dst, src1, src2);
}

pub fn vmulpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x59, dst, src1, src2);
}

pub fn vdivpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x5E, dst, src1, src2);
}

pub fn vminpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x5D, dst, src1, src2);
}

pub fn vmaxpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x5F, dst, src1, src2);
}

/// `vsqrtpd ymm_dst, ymm_src` (VEX.256.66.0F.WIG 51 /r) — exact IEEE-754 4-wide f64 sqrt.
pub fn vsqrtpd(a: *CheckedAsm, dst: Reg, src: Reg) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    const v = vex3(d, 0, s, 1, 0, 0, 1, 1);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x51, modrm };
    try a.emitVexBytes(&buf, dst);
}

/// `vroundpd ymm_dst, ymm_src, imm8` (VEX.256.66.0F3A.WIG 09 /r ib) — exact IEEE-754 4-wide f64 round (9=floor, 10=ceil).
pub fn vroundpd(a: *CheckedAsm, dst: Reg, src: Reg, imm8: u8) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    const v = vex3(d, 0, s, 3, 0, 0, 1, 1);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x09, modrm, imm8 };
    try a.emitVexBytes(&buf, dst);
}

/// `vmovmskpd r32_dst, ymm_src` (VEX.256.66.0F.WIG 50 /r) — extracts bit 63 of all 4 f64 lanes.
pub fn vmovmskpd(a: *CheckedAsm, dst_gpr: Reg, src_ymm: Reg) !void {
    const d: u4 = @backingInt(dst_gpr);
    const s: u4 = @backingInt(src_ymm);
    const v = vex3(d, 0, s, 1, 0, 0, 1, 1);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x50, modrm };
    try a.emitVexBytesWriteGpr(&buf, dst_gpr);
}

pub fn vextractf128(a: *CheckedAsm, dst_xmm: Reg, src_ymm: Reg, lane: u1) !void {
    const d: u4 = @backingInt(dst_xmm);
    const s: u4 = @backingInt(src_ymm);
    const v = vex3(s, 0, d, 3, 0, 0, 1, 1); // 0F 3A, 66, L=1
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(s))) << 3) | @as(u3, @truncate(d));
    const buf = [_]u8{ v[0], v[1], v[2], 0x19, modrm, @as(u8, lane) };
    try a.emitVexBytes(&buf, dst_xmm);
}

pub fn vunpckhpd128(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 0, 0x15, dst, src1, src2);
}

// ---------------------------------------------------------------------------
// 256-bit 64-bit Integer Loads / Stores / Broadcasts / ALU
// ---------------------------------------------------------------------------

pub fn vmovdquLoad(a: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
    try emitVexMem(a, 1, 2, 1, 0x6F, dst, base, disp, dst); // F3 0F 6F
}

pub fn vmovdquStore(a: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
    try emitVexMem(a, 1, 2, 1, 0x7F, src, base, disp, null); // F3 0F 7F
}

pub fn vmovdquLoadSib8(a: *CheckedAsm, dst: Reg, base: Reg, index: Reg, disp: i32) !void {
    try emitVexSib8(a, 1, 2, 1, 0x6F, dst, base, index, disp, dst);
}

pub fn vmovdquStoreSib8(a: *CheckedAsm, base: Reg, index: Reg, disp: i32, src: Reg) !void {
    try emitVexSib8(a, 1, 2, 1, 0x7F, src, base, index, disp, null);
}

pub fn vpbroadcastq(a: *CheckedAsm, dst_ymm: Reg, src_xmm: Reg) !void {
    const d: u4 = @backingInt(dst_ymm);
    const s: u4 = @backingInt(src_xmm);
    const v = vex3(d, 0, s, 2, 0, 0, 1, 1); // 0F 38, 66, L=1
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u3, @truncate(s));
    const buf = [_]u8{ v[0], v[1], v[2], 0x59, modrm };
    try a.emitVexBytes(&buf, dst_ymm);
}

pub fn vpxor256(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xEF, dst, src1, src2);
}

pub fn vpaddq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xD4, dst, src1, src2);
}

pub fn vpaddq128(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 0, 0xD4, dst, src1, src2);
}

pub fn vpsubq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xFB, dst, src1, src2);
}

pub fn vextracti128(a: *CheckedAsm, dst_xmm: Reg, src_ymm: Reg, lane: u1) !void {
    const d: u4 = @backingInt(dst_xmm);
    const s: u4 = @backingInt(src_ymm);
    const v = vex3(s, 0, d, 3, 0, 0, 1, 1); // 0F 3A, 66, L=1
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(s))) << 3) | @as(u3, @truncate(d));
    const buf = [_]u8{ v[0], v[1], v[2], 0x39, modrm, @as(u8, lane) };
    try a.emitVexBytes(&buf, dst_xmm);
}

pub fn vpsrldq128(a: *CheckedAsm, dst: Reg, src: Reg, imm_bytes: u8) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    const v = vex3(0, 0, s, 1, 0, d, 0, 1); // 66 0F 73 /3 ib
    const modrm: u8 = 0xD8 | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x73, modrm, imm_bytes };
    try a.emitVexBytes(&buf, dst);
}

// ---------------------------------------------------------------------------
// 256-bit Bitwise / Variable-Shift / Modular Phase Ops (`bool-array-v1` B4/B5)
// ---------------------------------------------------------------------------

pub fn vpand(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xDB, dst, src1, src2);
}

/// `dst = (~src1) & src2`
pub fn vpandn(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xDF, dst, src1, src2);
}

pub fn vpor(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xEB, dst, src1, src2);
}

pub fn vpcmpeqq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 2, 1, 1, 0x29, dst, src1, src2);
}

pub fn vpaddd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xFE, dst, src1, src2);
}

pub fn vpsubd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xFA, dst, src1, src2);
}

pub fn vpminud(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 2, 1, 1, 0x3B, dst, src1, src2);
}

/// `dst = src << count` (per 64-bit lane, 0 if count >= 64)
pub fn vpsllvq(a: *CheckedAsm, dst: Reg, src: Reg, count: Reg) !void {
    try emitVexRegRegRegW(a, 2, 1, 1, 1, 0x47, dst, src, count);
}

/// `dst = src >> count` (logical per 64-bit lane, 0 if count >= 64)
pub fn vpsrlvq(a: *CheckedAsm, dst: Reg, src: Reg, count: Reg) !void {
    try emitVexRegRegRegW(a, 2, 1, 1, 1, 0x45, dst, src, count);
}

pub fn vpbroadcastd(a: *CheckedAsm, dst_ymm: Reg, src_xmm: Reg) !void {
    const d: u4 = @backingInt(dst_ymm);
    const s: u4 = @backingInt(src_xmm);
    const v = vex3(d, 0, s, 2, 0, 0, 1, 1); // 0F 38, 66, L=1
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x58, modrm };
    try a.emitVexBytes(&buf, dst_ymm);
}

// ---------------------------------------------------------------------------
// Trialed `cross-call-loop-v1` (G1/G2a/G3) General 4-Wide AVX2 DAG Encoders
// ---------------------------------------------------------------------------

pub const FpCmp = enum(u8) {
    eq_oq = 0x00,
    lt_oq = 0x11, // quiet ordered `<` (matches Lua `<` without FP exception)
    le_oq = 0x12, // quiet ordered `<=`
    gt_oq = 0x1e, // quiet ordered `>`
    ge_oq = 0x1d, // quiet ordered `>=`
};

pub fn vmovdqa(a: *CheckedAsm, dst: Reg, src: Reg) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    const v = vex3(d, 0, s, 1, 0, 0, 1, 1); // 66 0F 6F
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x6F, modrm };
    try a.emitVexBytes(&buf, dst);
}

/// `vmovq xmm_dst, r64` (zero-extends upper lanes)
pub fn vmovqFromGpr(a: *CheckedAsm, dst_xmm: Reg, src_gpr: Reg) !void {
    const d: u4 = @backingInt(dst_xmm);
    const s: u4 = @backingInt(src_gpr);
    const v = vex3(d, 0, s, 1, 1, 0, 0, 1); // VEX.128.66.0F.W1 6E /r
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x6E, modrm };
    try a.emitVexBytes(&buf, dst_xmm);
}

/// `vmovq r64_dst, xmm_src`
pub fn vmovqToGpr(a: *CheckedAsm, dst_gpr: Reg, src_xmm: Reg) !void {
    const s: u4 = @backingInt(src_xmm);
    const d: u4 = @backingInt(dst_gpr);
    const v = vex3(s, 0, d, 1, 1, 0, 0, 1); // VEX.128.66.0F.W1 7E /r
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(s))) << 3) | @as(u8, @as(u3, @truncate(d)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x7E, modrm };
    try a.emitVexBytesWriteGpr(&buf, dst_gpr);
}

pub fn vpbroadcastqGpr(a: *CheckedAsm, dst_ymm: Reg, src_gpr: Reg) !void {
    try vmovqFromGpr(a, dst_ymm, src_gpr);
    try vpbroadcastq(a, dst_ymm, dst_ymm);
}

pub fn vpmuldq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 2, 1, 1, 0x28, dst, src1, src2);
}

pub fn vpmuludq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0xF4, dst, src1, src2);
}

fn emitShiftImm256(a: *CheckedAsm, ext: u3, dst: Reg, src: Reg, imm: u8) !void {
    const d: u4 = @backingInt(dst);
    const s: u4 = @backingInt(src);
    const v = vex3(0, 0, s, 1, 0, d, 1, 1); // VEX.256.66.0F.WIG 73 /ext ib
    const modrm: u8 = 0xC0 | (@as(u8, ext) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x73, modrm, imm };
    try a.emitVexBytes(&buf, dst);
}

pub fn vpsrlqImm(a: *CheckedAsm, dst: Reg, src: Reg, imm: u8) !void {
    try emitShiftImm256(a, 2, dst, src, imm);
}

pub fn vpsllqImm(a: *CheckedAsm, dst: Reg, src: Reg, imm: u8) !void {
    try emitShiftImm256(a, 6, dst, src, imm);
}

pub fn vpcmpgtq(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 2, 1, 1, 0x37, dst, src1, src2);
}

pub fn vandpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x54, dst, src1, src2);
}

pub fn vxorpd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 1, 0x57, dst, src1, src2);
}

pub fn vcmppd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg, pred: FpCmp) !void {
    const d: u4 = @backingInt(dst);
    const s1: u4 = @backingInt(src1);
    const s2: u4 = @backingInt(src2);
    const v = vex3(d, 0, s2, 1, 0, s1, 1, 1);
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s2)));
    const buf = [_]u8{ v[0], v[1], v[2], 0xC2, modrm, @backingInt(pred) };
    try a.emitVexBytes(&buf, dst);
}

/// `dst = mask_sign_bit ? src_true : src_false` (exact bit-preserving IEEE-754 select).
pub fn vblendvpd(a: *CheckedAsm, dst: Reg, src_false: Reg, src_true: Reg, mask: Reg) !void {
    const d: u4 = @backingInt(dst);
    const sf: u4 = @backingInt(src_false);
    const st: u4 = @backingInt(src_true);
    const v = vex3(d, 0, st, 3, 0, sf, 1, 1); // VEX.256.66.0F3A.W0 4B /r /is4
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(st)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x4B, modrm, @as(u8, @backingInt(mask)) << 4 };
    try a.emitVexBytes(&buf, dst);
}

pub fn vaddsd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 3, 0, 0x58, dst, src1, src2);
}

pub fn vsubsd(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 3, 0, 0x5C, dst, src1, src2);
}

pub fn vpxor128(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 0, 0xEF, dst, src1, src2);
}

pub fn vunpcklpd128(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg) !void {
    try emitVexRegRegReg(a, 1, 1, 0, 0x14, dst, src1, src2);
}

pub fn vinsertf128(a: *CheckedAsm, dst: Reg, src1: Reg, src2: Reg, lane: u1) !void {
    const d: u4 = @backingInt(dst);
    const s1: u4 = @backingInt(src1);
    const s2: u4 = @backingInt(src2);
    const v = vex3(d, 0, s2, 3, 0, s1, 1, 1); // VEX.256.66.0F3A.W0 18 /r ib
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s2)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x18, modrm, @as(u8, lane) };
    try a.emitVexBytes(&buf, dst);
}

pub fn vcvtsi2sdGpr(a: *CheckedAsm, dst_xmm: Reg, src1_xmm: Reg, src_gpr: Reg) !void {
    const d: u4 = @backingInt(dst_xmm);
    const s1: u4 = @backingInt(src1_xmm);
    const s: u4 = @backingInt(src_gpr);
    const v = vex3(d, 0, s, 1, 1, s1, 0, 3); // VEX.LIG.F2.0F.W1 2A /r
    const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));
    const buf = [_]u8{ v[0], v[1], v[2], 0x2A, modrm };
    try a.emitVexBytes(&buf, dst_xmm);
}

/// Exact 4-wide signed `i64 -> f64` conversion without AVX-512 (`vcvtsi2sd` x 4).
/// Clobbers `rax`, `t1`, `t2`, `t3`; `dst` may alias `src`.
pub fn emitCvtI64ToF64Avx2(a: *CheckedAsm, dst: Reg, src: Reg, t1: Reg, t2: Reg, t3: Reg) !void {
    try vmovqToGpr(a, .rax, src);
    try vcvtsi2sdGpr(a, t1, t1, .rax);
    try vpsrldq128(a, t2, src, 8);
    try vmovqToGpr(a, .rax, t2);
    try vcvtsi2sdGpr(a, t2, t2, .rax);
    try vunpcklpd128(a, t1, t1, t2);

    try vextracti128(a, t3, src, 1);
    try vmovqToGpr(a, .rax, t3);
    try vcvtsi2sdGpr(a, t2, t2, .rax);
    try vpsrldq128(a, t3, t3, 8);
    try vmovqToGpr(a, .rax, t3);
    try vcvtsi2sdGpr(a, t3, t3, .rax);
    try vunpcklpd128(a, t2, t2, t3);

    try vinsertf128(a, dst, t1, t2, 1);
}

/// `dst = a * b (mod 2^64)`. Uses `t1`, `t2` scratch YMMs (distinct from lhs, rhs, dst).
pub fn emitMul64Wrap(a: *CheckedAsm, dst: Reg, lhs: Reg, rhs: Reg, t1: Reg, t2: Reg) !void {
    try vpsrlqImm(a, t1, lhs, 32);
    try vpmuludq(a, t1, t1, rhs);
    try vpsrlqImm(a, t2, rhs, 32);
    try vpmuludq(a, t2, lhs, t2);
    try vpaddq(a, t1, t1, t2);
    try vpsllqImm(a, t1, t1, 32);
    try vpmuludq(a, dst, lhs, rhs);
    try vpaddq(a, dst, dst, t1);
}

/// 4-wide exact unsigned 64x64->64 HIGH product (`mulhi_u64(u, m)`) using 4x `vpmuludq`.
pub fn emitMulHiU64(a: *CheckedAsm, dst: Reg, u: Reg, ml: Reg, mh: Reg, vmask32: Reg, t1: Reg, t2: Reg, t3: Reg, t4: Reg) !void {
    try vpsrlqImm(a, t1, u, 32);
    try vpmuludq(a, t2, u, ml);
    try vpmuludq(a, t3, t1, ml);
    try vpmuludq(a, t4, u, mh);
    try vpmuludq(a, dst, t1, mh);
    try vpsrlqImm(a, t2, t2, 32);
    try vpaddq(a, t2, t3, t2);
    try vpsrlqImm(a, t3, t2, 32);
    try vpaddq(a, dst, dst, t3);
    try vpand(a, t2, t2, vmask32);
    try vpaddq(a, t4, t4, t2);
    try vpsrlqImm(a, t4, t4, 32);
    try vpaddq(a, dst, dst, t4);
}

pub fn emitFloorDivPosAvx2(a: *CheckedAsm, dst: Reg, x_reg: Reg, vzero: Reg, vml: Reg, vmh: Reg, vmask32: Reg, vshift: Reg, s_reg: Reg, t1: Reg, t2: Reg, t3: Reg, t4: Reg) !void {
    try vpcmpgtq(a, s_reg, vzero, x_reg);
    try vpxor256(a, dst, x_reg, s_reg);
    try emitMulHiU64(a, dst, dst, vml, vmh, vmask32, t1, t2, t3, t4);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor256(a, dst, dst, s_reg);
}

pub fn emitFloorDivNegAvx2(a: *CheckedAsm, dst: Reg, x_reg: Reg, vzero: Reg, vml: Reg, vmh: Reg, vmask32: Reg, vshift: Reg, s_reg: Reg, t1: Reg, t2: Reg, t3: Reg, t4: Reg) !void {
    try vpcmpgtq(a, s_reg, x_reg, vzero);
    try vpsubq(a, dst, vzero, x_reg);
    try vpxor256(a, dst, dst, s_reg);
    try emitMulHiU64(a, dst, dst, vml, vmh, vmask32, t1, t2, t3, t4);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor256(a, dst, dst, s_reg);
}

pub fn emitFloorDivPow2PosAvx2(a: *CheckedAsm, dst: Reg, x_reg: Reg, vzero: Reg, vshift: Reg, s_reg: Reg) !void {
    try vpcmpgtq(a, s_reg, vzero, x_reg);
    try vpxor256(a, dst, x_reg, s_reg);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor256(a, dst, dst, s_reg);
}

pub fn emitFloorDivPow2NegAvx2(a: *CheckedAsm, dst: Reg, x_reg: Reg, vzero: Reg, vshift: Reg, s_reg: Reg) !void {
    try vpcmpgtq(a, s_reg, x_reg, vzero);
    try vpsubq(a, dst, vzero, x_reg);
    try vpxor256(a, dst, dst, s_reg);
    try vpsrlvq(a, dst, dst, vshift);
    try vpxor256(a, dst, dst, s_reg);
}

/// Horizontally sum 4 `i64` lanes in `v` into GPR `dst`. Clobbers `t1`, `t2`.
pub fn emitHsumI64(a: *CheckedAsm, dst_gpr: Reg, v: Reg, t1: Reg, t2: Reg) !void {
    try vextracti128(a, t1, v, 1);
    try vpaddq128(a, t1, t1, v);
    try vpsrldq128(a, t2, t1, 8);
    try vpaddq128(a, t1, t1, t2);
    try vmovqToGpr(a, dst_gpr, t1);
}

/// Horizontally XOR 4 `i64` lanes in `v` into GPR `dst`. Clobbers `t1`, `t2`.
pub fn emitHxorI64(a: *CheckedAsm, dst_gpr: Reg, v: Reg, t1: Reg, t2: Reg) !void {
    try vextracti128(a, t1, v, 1);
    try vpxor128(a, t1, t1, v);
    try vpsrldq128(a, t2, t1, 8);
    try vpxor128(a, t1, t1, t2);
    try vmovqToGpr(a, dst_gpr, t1);
}

/// Strictly ordered left-to-right IEEE-754 fold: `acc = (((acc + v[0]) + v[1]) + v[2]) + v[3]`.
pub fn emitOrderedSumFoldF64(a: *CheckedAsm, acc_xmm: Reg, v: Reg, t1: Reg, t2: Reg) !void {
    try vaddsd(a, acc_xmm, acc_xmm, v);
    try vunpckhpd128(a, t1, v, v);
    try vaddsd(a, acc_xmm, acc_xmm, t1);
    try vextractf128(a, t2, v, 1);
    try vaddsd(a, acc_xmm, acc_xmm, t2);
    try vunpckhpd128(a, t1, t2, t2);
    try vaddsd(a, acc_xmm, acc_xmm, t1);
}

/// Strictly ordered left-to-right IEEE-754 subtraction fold: `acc = (((acc - v[0]) - v[1]) - v[2]) - v[3]`.
/// Preserves exact x86-64 NaN sign parity without negating `v` (avoiding `fp_neg` NaN sign flip).
pub fn emitOrderedSubFoldF64(a: *CheckedAsm, acc_xmm: Reg, v: Reg, t1: Reg, t2: Reg) !void {
    try vsubsd(a, acc_xmm, acc_xmm, v);
    try vunpckhpd128(a, t1, v, v);
    try vsubsd(a, acc_xmm, acc_xmm, t1);
    try vextractf128(a, t2, v, 1);
    try vsubsd(a, acc_xmm, acc_xmm, t2);
    try vunpckhpd128(a, t1, t2, t2);
    try vsubsd(a, acc_xmm, acc_xmm, t1);
}

/// `cmp dword ptr [base + idx*1 + disp], imm32` (for 4-byte `.boxed9` tag verification)
pub fn cmpDwordSib1Imm32(a: *CheckedAsm, base: Reg, index: Reg, disp: i32, imm: u32) !void {
    try a.cmpDwordSib1Imm32(base, index, disp, imm);
}

/// `mov dword ptr [base + idx*1 + disp], imm32` (for 4-byte `.boxed9` tag store)
pub fn movDwordSib1Imm32(a: *CheckedAsm, base: Reg, index: Reg, disp: i32, imm: u32) !void {
    try a.movDwordSib1Imm32(base, index, disp, imm);
}
