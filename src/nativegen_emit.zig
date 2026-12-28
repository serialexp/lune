//! Emission helpers for tier-1b native codegen (split from
//! `nativegen.zig`, file-split pass): everything `lower` calls to put
//! bytes in the assembler — Place movers, ALU/shift/compare/float
//! emitters, slot flushes, the parallel move, exit/teardown/ledger/
//! silent-epilogue paths, and the runtime-callout family.

const std = @import("std");
const x64 = @import("x64.zig");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const trace = trace_ir;
const trace_exec = @import("trace_exec.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const arr = @import("array.zig");
const fmath = @import("fmath.zig");
const gc = @import("gc.zig");
const stralloc = @import("stralloc.zig");
const string_mod = @import("string.zig");
const Value = value.Value;
const Reg = x64.Reg;
const Trace = trace_code.TraceCode;

const artifact = @import("nativegen_artifact.zig");
const Kind = artifact.Kind;
const NativeResult = artifact.NativeResult;
const NativeResultLedgerLayout = artifact.NativeResultLedgerLayout;
const SilentSummaryCell = artifact.SilentSummaryCell;
const SilentSiteKind = artifact.SilentSiteKind;
const RET_CONT_SLOTS = artifact.RET_CONT_SLOTS;

const layout = @import("nativegen_layout.zig");
const ArrLayout = layout.ArrLayout;
const TAG_NIL = layout.TAG_NIL;
const TAG_INT = layout.TAG_INT;
const TAG_BOOL = layout.TAG_BOOL;
const TAG_FLOAT = layout.TAG_FLOAT;
const TAG_HEAP = layout.TAG_HEAP;
const VALUE_TAG_OFF = layout.VALUE_TAG_OFF;
const VALUE_PAYLOAD_OFF = layout.VALUE_PAYLOAD_OFF;
const TABLE_TYPE = layout.TABLE_TYPE;
const HEADER_TYPE_OFF = layout.HEADER_TYPE_OFF;
const METATABLE_OFF = layout.METATABLE_OFF;
const STRING_TYPE = layout.STRING_TYPE;
const BOOL_LANE = layout.BOOL_LANE;
const GRID_LANE = layout.GRID_LANE;
const F64_LANE = layout.F64_LANE;
const U8_LANE = layout.U8_LANE;
const VALUE_LANE = layout.VALUE_LANE;
const HASH_SIZE_FROM_HEADER = layout.HASH_SIZE_FROM_HEADER;
const resolveHashCell = layout.resolveHashCell;
const tableLengthRuntime = layout.tableLengthRuntime;
const intLaneWidth = layout.intLaneWidth;

const prove = @import("nativegen_prove.zig");
const isNumKind = prove.isNumKind;
const operandReads = prove.operandReads;

const ngalloc = @import("nativegen_alloc.zig");
const boundary = @import("nativegen_boundary.zig");
const Alloc = ngalloc.Alloc;
const SlotInfo = ngalloc.SlotInfo;
const Place = ngalloc.Place;
const Loc = ngalloc.Loc;
const locToPlace = ngalloc.locToPlace;
const slotHomePlace = ngalloc.slotHomePlace;
const placeOfRef = ngalloc.placeOfRef;
const locEql = ngalloc.locEql;
const regBit = ngalloc.regBit;
const CALLEE_SAVED_MASK = ngalloc.CALLEE_SAVED_MASK;
const XMM_SCRATCH0 = ngalloc.XMM_SCRATCH0;
const XMM_SCRATCH1 = ngalloc.XMM_SCRATCH1;
const BodyCallout = ngalloc.BodyCallout;
const calloutMayCollect = ngalloc.calloutMayCollect;
const isCommutative = ngalloc.isCommutative;
const XMM_ALLOC_ORDER = ngalloc.XMM_ALLOC_ORDER;
const SilentExitMetadata = artifact.SilentExitMetadata;

pub fn placeToReg(a: *x64.Assembler, dst: Reg, src: Place) !void {
    switch (src) {
        .reg => |r| if (r != dst) try a.movRegReg(dst, r),
        .mem => |m| try a.movRegMem(dst, m.base, m.disp),
        .imm => |v| try a.movRegImm32Sx(dst, v),
        // A float konst's raw bits (an 8-byte copy that does not care about kind).
        .fk => |bits| try a.movRegImm64(dst, @bitCast(bits)),
        .xmm => unreachable, // a GP destination never receives a float source
    }
}

pub fn regToPlace(a: *x64.Assembler, dst: Place, src: Reg) !void {
    switch (dst) {
        .reg => |r| if (r != src) try a.movRegReg(r, src),
        .mem => |m| try a.movMemReg(.rsp, m.frameDisp(), src),
        .xmm => unreachable, // a GP source never targets a float home
        .imm, .fk => unreachable, // an immediate is never written
    }
}

/// Ensure a ref's value is in a CPU register usable as a memory *base*, returning
/// that register. A register home is used directly; a spilled home is loaded into
/// `scratch` (rax). Used for the invariant table pointer at each array op.
pub fn refBaseReg(a: *x64.Assembler, alloc: *const Alloc, ref: usize, scratch: Reg) !Reg {
    // A const-key aref: its index is an immediate (the spilled-token load,
    // with the value baked in).
    if (alloc.arefImm(ref)) |k| {
        try a.movRegImm32(scratch, k);
        return scratch;
    }
    switch (placeOfRef(alloc, ref)) {
        .reg => |r| return r,
        .mem => |m| {
            try a.movRegMem(scratch, m.base, m.disp);
            return scratch;
        },
        .imm => |v| {
            try a.movRegImm32Sx(scratch, v);
            return scratch;
        },
        .xmm, .fk => unreachable, // array-path operands are int/ptr, never float
    }
}

/// A constant-key aref's element displacement in a lane of width `w`
/// (`[data + k*w]`). `k <= prove.AREF_IMM_MAX`, so it fits easily.
pub fn arefImmDisp(k: u32, w: u8) i32 {
    return @intCast(@as(i64, k) * w);
}

/// The presence-bitmap qword holding key `k`'s bit, and the bit within it
/// (the immediate `bt`/`bts` forms address one qword only).
pub fn presenceQwordDisp(k: u32) i32 {
    return @intCast((k >> 6) * 8);
}
pub fn presenceBit(k: u32) u6 {
    return @truncate(k);
}

/// [Phase 2] The register holding an invariant array base pointer (`data` or
/// `present`) for the table referenced by `aref_a` (an aref token's table operand).
/// If `analyze` hoisted that field into a dedicated register home, return it directly
/// — no memory traffic. Otherwise fall back to the per-iteration load: fetch the table
/// pointer (its home, or `scratch`) and load `[tbreg + array_base + field]` into
/// `scratch`, returning `scratch`. Either way the returned register is a valid memory
/// base for the subsequent SIB element access. (`len` is a compare operand, handled
/// inline at `guard_bounds`.)
///
/// `at` is the body instruction being lowered, or null on a path that runs
/// elsewhere (an exit stub, an adapter). A body consumer may share its load
/// with the table's other consumers (`Alloc.sharedBase`): the first loads
/// the shared register, the rest read it.
pub const ArrayBaseField = ngalloc.ArrayBaseField;
pub fn arrayFieldReg(a: *x64.Assembler, alloc: *const Alloc, aref_a: usize, field: ArrayBaseField, scratch: Reg, at: ?usize) !Reg {
    const sid = alloc.slot_id_of_ref[aref_a];
    if (sid >= 0) {
        const s = alloc.slots[@intCast(sid)];
        const home: ?Reg = switch (field) {
            .data => s.data_home,
            .present => s.present_home,
        };
        if (home) |r| return r; // hoisted — already in a register, no load
    }
    const fieldoff: i32 = switch (field) {
        .data => ArrLayout.data,
        .present => ArrLayout.present,
    };
    if (at) |i| if (alloc.sharedBase(i, field)) |sb| {
        std.debug.assert(sb.root == aref_a);
        const r = sb.reg.?;
        if (sb.first == i) {
            const tb = try refBaseReg(a, alloc, aref_a, scratch);
            try a.movRegMem(r, tb, ArrLayout.array_base + fieldoff);
        }
        return r;
    };
    const tb = try refBaseReg(a, alloc, aref_a, scratch);
    try a.movRegMem(scratch, tb, ArrLayout.array_base + fieldoff);
    return scratch;
}

/// Like `refBaseReg`, but for a slot's home `Place` (used for the prologue table
/// checks, where the slot is referenced by its home, not an SSA ref).
pub fn refHomeBaseReg(a: *x64.Assembler, s: SlotInfo, scratch: Reg) !Reg {
    switch (slotHomePlace(s)) {
        .reg => |r| return r,
        .mem => |m| {
            try a.movRegMem(scratch, m.base, m.disp);
            return scratch;
        },
        .xmm => unreachable, // only `.ptr`/`.func`/`.native` heap-pointer slots reach here, never float
        .imm, .fk => unreachable, // a slot home is a register or a cell
    }
}

/// Emit `dst <op> src` where `dst` is a register and `src` is a Place — reg→reg ALU
/// or the load-form `op r64, [mem]` when the operand is spilled (avoids staging it
/// through scratch). Only binary arithmetic/bitwise ops reach here.
pub fn emitAluRegPlace(a: *x64.Assembler, op: trace.IrOp, dst: Reg, src: Place) !void {
    switch (src) {
        .reg => |r| switch (op) {
            .add => try a.addRegReg(dst, r),
            .sub => try a.subRegReg(dst, r),
            .mul => try a.imulRegReg(dst, r),
            .band => try a.andRegReg(dst, r),
            .bor => try a.orRegReg(dst, r),
            .bxor => try a.xorRegReg(dst, r),
            else => unreachable,
        },
        .mem => |m| switch (op) {
            .add => try a.addRegMem(dst, m.base, m.disp),
            .sub => try a.subRegMem(dst, m.base, m.disp),
            .mul => try a.imulRegMem(dst, m.base, m.disp),
            .band => try a.andRegMem(dst, m.base, m.disp),
            .bor => try a.orRegMem(dst, m.base, m.disp),
            .bxor => try a.xorRegMem(dst, m.base, m.disp),
            else => unreachable,
        },
        .imm => |v| switch (op) {
            .add => try a.addRegImm32(dst, v),
            .sub => try a.subRegImm32(dst, v),
            .mul => try a.imulRegRegImm32(dst, dst, v),
            .band => try a.andRegImm32(dst, v),
            .bor => try a.orRegImm32(dst, v),
            .bxor => try a.xorRegImm32(dst, v),
            else => unreachable,
        },
        .xmm, .fk => unreachable, // integer ALU never reads a float operand
    }
}

/// Lower a binary ALU op `dst = pa <op> pb` reading operands in place.
///   - register dst: keep `pa` in dst (elided when operand/home-coalesced so `pa==dst`)
///     then `op dst, pb`; a commutative op may instead keep the in-register `pb`.
///   - spilled dst: in-place store form `op [dst], pb_reg` when `pa==dst` (the win-2
///     coalesced home), else stage `a` in rax and write back. imul has no store form,
///     so a spilled in-place `mul` is never produced (analyze keeps such homes in regs).
pub fn emitBinAlu(a: *x64.Assembler, op: trace.IrOp, dst: Place, pa: Place, pb: Place) !void {
    switch (dst) {
        .reg => |R| {
            if (pa == .reg and pa.reg == R) {
                try emitAluRegPlace(a, op, R, pb);
            } else if (isCommutative(op) and pb == .reg and pb.reg == R) {
                try emitAluRegPlace(a, op, R, pa);
            } else if (op == .mul and pa == .reg and pb == .imm) {
                // The three-operand form needs no staging move.
                try a.imulRegRegImm32(R, pa.reg, pb.imm);
            } else if (op == .mul and pa == .imm and pb == .reg) {
                try a.imulRegRegImm32(R, pb.reg, pa.imm);
            } else {
                // R holds neither operand: materialize `a`, then `op R, b`. For
                // non-commutative ops `pb.reg == R` is impossible (a still-live operand
                // keeps its register), so the staging move never clobbers `b`.
                try placeToReg(a, R, pa);
                try emitAluRegPlace(a, op, R, pb);
            }
        },
        .mem => |dm| {
            const D = dm.frameDisp();
            if (Place.eql(pa, dst)) {
                // In-place spilled home (win 2): `op [dst], b`. Load b to rcx if spilled.
                std.debug.assert(op != .mul); // no imul store form
                const src_reg: Reg = switch (pb) {
                    .reg => |r| r,
                    .mem => |bm| blk: {
                        try a.movRegMem(.rcx, bm.base, bm.disp);
                        break :blk .rcx;
                    },
                    .imm => |v| blk: {
                        try a.movRegImm32Sx(.rcx, v);
                        break :blk .rcx;
                    },
                    .xmm, .fk => unreachable,
                };
                switch (op) {
                    .add => try a.addMemReg(.rsp, D, src_reg),
                    .sub => try a.subMemReg(.rsp, D, src_reg),
                    .band => try a.andMemReg(.rsp, D, src_reg),
                    .bor => try a.orMemReg(.rsp, D, src_reg),
                    .bxor => try a.xorMemReg(.rsp, D, src_reg),
                    else => unreachable,
                }
            } else {
                // General spilled dst: compute in rax, write back.
                try placeToReg(a, .rax, pa);
                try emitAluRegPlace(a, op, .rax, pb);
                try a.movMemReg(.rsp, D, .rax);
            }
        },
        .xmm => unreachable, // integer ALU never writes a float home (see emitFloatBinOp)
        .imm, .fk => unreachable, // only a konst is an immediate
    }
}

/// Lower a Lua/mahina shift `dst = pa <shift> pb` (`pb` = the count). Reproduces the
/// FULL operator semantics the oracle (`arith.shiftLeft`/`shiftRight`/`shiftRightArith`)
/// computes, making no assumption that the count is masked: a negative count shifts the
/// other direction, and an out-of-range positive count saturates — to `0` for the
/// logical shifts (`shl`/`shr`), or to the **sign fill** (`-1`/`0`) for the arithmetic
/// right shift (`sar`, the `~>>` operator). x86 `shl/shr/sar reg, cl` honour only the
/// low 6 bits of the count, so the out-of-`[0,63]` cases are handled with an explicit
/// branch bracket rather than a bare hardware shift (which would alias 64→0, 65→1, … and
/// mishandle a negative count). The value works in `W` (the dst register, or rax for a
/// spilled dst); the count lives in cl (rcx, a scratch reg) for the duration. Registers
/// used: `W` + rcx only — no extra temporary — so it fits the cut-2 allocator's two
/// scratch registers no matter how many homes are live.
pub fn emitShift(a: *x64.Assembler, op: trace.IrOp, dst: Place, pa: Place, pb: Place) !void {
    // Working register: the dst register itself, or rax when dst is spilled.
    const W: Reg = switch (dst) {
        .reg => |R| R,
        .mem => .rax,
        .xmm => unreachable, // a shift result is int, never a float home
        .imm, .fk => unreachable, // only a konst is an immediate
    };
    // A constant count decides every leg below at compile time.
    if (pb == .imm) {
        if (!(pa == .reg and pa.reg == W)) try placeToReg(a, W, pa);
        try emitShiftImm(a, op, W, pb.imm);
        if (dst == .mem) try a.movMemReg(.rsp, dst.mem.frameDisp(), W);
        return;
    }
    // Load the count into rcx FIRST: pb's home may coincide with the dst register (the
    // linear scan can reuse a dying operand's reg as the result home), so reading the
    // count before W is overwritten with the value avoids clobbering it. (rcx is a
    // reserved scratch, never an operand home, so this never clobbers pa.)
    try placeToReg(a, .rcx, pb);
    // Then the value into W (the mov elides when pa is already in W).
    if (!(pa == .reg and pa.reg == W)) try placeToReg(a, W, pa);

    const neg_lbl = try a.label();
    const zero_lbl = try a.label();
    const done_lbl = try a.label();
    // sar's positive-overflow leg broadcasts the sign bit instead of zeroing; only
    // referenced/bound on the `.sar` path.
    const sign_lbl = if (op == .sar) try a.label() else undefined;

    // count < 0 → reverse-direction branch.
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.s, neg_lbl);
    // count >= 64 → out of range. Logical shifts yield 0; arithmetic right shift
    // saturates to the sign fill (`sar W, 63`).
    try a.cmpRegImm32(.rcx, 64);
    if (op == .sar) try a.jcc(.ae, sign_lbl) else try a.jcc(.ae, zero_lbl);
    // 0 <= count < 64 → the op's primary direction.
    switch (op) {
        .shl => try a.shlRegCl(W),
        .shr => try a.shrRegCl(W),
        .sar => try a.sarRegCl(W),
        else => unreachable,
    }
    try a.jmp(done_lbl);

    a.bind(neg_lbl);
    // magnitude = -count; an out-of-range magnitude (incl. INT64_MIN, whose negation
    // stays INT64_MIN — huge as unsigned) → result 0 (the reverse is always logical).
    try a.negReg(.rcx);
    try a.cmpRegImm32(.rcx, 64);
    try a.jcc(.ae, zero_lbl);
    // Reverse direction by the magnitude (`x << -n` == `x >> n`; for sar the reverse is
    // a logical left, exactly as for shr).
    if (op == .shl) try a.shrRegCl(W) else try a.shlRegCl(W);
    try a.jmp(done_lbl);

    a.bind(zero_lbl);
    try a.xorRegReg(W, W);
    if (op == .sar) {
        // zero_lbl falls through to done unless sar's sign leg follows; jump past it.
        try a.jmp(done_lbl);
        a.bind(sign_lbl);
        try a.sarRegImm8(W, 63); // broadcast bit 63 → all-ones (-1) or all-zeros (0)
    }

    a.bind(done_lbl);
    // Spilled dst: write the computed value back to its stack home.
    if (dst == .mem) try a.movMemReg(.rsp, dst.mem.frameDisp(), W);
}

/// `emitShift`'s legs for a count known at compile time, applied to `W`.
fn emitShiftImm(a: *x64.Assembler, op: trace.IrOp, W: Reg, count: i32) !void {
    if (count >= 0) {
        if (count < 64) {
            const c: u8 = @intCast(count);
            switch (op) {
                .shl => try a.shlRegImm8(W, c),
                .shr => try a.shrRegImm8(W, c),
                .sar => try a.sarRegImm8(W, c),
                else => unreachable,
            }
        } else if (op == .sar) {
            try a.sarRegImm8(W, 63); // the sign fill
        } else {
            try a.xorRegReg(W, W);
        }
        return;
    }
    // A negative count shifts the other way by its magnitude, always logically.
    const m: i64 = -@as(i64, count);
    if (m >= 64) return a.xorRegReg(W, W);
    const c: u8 = @intCast(m);
    if (op == .shl) try a.shrRegImm8(W, c) else try a.shlRegImm8(W, c);
}

/// The condition the flags satisfy after `emitCompareFlags` exactly when
/// compare `op` holds, for operands of kind `kind` (the compare's `a`). A
/// float `==`/`~=` has none (its NaN rule reads ZF and PF), so it is never
/// lowered to flags alone (`ngalloc.isFlagsCompare`).
pub fn compareCond(op: trace.IrOp, kind: Kind) x64.Cond {
    if (kind == .float) return switch (op) {
        // `ucomisd rhs, lhs`: CF==0 && ZF==0 is rhs > lhs; a NaN sets CF.
        .lt => .a,
        .le => .ae,
        else => unreachable,
    };
    return switch (op) {
        .eq => .e,
        .ne => .ne,
        .lt => .l,
        .le => .le,
        .ult => .b,
        else => unreachable,
    };
}

/// The condition that holds exactly when `cc` does not.
pub fn invertCond(cc: x64.Cond) x64.Cond {
    // x86 pairs every condition with its negation in the low bit.
    return @enumFromInt(@intFromEnum(cc) ^ 1);
}

/// Set the flags for compare `op` over operands of kind `kind` without
/// materializing the bool; `compareCond(op, kind)` reads them. The guard
/// after a flags compare (`Loc.flags`) branches on them directly.
pub fn emitCompareFlags(a: *x64.Assembler, op: trace.IrOp, ka: Kind, kb: Kind, pa: Place, pb: Place) !void {
    if (ka == .float or kb == .float) {
        std.debug.assert(op == .lt or op == .le);
        try ucomisdPlaces(a, pb, kb, pa, ka); // rhs ? lhs
    } else if (ka == .ptr or ka == .heap) {
        try heapCompareFlags(a, pa, pb);
    } else {
        try intCompareFlags(a, pa, pb);
    }
}

/// `cmp pa, pb` over two int-like operands read in place. Needs a register on
/// the left of `cmp`; stages `a` through rax only when it is spilled.
fn intCompareFlags(a: *x64.Assembler, pa: Place, pb: Place) !void {
    const lhs: Reg = switch (pa) {
        .reg => |r| r,
        .mem => |m| blk: {
            try a.movRegMem(.rax, m.base, m.disp);
            break :blk .rax;
        },
        .imm => |v| blk: {
            try a.movRegImm32Sx(.rax, v);
            break :blk .rax;
        },
        .xmm, .fk => unreachable, // F1 admits only int compare operands (float compare is F2)
    };
    switch (pb) {
        .reg => |r| try a.cmpRegReg(lhs, r),
        .mem => |m| try a.cmpRegMem(lhs, m.base, m.disp),
        .imm => |v| try a.cmpRegImm32(lhs, v),
        .xmm, .fk => unreachable, // F1 admits only int compare operands (float compare is F2)
    }
}

/// Materialize condition `cc` as a 0/1 bool in `dst` (setcc+movzx).
fn condToPlace(a: *x64.Assembler, cc: x64.Cond, dst: Place) !void {
    switch (dst) {
        .reg => |R| {
            try a.setcc(cc, R);
            try a.movzxRegReg8(R, R); // zero-extend the 0/1 byte to the full register
        },
        .mem => |m| {
            try a.setcc(cc, .rax);
            try a.movzxRegReg8(.rax, .rax);
            try a.movMemReg(.rsp, m.frameDisp(), .rax);
        },
        .xmm => unreachable, // a comparison result is a bool, never homed in an XMM
        .imm, .fk => unreachable, // only a konst is an immediate
    }
}

/// Lower a comparison `dst = pa <cc> pb` reading operands in place. The Bool
/// result lands in `dst` via setcc+movzx.
pub fn emitCompare(a: *x64.Assembler, op: trace.IrOp, dst: Place, pa: Place, pb: Place) !void {
    try intCompareFlags(a, pa, pb);
    try condToPlace(a, compareCond(op, .int), dst);
}

/// Lower heap-reference equality by stable `GcHeader.id`. Process-address
/// equality is not mahina identity: keyframe restore deliberately rebuilds the
/// graph at new addresses while preserving IDs. Both operand kinds (`.ptr` and
/// `.heap`) hold a non-null raw `*GcHeader` in a GP home.
pub fn emitHeapCompare(a: *x64.Assembler, op: trace.IrOp, dst: Place, pa: Place, pb: Place) !void {
    std.debug.assert(op == .eq or op == .ne);
    try heapCompareFlags(a, pa, pb);
    try condToPlace(a, compareCond(op, .heap), dst);
}

fn heapCompareFlags(a: *x64.Assembler, pa: Place, pb: Place) !void {
    try placeToReg(a, .rax, pa);
    try a.movRegMem32(.rax, .rax, layout.GCHEADER_ID_OFF);
    try placeToReg(a, .rcx, pb);
    try a.movRegMem32(.rcx, .rcx, layout.GCHEADER_ID_OFF);
    try a.cmpRegReg(.rax, .rcx);
}

/// Lower a float comparison `dst = pa <cc> pb` (both operands proven `.float`; mixed
/// int/float compares bail in proveKinds). Stages operands into xmm0/xmm1, runs
/// `ucomisd`, and combines the NaN-aware flags into a clean 0/1 bool in rax, then to
/// `dst`. `ucomisd` sets only ZF/PF/CF (PF=1 ⇔ unordered/NaN); SF/OF are untouched, so
/// the unsigned-style conds (a/ae) + p/np are the correct readouts. Semantics mirror
/// `value.compareNumeric` for two f64s: a NaN operand makes lt/le/eq false and ne true.
///
/// [review] `ucomisd` (not `comisd`) is deliberate: it raises the invalid-operand flag
/// only for a *signaling* NaN, never a quiet one. The oracle short-circuits
/// `isNan(x) or isNan(y)`, so a qNaN lhs + sNaN rhs makes native touch the sNaN (setting
/// MXCSR.IE) where the oracle would not. This never diverges the boolean *result* — and
/// it is unobservable in mahina anyway: FP exceptions are masked (SysV default), there is
/// no MXCSR/feenableexcept seam, and a signaling NaN is unreachable from Lua source
/// (0.0/0.0 yields a quiet NaN; there is no sNaN literal).
pub fn emitFloatCompare(a: *x64.Assembler, op: trace.IrOp, dst: Place, ka: Kind, kb: Kind, pa: Place, pb: Place) !void {
    switch (op) {
        // a < b: compare (rhs ? lhs); `seta` = CF==0 && ZF==0 = rhs>lhs = a<b. A NaN
        // sets CF=1 → seta=0 (false), as required.
        .lt => {
            try ucomisdPlaces(a, pb, kb, pa, ka);
            try a.setcc(.a, .rax);
            try a.movzxRegReg8(.rax, .rax);
        },
        // a <= b: `setae` = CF==0 = rhs>=lhs = a<=b. NaN sets CF=1 → 0 (false).
        .le => {
            try ucomisdPlaces(a, pb, kb, pa, ka);
            try a.setcc(.ae, .rax);
            try a.movzxRegReg8(.rax, .rax);
        },
        // a == b, NaN→false: ordered (np) AND equal (ZF). On NaN, ZF=1 but PF=1 → np=0.
        // Equality is symmetric, so the operand order is free.
        .eq => {
            try ucomisdPlaces(a, pa, ka, pb, kb);
            try a.setcc(.e, .rax); // ZF: equal OR unordered
            try a.setcc(.np, .rcx); // ordered (not-parity)
            try a.movzxRegReg8(.rax, .rax);
            try a.movzxRegReg8(.rcx, .rcx);
            try a.andRegReg(.rax, .rcx);
        },
        // a != b, NaN→true: unordered (p) OR not-equal (!ZF). On NaN, ZF=1 → setne=0 but PF=1 → p=1.
        .ne => {
            try ucomisdPlaces(a, pa, ka, pb, kb);
            try a.setcc(.ne, .rax); // !ZF
            try a.setcc(.p, .rcx); // unordered (parity)
            try a.movzxRegReg8(.rax, .rax);
            try a.movzxRegReg8(.rcx, .rcx);
            try a.orRegReg(.rax, .rcx);
        },
        else => unreachable,
    }
    try regToPlace(a, dst, .rax);
}

/// Materialize a numeric operand into a scratch XMM (`dst_xmm`). A `.float` operand is
/// moved with `movsd`; an `.int` operand is promoted with `cvtsi2sd` (round-to-nearest,
/// bit-matching `@floatFromInt` in the strict-FP oracle). Operand homes are XMM/spill
/// (float) or GP/spill (int) — never the cross combination.
pub fn floatOperandToXmm(a: *x64.Assembler, dst_xmm: Reg, place: Place, kind: Kind) !void {
    switch (kind) {
        .float => switch (place) {
            .xmm => |x| if (x != dst_xmm) try a.movapsRegReg(dst_xmm, x),
            .mem => |m| try a.movsdRegMem(dst_xmm, m.base, m.disp),
            // A pool konst; +0.0 is the zeroing idiom instead of a load.
            .fk => |bits| if (bits == 0)
                try a.xorpsRegReg(dst_xmm, dst_xmm)
            else
                try a.movsdRegRip(dst_xmm, try a.constF64(bits)),
            .reg => unreachable, // a float never lives in a GP register
            .imm => unreachable, // an immediate is an int konst
        },
        .int => switch (place) {
            .reg => |r| try intToXmm(a, dst_xmm, .{ .reg = r }),
            .mem => |m| try intToXmm(a, dst_xmm, .{ .mem = m }),
            .xmm, .fk => unreachable, // an int never lives in an XMM register or the float pool
            .imm => |v| {
                if (v == 0) {
                    try a.xorpsRegReg(dst_xmm, dst_xmm);
                } else {
                    try a.movRegImm32Sx(.rax, v);
                    try intToXmm(a, dst_xmm, .{ .reg = .rax });
                }
            },
        },
        else => unreachable, // proveKinds admits only int/float operands to a float op
    }
}

/// An int source for `intToXmm`: a GP register or a spill/slab cell.
pub const IntSrc = union(enum) { reg: Reg, mem: Place.Mem };

/// `dst_xmm = (f64)src`. `cvtsi2sd` only writes the low lane, so on its own it
/// reads `dst_xmm` and waits for whatever last wrote it; `xorps dst, dst` first
/// is the zeroing idiom that cuts that false dependency (LuaJIT,
/// `lj_asm_x86.h` asm_conv: "Avoid partial register stall"). Every int→float
/// promotion goes through here.
pub fn intToXmm(a: *x64.Assembler, dst_xmm: Reg, src: IntSrc) !void {
    try a.xorpsRegReg(dst_xmm, dst_xmm);
    switch (src) {
        .reg => |r| try a.cvtsi2sdRegReg(dst_xmm, r),
        .mem => |m| try a.cvtsi2sdRegMem(dst_xmm, m.base, m.disp),
    }
}

/// A register holding numeric operand `place` as a double: the operand's own XMM
/// home when it is a float there (read in place, no copy), else `scratch` after
/// `floatOperandToXmm` loads or promotes it.
fn floatOperandReg(a: *x64.Assembler, scratch: Reg, place: Place, kind: Kind) !Reg {
    if (kind == .float and place == .xmm) return place.xmm;
    try floatOperandToXmm(a, scratch, place, kind);
    return scratch;
}

/// `ucomisd lhs, rhs` over two numeric operands, each read in place where it can
/// be: `lhs` from its XMM home (else xmm0), `rhs` from its XMM home or memory
/// cell or the constant pool (else promoted into xmm1). Sets ZF/PF/CF for the caller's `setcc`/`jcc`.
fn ucomisdPlaces(a: *x64.Assembler, lhs: Place, kl: Kind, rhs: Place, kr: Kind) !void {
    const l = try floatOperandReg(a, XMM_SCRATCH0, lhs, kl);
    if (kr == .float and rhs == .mem) {
        try a.ucomisdRegMem(l, rhs.mem.base, rhs.mem.disp);
    } else if (rhs == .fk) {
        try a.ucomisdRegRip(l, try a.constF64(rhs.fk));
    } else {
        try a.ucomisdRegReg(l, try floatOperandReg(a, XMM_SCRATCH1, rhs, kr));
    }
}

/// Lower a float binary op `dst = pa <op> pb` as a two-address SSE op, the way
/// LuaJIT's `asm_fparith` does: the result is computed in `dst`'s own XMM register
/// (or xmm0 when `dst` is a spill cell), `pa` is copied there first, and `pb` is
/// read in place — straight from its XMM home, memory cell or (a float konst) the
/// constant pool, with only an int
/// operand promoted through xmm1. The one placement that cannot work in `dst` is
/// `pb` living in `dst`'s register while `pa` does not (the copy of `pa` would
/// clobber it): a commutative op swaps its operands, `sub`/`div` work in xmm0.
/// xmm0/xmm1 are never homes, so neither can alias an operand.
pub fn emitFloatBinOp(a: *x64.Assembler, op: trace.IrOp, dst: Place, pa_in: Place, ka_in: Kind, pb_in: Place, kb_in: Kind) !void {
    var pa = pa_in;
    var ka = ka_in;
    var pb = pb_in;
    var kb = kb_in;
    const commutative = op == .add or op == .mul;
    // A pool konst is read in place as `pb`, so a commutative op moves one on
    // the left there: `2.0 * k` promotes `k` into the work register and
    // multiplies by the pool cell, instead of loading 2.0 and staging `k`.
    if (commutative and pa == .fk and pb != .fk) {
        std.mem.swap(Place, &pa, &pb);
        std.mem.swap(Kind, &ka, &kb);
    }
    const work: Reg = switch (dst) {
        .xmm => |d| blk: {
            const b_in_d = kb == .float and pb == .xmm and pb.xmm == d;
            const a_in_d = ka == .float and pa == .xmm and pa.xmm == d;
            if (!b_in_d or a_in_d) break :blk d;
            if (commutative) {
                std.mem.swap(Place, &pa, &pb);
                std.mem.swap(Kind, &ka, &kb);
                break :blk d;
            }
            break :blk XMM_SCRATCH0;
        },
        .mem => XMM_SCRATCH0,
        .reg, .imm, .fk => unreachable, // a float result never homes in a GP register
    };
    try floatOperandToXmm(a, work, pa, ka);
    if (kb == .float and pb == .mem) {
        const m = pb.mem;
        switch (op) {
            .add => try a.addsdRegMem(work, m.base, m.disp),
            .sub => try a.subsdRegMem(work, m.base, m.disp),
            .mul => try a.mulsdRegMem(work, m.base, m.disp),
            .div => try a.divsdRegMem(work, m.base, m.disp),
            else => unreachable,
        }
    } else if (pb == .fk) {
        const k = try a.constF64(pb.fk);
        switch (op) {
            .add => try a.addsdRegRip(work, k),
            .sub => try a.subsdRegRip(work, k),
            .mul => try a.mulsdRegRip(work, k),
            .div => try a.divsdRegRip(work, k),
            else => unreachable,
        }
    } else {
        const rb = try floatOperandReg(a, XMM_SCRATCH1, pb, kb);
        switch (op) {
            .add => try a.addsdRegReg(work, rb),
            .sub => try a.subsdRegReg(work, rb),
            .mul => try a.mulsdRegReg(work, rb),
            .div => try a.divsdRegReg(work, rb),
            else => unreachable,
        }
    }
    switch (dst) {
        .xmm => |x| if (x != work) try a.movapsRegReg(x, work),
        .mem => |m| try a.movsdMemReg(.rsp, m.frameDisp(), work),
        .reg, .imm, .fk => unreachable,
    }
}

/// Doc 63 (register pressure, item 3): at `body_entry`, store each ABI
/// register the trace gave to body values (`Alloc.abi_cell`) to its frame
/// cell. Every entry passes here before any body value is written.
pub fn emitAbiPark(a: *x64.Assembler, alloc: *const Alloc) !void {
    for (std.enums.values(ngalloc.AbiValue)) |v| {
        if (alloc.abiDisp(v)) |d| try a.movMemReg(.rsp, d, v.reg());
    }
}

/// The head of every exit stub: save each given-up ABI register a value
/// some exit reads may be in to its shadow cell, then reload every given-up
/// one from its cell, so all code after it (the flushes, the ledger,
/// adapters, a linked handoff, the trampoline) sees the ABI it always did,
/// and reads those values in the shadows (`Alloc.exitView`).
pub fn emitAbiRestore(a: *x64.Assembler, alloc: *const Alloc) !void {
    for (std.enums.values(ngalloc.AbiValue)) |v| {
        if (alloc.shadowDisp(v)) |d| try a.movMemReg(.rsp, d, v.reg());
    }
    for (std.enums.values(ngalloc.AbiValue)) |v| {
        if (alloc.abiDisp(v)) |d| try a.movRegMem(v.reg(), .rsp, d);
    }
}

/// A register holding ABI value `v` for a body read: its own while the trace
/// keeps it, else `scratch`, loaded from its cell. Only a run-once reader
/// meets a given-up one (`AbiEvict` keeps it when the loop reads it).
pub fn abiBase(a: *x64.Assembler, alloc: *const Alloc, v: ngalloc.AbiValue, scratch: Reg) !Reg {
    const d = alloc.abiDisp(v) orelse return v.reg();
    try a.movRegMem(scratch, .rsp, d);
    return scratch;
}

/// Flush one slot's `Value` into the SoA register file: the 1-byte tag into
/// `tags[slot]` (rdi, scale-1) and the 8 payload bytes into `payloads[slot]` (rsi,
/// scale-8). The tag is written with a single-byte store (NOT the old 4-byte
/// `movMemImm32`, which under SoA would clobber the next three slots' tag bytes).
/// The payload source is a `Place`: a GP reg / spill cell raw-copies the 8 bytes
/// (int/bool); an XMM home stores the double with `movsd` (float). rax is the
/// scratch for a spilled payload.
pub fn boxedTagSpill(t: *const Trace, kinds: []const Kind, alloc: *const Alloc, ref: usize) !u32 {
    if (ref >= t.instrs.len or kinds[ref] != .boxed or t.instrs[ref].op != .slot_load) return error.Unsupported;
    var ordinal: u32 = 0;
    for (kinds[0..ref]) |kind| if (kind == .boxed) {
        ordinal += 1;
    };
    return alloc.spill_count + ordinal;
}

pub fn snapshotBoxedTags(a: *x64.Assembler, t: *const Trace, kinds: []const Kind, alloc: *const Alloc) !void {
    // Snapshot every admitted boxed source before *any* destination tag store:
    // phi writes are parallel, and reading tags during a swap/cycle would pair a
    // preserved payload with an already-overwritten tag.
    for (kinds, 0..) |kind, ref| {
        if (kind != .boxed) continue;
        const spill = try boxedTagSpill(t, kinds, alloc, ref);
        try a.movzxRegMem8(.rax, .rdi, t.instrs[ref].aux);
        try a.movMemReg(.rsp, @as(i32, @intCast(spill)) * 8, .rax);
    }
}

pub fn flushBoxedSlot(a: *x64.Assembler, dst_slot: i32, tag_spill: u32, payload: Place) !void {
    // Payload was loaded into its ordinary GP/spill home. The independent tag
    // came from the actual phi source and was snapshotted before destination
    // mutation, so write-only destinations and arbitrary parallel copies work.
    try a.movzxRegMem8(.rax, .rsp, @as(i32, @intCast(tag_spill)) * 8);
    try a.movByteMemReg(.rdi, dst_slot, .rax);
    const poff: i32 = dst_slot * 8;
    switch (payload) {
        .reg => |r| {
            // Never a base: a trace that flushes slots in its body keeps
            // rdi/rsi, and exit code reads given-up ones in their shadows.
            std.debug.assert(r != .rdi and r != .rsi);
            try a.movMemReg(.rsi, poff, r);
        },
        .mem => |m| {
            try a.movRegMem(.rax, m.base, m.disp);
            try a.movMemReg(.rsi, poff, .rax);
        },
        .imm => |v| try a.movMemImm32(.rsi, poff, v),
        .fk => |bits| {
            try a.movRegImm64(.rax, @bitCast(bits));
            try a.movMemReg(.rsi, poff, .rax);
        },
        .xmm => unreachable,
    }
}

pub fn flushSlot(a: *x64.Assembler, slot: i32, kind: Kind, payload: Place) !void {
    const tag = boundary.flushTag(kind);
    const poff: i32 = slot * 8;
    try a.movByteMemImm(.rdi, slot, tag);
    switch (payload) {
        .reg => |r| {
            // Never a base: a trace that flushes slots in its body keeps
            // rdi/rsi, and exit code reads given-up ones in their shadows.
            std.debug.assert(r != .rdi and r != .rsi);
            try a.movMemReg(.rsi, poff, r);
        },
        .xmm => |x| try a.movsdMemReg(.rsi, poff, x),
        .mem => |m| {
            try a.movRegMem(.rax, m.base, m.disp);
            try a.movMemReg(.rsi, poff, .rax);
        },
        .imm => |v| try a.movMemImm32(.rsi, poff, v),
        .fk => |bits| {
            try a.movRegImm64(.rax, @bitCast(bits));
            try a.movMemReg(.rsi, poff, .rax);
        },
    }
}

/// `dst <- src` between two Places. A mem→mem move routes through rax (raw 8 bytes —
/// kind-agnostic, so it serves int and float spill cells alike). A parallel-move cycle is
/// always single-class (a move connects xmm↔xmm/mem or reg↔reg/mem, never xmm↔reg — see
/// `analyze`), so the float/int endpoint combinations below are the only ones that occur.
pub fn movePlace(a: *x64.Assembler, dst: Place, src: Place) !void {
    if (Place.eql(dst, src)) return;
    switch (dst) {
        .reg => |r| try placeToReg(a, r, src),
        .xmm => |dx| switch (src) {
            .xmm => |sx| try a.movapsRegReg(dx, sx),
            .mem => |sm| try a.movsdRegMem(dx, sm.base, sm.disp),
            .fk => try floatOperandToXmm(a, dx, src, .float),
            .reg => unreachable, // a float src never lives in a GP register
            .imm => unreachable, // an immediate is an int konst
        },
        .mem => |dm| switch (src) {
            .reg => |sr| try a.movMemReg(.rsp, dm.frameDisp(), sr),
            .xmm => |sx| try a.movsdMemReg(.rsp, dm.frameDisp(), sx),
            .mem => |sm| {
                try a.movRegMem(.rax, sm.base, sm.disp);
                try a.movMemReg(.rsp, dm.frameDisp(), .rax);
            },
            .imm => |v| try a.movMemImm32(.rsp, dm.frameDisp(), v),
            .fk => |bits| {
                try a.movRegImm64(.rax, @bitCast(bits));
                try a.movMemReg(.rsp, dm.frameDisp(), .rax);
            },
        },
        .imm, .fk => unreachable, // an immediate is never written
    }
}

/// One PHI back-edge move. `is_float` records the carried slot's class so the cycle
/// breaker picks the matching scratch (xmm1 for float, rcx for int) — needed because a
/// `.mem` (spill) endpoint alone does not reveal the value's class.
pub const Move = struct { dst: Place, src: Place, is_float: bool = false };

/// Emit a parallel move (the back-edge PHI shuffle): all `dst <- src` happen as if
/// simultaneously. Acyclic moves go first (Kahn); each remaining disjoint cycle is
/// broken with rcx (saving the cycle's start value), fully, before the next. rax is
/// the mem↔mem scratch inside `movePlace`; the two never collide.
pub fn emitParallelMove(a: *x64.Assembler, moves: []Move, done: []bool) !void {
    @memset(done, false);
    var left = moves.len;

    var progress = true;
    while (progress and left > 0) {
        progress = false;
        for (moves, 0..) |m, i| {
            if (done[i]) continue;
            var blocked = false;
            for (moves, 0..) |o, j| {
                if (done[j] or j == i) continue;
                if (Place.eql(o.src, m.dst)) {
                    blocked = true;
                    break;
                }
            }
            if (blocked) continue;
            try movePlace(a, m.dst, m.src);
            done[i] = true;
            left -= 1;
            progress = true;
        }
    }

    for (moves, 0..) |_, start| {
        if (done[start]) continue;
        // Save the cycle's start value in a scratch matching the cycle's class (a cycle
        // is wholly int or wholly float). float → xmm1 (movsd), int → rcx (raw bytes,
        // works for both reg and spill endpoints).
        const fcycle = moves[start].is_float;
        if (fcycle) {
            switch (moves[start].dst) {
                .xmm => |x| try a.movapsRegReg(XMM_SCRATCH1, x),
                .mem => |dm| try a.movsdRegMem(XMM_SCRATCH1, dm.base, dm.disp),
                .reg, .imm, .fk => unreachable,
            }
        } else {
            try placeToReg(a, .rcx, moves[start].dst);
        }
        var cur = start;
        while (true) {
            const m = moves[cur];
            done[cur] = true;
            left -= 1;
            var nxt: ?usize = null;
            for (moves, 0..) |o, j| {
                if (done[j]) continue;
                if (Place.eql(o.dst, m.src)) {
                    nxt = j;
                    break;
                }
            }
            if (nxt) |j| {
                try movePlace(a, m.dst, m.src);
                cur = j;
            } else {
                // m.src is the (clobbered) cycle start; restore from the saved scratch.
                if (fcycle) {
                    switch (m.dst) {
                        .xmm => |x| try a.movapsRegReg(x, XMM_SCRATCH1),
                        .mem => |dm| try a.movsdMemReg(.rsp, dm.frameDisp(), XMM_SCRATCH1),
                        .reg, .imm, .fk => unreachable,
                    }
                } else {
                    try regToPlace(a, m.dst, .rcx);
                }
                break;
            }
        }
    }
    std.debug.assert(left == 0);
}

/// Restore the stack/callee-saved state and return. Self-framed epilogue.
pub fn emitTeardown(a: *x64.Assembler, frame: i32, callee: []const Reg) !void {
    if (frame > 0) try a.addRegImm32(.rsp, frame);
    var k = callee.len;
    while (k > 0) {
        k -= 1;
        try a.pop(callee[k]);
    }
    try a.pop(.rbx);
    try a.ret();
}

/// Emit a trace's return path. Self-framed (`shared_exit == null`, test path): tear
/// down the per-trace frame + callee-saved and `ret`. Frameless (`shared_exit` set,
/// production path): the shared trampoline owns the frame, so just leave to its
/// teardown. rax is dead scratch at every exit site (the slot flush + result writes
/// are already done), so it is free to hold the target address.
///
/// `slot_addr` (doc 17 Increment 2.3) is the absolute address of this exit's link
/// slot when the exit is *chainable* (the `.link` terminal / a linked-loop-done
/// stub). When set (frameless only), the exit becomes an indirect
/// `movabs rax, slot_addr; jmp qword [rax]` — the slot holds `shared_exit` by default
/// (byte-identical to the direct jump) and a child body entry once `driveChain` arms
/// it. When null, the exit jumps directly to `shared_exit` as in 2.1 (used by the
/// non-chainable `deopt_exit` fallback and `prologue_fail`).
pub fn emitReturn(a: *x64.Assembler, frame: i32, callee: []const Reg, shared_exit: ?usize, trace_id: u32, slot_addr: ?usize) !void {
    // P-B (doc 17): stamp the final trace's stable id into the result. rdx still holds
    // the *NativeResult at every exit site (it is reserved for the whole body). Baked
    // as an imm32 (the trace's own id here; a linked child overwrites it in 2.3).
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
    if (shared_exit) |se| {
        if (slot_addr) |sa| {
            // Indirect through the link slot: load the slot's current target VALUE
            // (default `shared_exit`, or an armed child body entry) into rax, apply the
            // 2.3c-2c forced-yield cap (redirects an armed dispatch to `shared_exit` when
            // the ledger is full), then jump. Loading the value (vs. the old `jmp [slot]`
            // through memory) is what lets the cap inspect and, if needed, override it.
            try a.movRegImm64(.rax, @bitCast(@as(u64, sa)));
            try a.movRegMem(.rax, .rax, 0);
            try emitForcedYieldCheck(a, se);
            try a.jmpReg(.rax);
        } else {
            try a.movRegImm64(.rax, @bitCast(@as(u64, se)));
            try a.jmpReg(.rax);
        }
    } else {
        try emitTeardown(a, frame, callee);
    }
}

/// Absolute address of the link slot for IR instruction `idx`, or null when there is
/// no slot table (self-framed test page). Baked into the exit as an imm64 so the
/// `jmp qword [rax]` reaches the slot regardless of where the heap array lives.
pub fn slotAddr(slots: []usize, idx: usize) ?usize {
    if (slots.len == 0) return null;
    return @intFromPtr(&slots[idx]);
}

/// 2.3c-2a (doc 17): append one per-transition entry to `NativeResult`'s ledger at
/// index `ledger_len`, then bump the length — the mechanism that lets a fused native
/// span (`C→I→C→…` chained under the shared frame) recover the HIDDEN intermediate
/// exits its single returned `NativeResult` would otherwise drop. Records the cumulative
/// `rbx` counter (`ledger_cum`, scale-8) plus `trace_id` (imm) and the already-in-memory
/// `exit_instr` / `exit_reason` (scale-4 parallel arrays). EVERY exit site calls this
/// AFTER it has written `NativeResult.exit_instr` and `NativeResult.exit_reason` (so the
/// reads below see THIS exit's values — `exit_reason` stays the wrapper-init `.normal`
/// at every site except `prologue_fail`, which writes it first, and `prologue_fail` is
/// terminal so it never rides mid-span) and BEFORE it dispatches (so a chain-source exit
/// records itself before jumping into the child). Clobbers rax (index) and rcx (staging)
/// — both dead scratch at every exit; rbx is the live cumulative counter, rdx the
/// `*NativeResult`.
///
/// Bounds-guarded: when the ledger is at `LEDGER_CAP` the entry is DROPPED (span
/// continues). That is inert while nothing forms a native cycle — 2.3c-2a/b spans are a
/// handful of hops, far below the cap — and 2.3c-2c replaces the drop at chain-SOURCE
/// sites with a forced yield to `shared_exit` so a closed cycle can never silently lose
/// a hop.
pub fn emitLedgerAppend(a: *x64.Assembler, trace_id: u32, kind: trace_exec.LedgerKind) !void {
    const full = try a.label();
    // rax = ledger_len; drop the entry if already at capacity (unreachable pre-cycle).
    try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "ledger_len"));
    try a.cmpRegImm32(.rax, @intCast(trace_exec.LEDGER_CAP));
    try a.jcc(.ae, full);
    // ledger_cum[rax] = rbx  (usize lane, SIB scale 8)
    try a.storeMemSibReg(.rdx, .rax, 8, @offsetOf(NativeResult, "ledger_cum"), .rbx);
    // ledger_id[rax] = trace_id  (u32 lane; imm staged in rcx, scale 4)
    try a.movRegImm64(.rcx, @intCast(trace_id));
    try a.storeMemSibReg(.rdx, .rax, 4, @offsetOf(NativeResult, "ledger_id"), .rcx);
    // ledger_exit[rax] = NativeResult.exit_instr  (8-byte load, low 32 stored)
    try a.movRegMem(.rcx, .rdx, @offsetOf(NativeResult, "exit_instr"));
    try a.storeMemSibReg(.rdx, .rax, 4, @offsetOf(NativeResult, "ledger_exit"), .rcx);
    // ledger_reason[rax] = NativeResult.exit_reason
    try a.movRegMem(.rcx, .rdx, @offsetOf(NativeResult, "exit_reason"));
    try a.storeMemSibReg(.rdx, .rax, 4, @offsetOf(NativeResult, "ledger_reason"), .rcx);
    // 2.3c-2c: ledger_kind[rax] = kind  (u32 lane; per-site compile-time constant).
    try a.movRegImm64(.rcx, @intCast(@intFromEnum(kind)));
    try a.storeMemSibReg(.rdx, .rax, 4, @offsetOf(NativeResult, "ledger_kind"), .rcx);
    // 2.3c-2c: ledger_outcome[rax] = .normal (0). A chain-source forced yield
    // (`emitForcedYieldCheck`) overwrites this entry to `.yielded` when the ledger is
    // full; otherwise it stays `.normal` (dispatched-or-terminal, positionally resolved).
    try a.movRegImm64(.rcx, @intCast(@intFromEnum(trace_exec.LedgerOutcome.normal)));
    try a.storeMemSibReg(.rdx, .rax, 4, @offsetOf(NativeResult, "ledger_outcome"), .rcx);
    // ledger_len = rax + 1
    try a.incReg(.rax);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "ledger_len"), .rax);
    a.bind(full);
}

/// 2.3c-2c (doc 17): the forced-yield cap. Emitted at every frameless chain-source
/// dispatch, AFTER `emitLedgerAppend` and BEFORE the `jmp`. On entry `rax` holds the
/// resolved dispatch target — an armed child body entry, or `shared_exit` when the
/// slot is unarmed. Contract:
///   * unarmed (`rax == shared_exit`)         → leave `rax`, fall through (natural terminal / plain deopt);
///   * armed + frame motion taken (doc 54 P2) → rewrite `rax = shared_exit`, outcome
///       stays `.normal`: a row-free episode refuses every non-frame arm so its ledger
///       remains empty-plus-final (the row just appended IS the final row);
///   * armed + ledger has room (`len < CAP`)  → leave `rax`, fall through (dispatch into the child);
///   * armed + ledger FULL (`len == CAP`)     → mark the just-appended terminal entry
///       `.yielded` and rewrite `rax = shared_exit`, so a closed native cycle returns to
///       the driver instead of running an unrecordable hop.
/// Leaves `rax` = the (possibly rewritten) jmp target; the caller does `jmp rax`.
/// Clobbers `rcx` (dead scratch — `emitLedgerAppend` just clobbered it). `rbx` (live
/// cumulative counter) and `rdx` (`*NativeResult`) are untouched.
///
/// DEAD until 2.3c-2e closes the `I→C` cycle: pre-cycle every span is ≤2 entries « CAP
/// (32), so the ledger never fills and the yield branch never executes — byte-identical.
pub fn emitForcedYieldCheck(a: *x64.Assembler, shared_exit: usize) !void {
    const do_jmp = try a.label();
    const cap_check = try a.label();
    // rcx = shared_exit. Unarmed target (rax == shared_exit) → nothing to cap.
    try a.movRegImm64(.rcx, @bitCast(@as(u64, shared_exit)));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.e, do_jmp);
    // Doc 54 P2: armed NON-frame dispatch after a row-free frame-motion
    // transition → REFUSE the arm (rewrite the target to `shared_exit`; the
    // just-appended row becomes the episode's natural FINAL row, outcome
    // deliberately left `.normal` — this is a bounce, not a cap yield).
    // Following the arm instead would append further rows behind frame
    // motion and poison the positional grammar. This check runs at every
    // armed dispatch site on every page; on pages that can never see frame
    // motion the byte is always 0 and the branch never fires. The two
    // frame-motion sites' ROWS-mode tails also run this check, where
    // mutual exclusivity (the flag is only ever set while the ledger is
    // empty, and after it is set only the final row can ever be appended)
    // makes the byte provably 0.
    // P2 AMENDMENT: gate-approved one-shot→one-shot `.sibling_handoff`
    // exits no longer reach this refusal on their fast path — the ordinary
    // deopt tail follows them ROWLESSLY before the row append (bounded by
    // `sibling_hop_taken` + the descent budget). This branch remains the
    // decline destination for every fast-path miss and the defense-in-depth
    // refusal for link/loop-done/frame rows-tail dispatches post-motion.
    try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "frame_motion_taken"), 0);
    try a.jcc(.e, cap_check);
    try a.movRegImm64(.rax, @bitCast(@as(u64, shared_exit)));
    try a.jmp(do_jmp);
    a.bind(cap_check);
    // Armed. Room left in the ledger (ledger_len < CAP) → dispatch into the child.
    try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "ledger_len"), @intCast(trace_exec.LEDGER_CAP));
    try a.jcc(.b, do_jmp);
    // Armed AND full → forced yield. Mark the just-appended terminal entry (index
    // ledger_len − 1) `.yielded`, then redirect the dispatch to `shared_exit`.
    try a.movRegMem(.rcx, .rdx, @offsetOf(NativeResult, "ledger_len"));
    try a.subRegImm32(.rcx, 1);
    // Stage the `.yielded` code in rax (free — reloaded with shared_exit right after),
    // store it into ledger_outcome[rcx] (u32 lane, scale 4).
    try a.movRegImm64(.rax, @intCast(@intFromEnum(trace_exec.LedgerOutcome.yielded)));
    try a.storeMemSibReg(.rdx, .rcx, 4, @offsetOf(NativeResult, "ledger_outcome"), .rax);
    try a.movRegImm64(.rax, @bitCast(@as(u64, shared_exit)));
    a.bind(do_jmp);
}

/// Doc 54 P2: the row-free armed-hit counter publish — bump the transition
/// slot's page-owned `LinkHitCounter` and, on the FIRST hit of the episode
/// (stale `gen`), run the order-pinned publish protocol: (1) touched-list
/// capacity check (full → `jmp full_decline`, the site's miss path — an
/// ordinary final row + dispatcher bounce; NEVER falls into rows mode,
/// which would put a non-entered-trace owner in row 0), (2) `count = 0`
/// (without the reset a drain would read lifetime-cumulative counts as
/// episode counts), (3) `touched[touched_len++] = &record`, (4) `gen =
/// episode_gen`. Then — first hit or not — `count += 1`.
///
/// Register contract: preserves rax (the live armed jump target), rdi/rsi
/// (lanes), rdx (`*NativeResult`), rbx; clobbers rcx/r9/r10/r11. The
/// record and ctx addresses are baked imm64s (page-owned array and per-VM
/// ctx are both heap-stable).
pub fn emitRowFreeHitPublish(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    record: *const artifact.LinkHitCounter,
    full_decline: x64.Label,
) !void {
    try a.movRegImm64(.r10, @bitCast(@as(u64, @intFromPtr(record))));
    try emitRowFreeHitPublishReg(a, ctx, full_decline);
}

/// The register-record core of `emitRowFreeHitPublish` (P2 amendment): the
/// caller has already computed the record's address into `r10` — the deopt
/// tail derives it at RUNTIME from the staged `exit_instr` (`counters_base +
/// exit_instr * @sizeOf(LinkHitCounter)`), which no baked imm64 can express.
/// Same contract as the wrapper: preserves rax/rdi/rsi/rdx/rbx, clobbers
/// rcx/r9/r10/r11, `full_decline` on touched-list overflow.
pub fn emitRowFreeHitPublishReg(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    full_decline: x64.Label,
) !void {
    const Ctx = trace_code.NativeSeedCtx;
    const gen_off = 0; // asserted by the LinkHitCounter comptime block
    const count_off = 8;
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    const bump = try a.label();
    try a.movRegMem(.rcx, .r10, gen_off);
    try a.cmpRegMem(.rcx, .r9, @offsetOf(Ctx, "episode_gen"));
    try a.jcc(.e, bump);
    // First hit this episode — the four-step publish.
    try a.cmpQwordMemImm8(.r9, @offsetOf(Ctx, "touched_len"), @intCast(trace_code.TOUCHED_CAP));
    try a.jcc(.ae, full_decline);
    try a.movMemImm32(.r10, count_off, 0); // qword store: count = 0
    try a.movRegMem(.rcx, .r9, @offsetOf(Ctx, "touched_len"));
    try a.storeMemSibReg(.r9, .rcx, 8, @offsetOf(Ctx, "touched"), .r10);
    try a.incReg(.rcx);
    try a.movMemReg(.r9, @offsetOf(Ctx, "touched_len"), .rcx);
    try a.movRegMem(.rcx, .r9, @offsetOf(Ctx, "episode_gen"));
    try a.movMemReg(.r10, gen_off, .rcx);
    a.bind(bump);
    try a.incMemQword(.r10, count_off);
}

/// Doc 54 P0: everything the inline self-call push needs that is knowable at
/// commit time. `callee_slot`/`nargs`/`ret_count` are the `.call`
/// instruction's a/b/c fields (statically eligible: `.call`, `b !=
/// all_results`, non-vararg proto, `term_aux` in bounds — checked by the
/// caller, so they are plain immediates here); `proto_addr` is the baked
/// `t.anchor.proto` the callee guard pins against (pointer identity, exactly
/// the helper's `cl.proto != proto` — proto-not-closure-identity, so a
/// same-proto different-upvalue closure descends with ITS OWN closure
/// pointer in the frame).
pub const InlineSelfPush = struct {
    callee_slot: u16,
    nargs: u16,
    ret_count: u16,
    term_aux: i32,
    num_params: u8,
    nreg: i32,
    proto_addr: u64,
};

/// Doc 54 P0/P2: the inline self-call frame push — the emitted twin of the
/// deleted `nativeSelfCallPush` C-ABI callout, used by HEAD pages (P0,
/// `body_entry` set: re-enter own body) and CONT pages (P2, `body_entry`
/// null: fall through to the cross-page armed dispatch).
/// Emitted between the terminal's slot flush and the plain terminal exit;
/// every check the helper re-derived per push is now either an emit-time
/// constant (static eligibility, the caller's job), the per-episode
/// `descent_ok` byte (receipts inert ∧ no pending reg-top ∧ no final cut),
/// or one of the inline walls below. "Decline" = `jne/ja` to `decline`
/// (the plain terminal exit) with NOTHING mutated — every store sits after
/// the last wall, the helper's own ordering.
///
/// Register bracket: rdi/rsi (lanes), rdx (`*NativeResult`), rbx (cumulative
/// counter) are the only live registers at a terminal epilogue (homes just
/// flushed); rax/rcx/r8-r11 are dead scratch. Allocation here: r9 = `&ctx`,
/// r8 = `*Vm` (loaded per push — `Vm` is movable, never baked), r11 = the
/// guarded callee closure (header == closure address, asserted in
/// `nativegen_layout`), rcx = caller base then callee base, rax = frame
/// pointer then depth, r10 = scratch / the new frame's `call_seq`.
///
/// On the taken path this replicates `opCall`'s Lua-closure arm byte-for-
/// byte in VM-state effect: caller one-past-call cursor freeze, callee
/// window init (params copied, rest nil with zero payloads — `fillNil`
/// parity), the `pushFrameVararg` frame write (including the doc-20
/// code-cache invalidation via the `CODE_CACHE_GEN_INVALID` qword and the
/// `call_seq` mint), depth/stack_top, `setRegionContext`'s three stores,
/// the call-entry tick, the episode-ctx refresh, and the
/// `self_call_pushes` witness — then bumps `pushed_frames`, resets
/// `linked_loop_done` (ordinary-entry replica), shifts the lanes onto the
/// pushed window and re-enters `body_entry`.
pub fn emitInlineSelfPush(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    abi: trace_code.FrameMotionAbi,
    p: InlineSelfPush,
    body_entry: ?x64.Label,
    decline: x64.Label,
) !void {
    const Ctx = trace_code.NativeSeedCtx;
    // -- step 0 (doc 54 P2): the descent poll budget — pre-mutation
    // decrement-and-test at the TOP of every frame-motion sequence (see
    // the pop twin's step-0 comment; same-page pushes consume budget too,
    // both modes, and set nothing else).
    try a.movRegMem32(.rax, .rdx, @offsetOf(NativeResult, "descent_budget"));
    try a.subRegImm32(.rax, 1);
    try a.jcc(.s, decline);
    try a.movMemReg32(.rdx, @offsetOf(NativeResult, "descent_budget"), .rax);
    // -- step 1: episode descent gate ------------------------------------
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.cmpByteMemImm(.r9, @offsetOf(Ctx, "descent_ok"), 1);
    try a.jcc(.ne, decline);
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    // -- step 2: callee guard (tag, object type, proto pin) --------------
    const cs: i32 = p.callee_slot;
    try a.cmpByteMemImm(.rdi, cs, TAG_HEAP);
    try a.jcc(.ne, decline);
    try a.movRegMem(.r11, .rsi, cs * 8);
    try a.cmpByteMemImm(.r11, HEADER_TYPE_OFF, layout.FUNCTION_TYPE);
    try a.jcc(.ne, decline);
    try a.movRegMem(.r10, .r11, layout.CLOSURE_PROTO_OFF);
    try a.movRegImm64(.rax, @bitCast(p.proto_addr));
    try a.cmpRegReg(.r10, .rax);
    try a.jcc(.ne, decline);
    // -- step 3: walls (depth, register capacity, call_seq space) --------
    try a.cmpDwordMemImm(.r8, abi.vm_depth_off, abi.max_call_depth);
    try a.jcc(.ae, decline);
    // callee_base + nreg = ctx.base + 2*nreg must fit the slab.
    try a.movRegMem(.rcx, .r9, @offsetOf(Ctx, "base"));
    try a.movRegReg(.r10, .rcx);
    try a.addRegImm32(.r10, p.nreg * 2);
    try a.cmpRegMem(.r10, .r9, @offsetOf(Ctx, "reg_capacity"));
    try a.jcc(.a, decline);
    // next_call_seq == maxInt(u64) → decline (tier-0 re-runs and panics).
    try a.cmpQwordMemImm8(.r8, abi.vm_next_call_seq_off, -1);
    try a.jcc(.e, decline);
    // -- committed-motion point (P2 amendment): every declining check is
    // behind us, so this push WILL commit — re-open the one-rowless-
    // sibling-hop window. Placement is the amendment's clear rule: a
    // DECLINED push must not clear the byte (a zero-progress hop cycle
    // would then never bounce), a committed one must.
    try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), 0);
    // -- step 4: caller one-past-call resume-cursor freeze ---------------
    // rax = &frames[depth-1] (byte address; frame_size is not a power of
    // two, so multiply through a scratch immediate).
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.subRegImm32(.rax, 1);
    try a.movRegImm64(.r10, abi.frame_size);
    try a.imulRegReg(.rax, .r10);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    try a.movMemImm32(.rax, abi.frame_pc_off, p.term_aux + 1);
    // -- step 5: callee window init (fully unrolled) ---------------------
    // Destination slot j lives at lane offset nreg+j of the CURRENT window
    // (window adjacency: callee_base = base + nreg). Copy bound params from
    // caller slots callee_slot+1+j; nil-fill the rest with zero payloads
    // (`fillNil`/`Value.nil()` parity — byte-identical slab bytes).
    var j: i32 = 0;
    while (j < p.nreg) : (j += 1) {
        const dst = p.nreg + j;
        if (j < p.num_params and j < p.nargs) {
            const src = cs + 1 + j;
            try a.movzxRegMem8(.r10, .rdi, src);
            try a.movByteMemReg(.rdi, dst, .r10);
            try a.movRegMem(.r10, .rsi, src * 8);
            try a.movMemReg(.rsi, dst * 8, .r10);
        } else {
            try a.movByteMemImm(.rdi, dst, TAG_NIL);
            try a.movMemImm32(.rsi, dst * 8, 0);
        }
    }
    // -- step 6: the frame write at frames[depth] ------------------------
    try a.addRegImm32(.rax, abi.frame_size); // rax = &frames[depth]
    try a.movMemReg(.rax, abi.frame_closure_off, .r11);
    // ret wiring first: r10 doubles as the u16 immediate stage before it
    // takes the minted call_seq.
    try a.movRegImm64(.r10, p.ret_count);
    try a.storeMemReg(.rax, 2, abi.frame_ret_count_off, .r10);
    try a.movRegImm64(.r10, p.callee_slot);
    try a.storeMemReg(.rax, 2, abi.frame_ret_dest_off, .r10);
    // call_seq mint: frame.call_seq = next_call_seq; next_call_seq += 1.
    try a.movRegMem(.r10, .r8, abi.vm_next_call_seq_off);
    try a.movMemReg(.rax, abi.frame_call_seq_off, .r10);
    try a.addRegImm32(.r10, 1);
    try a.movMemReg(.r8, abi.vm_next_call_seq_off, .r10);
    try a.subRegImm32(.r10, 1); // r10 = the minted call_seq, kept for step 7/8
    try a.addRegImm32(.rcx, p.nreg); // rcx = callee_base
    try a.movMemReg(.rax, abi.frame_base_off, .rcx);
    try a.movMemImm32(.rax, abi.frame_pc_off, 0);
    try a.movMemImm32(.rax, abi.frame_varargs_base_off, 0);
    try a.movMemImm32(.rax, abi.frame_varargs_count_off, 0);
    // Doc-20 fetch-image cache invalidation (the struct-literal default):
    // qword -1 == CODE_CACHE_GEN_INVALID.
    try a.movMemImm32(.rax, abi.frame_code_cache_gen_off, -1);
    // Doc 61 §4.2: a pushed frame starts out of flight (the struct-literal
    // default); the slot may hold a retained faulting frame's set flag. Doc
    // 68: and an ordinary Lua frame with no continuation, where the slot may
    // hold an old activation's. The two bytes are adjacent (checked at
    // comptime in `interp.zig`), so one word store clears both.
    try a.movWordMemImm(.rax, abi.frame_in_flight_off, 0);
    // ctx.base refresh now, while rcx still holds callee_base (step 8's
    // base half, hoisted — nothing observes ctx mid-sequence).
    try a.movMemReg(.r9, @offsetOf(Ctx, "base"), .rcx);
    // -- step 7: depth, stack_top, region context, tick ------------------
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.addRegImm32(.rax, 1);
    try a.movMemReg32(.r8, abi.vm_depth_off, .rax); // rax = new depth
    try a.addRegImm32(.rcx, p.nreg); // rcx = callee_base + nreg = new stack_top
    try a.movMemReg(.r8, abi.vm_stack_top_off, .rcx);
    // setRegionContext(new_depth, call_seq): payload dword + qword, then
    // the validity byte (doc 54 P0 field split).
    try a.movMemReg32(.r8, abi.vm_region_depth_off, .rax);
    try a.movMemReg(.r8, abi.vm_region_call_seq_off, .r10);
    try a.movByteMemImm(.r8, abi.vm_region_valid_off, 1);
    // tickCallEntry: tick +%= 1 (success only, after the push — tier-0 order).
    try a.incMemQword(.r8, abi.vm_tick_off);
    // -- step 8: episode-ctx refresh (closure + call_seq; base done above,
    // proto/reg_capacity/vm/descent_ok episode-invariant) ----------------
    try a.movMemReg(.r9, @offsetOf(Ctx, "closure"), .r11);
    try a.movMemReg(.r9, @offsetOf(Ctx, "call_seq"), .r10);
    // -- step 9: witnesses, lane shift, re-entry -------------------------
    try a.incMemQword(.r8, abi.vm_self_call_pushes_off);
    try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "pushed_frames"));
    try a.addRegImm32(.rax, 1);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "pushed_frames"), .rax);
    try a.addRegImm32(.rdi, p.nreg);
    try a.addRegImm32(.rsi, p.nreg * 8);
    if (body_entry) |be| {
        // Same-page (head) push: re-enter this page's own body directly,
        // bypassing `ordinary_entry` — so the materialization-mode reset it
        // would have done is replicated here (the ordinary-entry replica).
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 0);
        try a.jmp(be);
    }
    // Doc 54 P2: cont-page mode (`body_entry == null`) — the frame is
    // pushed and the lanes sit on the pushed window; FALL THROUGH to the
    // caller's cross-page `.call_head` dispatch. No `linked_loop_done`
    // reset: an armed hit enters the child head through its
    // `ordinary_entry`, which presets the mode itself, and a miss exits
    // the episode (byte-identical to the deleted helper path, which never
    // reset it either).
}

pub const InlineSelfRetPop = struct {
    /// `instr.a` of the static `.ret` — the result window's first slot.
    a_reg: i32,
    /// `instr.b` — the produced result count (never `all_results`; static).
    count: i32,
    nreg: i32,
    /// The anchor proto — the borrowed-frame path pins the parent to it.
    proto_addr: u64,
};

/// Doc 54 P1: the inline return-side frame pop — the emitted twin of the
/// (deleted) `interp.nativeSelfRetPop` C-ABI helper, mirroring `opRet`'s
/// non-boundary arm for an episode-pushed same-proto frame. Emitted at a
/// `.terminal(return_interp)` between the slot flush and the `.ret_pop`
/// ledger/compare-chain continuation; a decline (`jne/ja/je` to `no_pop`)
/// mutates NOTHING and the page runs its plain terminal exit (tier-0
/// re-executes the `ret` generically) — byte-identical to the helper's
/// decline.
///
/// The helper's per-pop preflight maps to:
/// - emit-time statics (caller's job): aux in bounds, `.ret`,
///   `!is_vararg`, `a + count <= nreg` (`count` = `b`, or for
///   `b == all_results` the window the terminal carries);
/// - the per-episode `descent_ok` byte (receipts inert ∧ no pending
///   reg-top ∧ no final cut);
/// - inline runtime checks: the net-pushed floor (net 0 = a BORROWED
///   frame, which instead passes the step-2c structural walls), the open-upvalue
///   CEILING compare (`open_upvalue_ceiling <= frame.base` ⇒ no open cell
///   at or above the popped window — the watermark replaces the helper's
///   full-list scan), and the dynamic return wiring
///   (`ret_count != all_results`, `ret_dest + want <= nreg`);
/// - episode-structural invariants, each asserted by the jit-debug-only
///   `frame_motion_assert_fn` callout: depth ≥ 2, `frame.base == ctx.base`,
///   `frame.call_seq == ctx.call_seq`, frame/parent proto pins, window
///   adjacency, and `activeRegionFor(call_seq) == null` (why the region-
///   activation drop reduces to the context-clear replica below).
///
/// Register bracket (same terminal-epilogue facts as the push): rdi/rsi
/// (lanes, still on the CALLEE window — the armed ret-cont chain shifts
/// them, not this sequence), rdx (`*NativeResult`), rbx (cumulative
/// counter) stay untouched; rax/rcx/r8-r11 are dead scratch. During the
/// copy loop r8/r9 serve as dst-index/payload staging and are recomputed
/// after (r9 is baked, r8 reloads from ctx); rax holds the frame pointer,
/// recomputed after the loop.
///
/// On the taken (fall-through) path this replicates `opRet`'s non-boundary
/// arm in VM-state effect: result copy into the parent window WHILE the
/// callee window is still under `stack_top` (rooting order), the
/// `dropRegionActivation` residue under the descent gate (just the
/// region-context validity clear when the popped `call_seq` matches — zero
/// activations exist, assert-verified), `depth -= 1`, `stack_top =
/// parent.base + nreg`, the episode-ctx refresh onto the caller activation
/// (closure/base/call_seq; proto and capacity episode-invariant), the
/// `ret_resume_pc` publication from the parent's frozen cursor, and the
/// `self_ret_pops` witness. No tick — `opRet` does not tick; the tick
/// stream stays a pure function of the call stream.
pub fn emitInlineSelfRetPop(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    abi: trace_code.FrameMotionAbi,
    p: InlineSelfRetPop,
    no_pop: x64.Label,
) !void {
    const Ctx = trace_code.NativeSeedCtx;
    const all_results: i32 = @import("bytecode.zig").all_results;
    // -- step 0 (doc 54 P2): the descent poll budget — pre-mutation
    // decrement-and-test at the TOP of every frame-motion sequence.
    // `load; sub 1; js decline; store`: a zero budget declines WITHOUT
    // storing; the decline is the ordinary plain terminal exit (outcome
    // `.normal`, nothing mutated), which ends the episode, so the value is
    // never re-read after a decline. Bounds the dispatcher-service
    // blackout for allocation-free frame-motion cycles now that row-free
    // transitions no longer hit `LEDGER_CAP`.
    try a.movRegMem32(.rax, .rdx, @offsetOf(NativeResult, "descent_budget"));
    try a.subRegImm32(.rax, 1);
    try a.jcc(.s, no_pop);
    try a.movMemReg32(.rdx, @offsetOf(NativeResult, "descent_budget"), .rax);
    // -- step 1: episode descent gate ------------------------------------
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.cmpByteMemImm(.r9, @offsetOf(Ctx, "descent_ok"), 1);
    try a.jcc(.ne, no_pop);
    // -- step 2: net = pushed - popped = frames the episode owns (borrowed
    // pops credit `pushed`, so it never goes negative).
    // net > 0 ⇒ the top frame is one THIS episode pushed, and its identity
    // holds by construction (the fast path below). Otherwise the top frame
    // is BORROWED — pushed before the episode (a continuation page's entry
    // frame, or a frame the episode already popped into) — and its
    // structural premises are checked at run time instead (step 2c).
    try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "pushed_frames"));
    try a.subRegMem(.rax, .rdx, @offsetOf(NativeResult, "popped_frames"));
    const episode_pushed = try a.label();
    const walls_done = try a.label();
    try a.jcc(.g, episode_pushed);
    // -- step 2c: borrowed-frame walls (doc 44 D12c, borrowed pops). Every
    // premise the fast path gets from episode ownership, checked: a parent
    // exists (the entry frame of a coroutine body or the top level is
    // `frames[0]`); the frame is no reentrant boundary (`parent.in_flight`
    // — a native call is running above it, so tier-0's `opRet` would end
    // its dispatch here); the frame carries no continuation / protection
    // (`ctl` is the byte after `in_flight`; nonzero declines, which also
    // declines `pcall`'d frames); the parent runs the anchor proto; and the
    // windows are adjacent. rax = frame, r10 = parent, r8 = vm on success.
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.cmpRegImm32(.rax, 2);
    try a.jcc(.b, no_pop);
    try a.subRegImm32(.rax, 1);
    try a.movRegImm64(.r10, abi.frame_size);
    try a.imulRegReg(.rax, .r10);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    try a.movRegReg(.r10, .rax);
    try a.subRegImm32(.r10, abi.frame_size);
    try a.cmpByteMemImm(.r10, abi.frame_in_flight_off, 0);
    try a.jcc(.ne, no_pop);
    try a.cmpByteMemImm(.rax, abi.frame_in_flight_off + 1, 0);
    try a.jcc(.ne, no_pop);
    try a.movRegMem(.rcx, .r10, abi.frame_closure_off);
    try a.movRegMem(.rcx, .rcx, abi.closure_proto_off);
    try a.movRegImm64(.r11, @bitCast(p.proto_addr));
    try a.cmpRegReg(.rcx, .r11);
    try a.jcc(.ne, no_pop);
    try a.movRegMem(.rcx, .r10, abi.frame_base_off);
    try a.addRegImm32(.rcx, p.nreg);
    try a.cmpRegMem(.rcx, .rax, abi.frame_base_off);
    try a.jcc(.ne, no_pop);
    // The shared tail's last two declining checks (steps 4 and 5), repeated
    // so that nothing can decline AFTER the credit below: the pop is then
    // certain to commit, and the caller's `popped_frames++` pairs with this
    // `pushed_frames++` — net stays the count of frames the episode owns, so
    // a later pop of a frame it pushed AFTER this one takes the fast path.
    try a.movRegMem(.rcx, .r8, abi.vm_open_upvalue_ceiling_off);
    try a.cmpRegMem(.rcx, .rax, abi.frame_base_off);
    try a.jcc(.a, no_pop);
    try a.movzxRegMem16(.r11, .rax, abi.frame_ret_count_off);
    try a.cmpRegImm32(.r11, all_results);
    try a.jcc(.e, no_pop);
    try a.movzxRegMem16(.r10, .rax, abi.frame_ret_dest_off);
    try a.movRegReg(.rcx, .r10);
    try a.addRegReg(.rcx, .r11);
    try a.cmpRegImm32(.rcx, p.nreg);
    try a.jcc(.a, no_pop);
    try a.incMemQword(.rdx, @offsetOf(NativeResult, "pushed_frames"));
    try a.jmp(walls_done);
    a.bind(episode_pushed);
    // -- step 2b (jit-debug builds only): the structural-invariant assert
    // callout. Premised on net > 0 (episode-pushed top frame), so it sits
    // here; the invariants hold whether or not a later wall declines.
    // Same three-push bracket as the old helpers: rsp ≡8 → ≡0, aligned.
    if (ctx.frame_motion_assert_fn) |assert_fn| {
        try a.push(.rdi);
        try a.push(.rsi);
        try a.push(.rdx);
        try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(ctx))));
        try a.movRegImm64(.rsi, p.nreg);
        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(assert_fn))));
        try a.callReg(.rax);
        try a.pop(.rdx);
        try a.pop(.rsi);
        try a.pop(.rdi);
        try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    }
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    // -- step 3: rax = &frames[depth-1] (the popped frame) ---------------
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.subRegImm32(.rax, 1);
    try a.movRegImm64(.r10, abi.frame_size);
    try a.imulRegReg(.rax, .r10);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    a.bind(walls_done);
    // -- step 4: open-upvalue ceiling wall (the watermark replaces the
    // helper's full open-list scan; stale-HIGH only declines) ------------
    try a.movRegMem(.rcx, .r8, abi.vm_open_upvalue_ceiling_off);
    try a.cmpRegMem(.rcx, .rax, abi.frame_base_off);
    try a.jcc(.a, no_pop);
    // -- step 5: dynamic return wiring (the frame may have been pushed by
    // a DIFFERENT call site than this ret's — fib's two sites) -----------
    try a.movzxRegMem16(.r11, .rax, abi.frame_ret_count_off); // r11 = want
    try a.cmpRegImm32(.r11, all_results);
    try a.jcc(.e, no_pop);
    try a.movzxRegMem16(.r10, .rax, abi.frame_ret_dest_off); // r10 = dst reg
    try a.movRegReg(.rcx, .r10);
    try a.addRegReg(.rcx, .r11);
    try a.cmpRegImm32(.rcx, p.nreg);
    try a.jcc(.a, no_pop);
    // -- committed-motion point (P2 amendment): the wiring check above is
    // the pop's LAST declining check — this pop commits, so re-open the
    // one-rowless-sibling-hop window (declined pops must not clear; see
    // the push twin's comment for the progress-bound rule).
    try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), 0);

    // -- step 6: result copy (opRet order: while the callee window is
    // still under stack_top; nil-fill the tail past `count`). Src slot
    // a_reg+k of the CALLEE window (lanes); dst slot ret_dest+k of the
    // PARENT window = lane index ret_dest-nreg+k (window adjacency).
    try a.subRegImm32(.r10, p.nreg); // r10 = ret_dest - nreg (signed dst base)
    try a.xorRegReg(.rcx, .rcx); // rcx = k
    const loop_top = try a.label();
    const loop_done = try a.label();
    const nil_case = try a.label();
    const next = try a.label();
    a.bind(loop_top);
    try a.cmpRegReg(.rcx, .r11);
    try a.jcc(.ae, loop_done);
    try a.movRegReg(.r8, .rcx); // r8 = dst lane index (vm reloaded after)
    try a.addRegReg(.r8, .r10);
    try a.cmpRegImm32(.rcx, p.count);
    try a.jcc(.ae, nil_case);
    try a.loadRegMemSib(.rax, .rdi, .rcx, 1, false, p.a_reg);
    try a.storeMemSibReg(.rdi, .r8, 1, 0, .rax);
    try a.loadRegMemSib(.r9, .rsi, .rcx, 8, false, p.a_reg * 8);
    try a.storeMemSibReg(.rsi, .r8, 8, 0, .r9);
    try a.jmp(next);
    a.bind(nil_case);
    try a.movRegImm64(.rax, TAG_NIL);
    try a.storeMemSibReg(.rdi, .r8, 1, 0, .rax);
    try a.xorRegReg(.r9, .r9);
    try a.storeMemSibReg(.rsi, .r8, 8, 0, .r9);
    a.bind(next);
    try a.incReg(.rcx);
    try a.jmp(loop_top);
    a.bind(loop_done);
    // -- step 7: recompute the loop-clobbered pointers (r9 is baked; the
    // frame pointer re-derives from the still-unmutated depth) -----------
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.subRegImm32(.rax, 1);
    try a.movRegImm64(.r10, abi.frame_size);
    try a.imulRegReg(.rax, .r10);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    // -- step 8: dropRegionActivation residue. Under the descent gate the
    // profit map is empty, so `nextActivation(call_seq)` closes nothing —
    // but it DOES clear the region-context validity byte when the context
    // seq matches the popped frame's (which the push set it to). Replicate
    // exactly; the assert callout pins the zero-activations premise.
    try a.movRegMem(.rcx, .rax, abi.frame_call_seq_off);
    try a.cmpRegMem(.rcx, .r8, abi.vm_region_call_seq_off);
    const no_ctx_clear = try a.label();
    try a.jcc(.ne, no_ctx_clear);
    try a.movByteMemImm(.r8, abi.vm_region_valid_off, 0);
    a.bind(no_ctx_clear);
    // -- step 9: the pop — depth, stack_top ------------------------------
    try a.subRegImm32(.rax, abi.frame_size); // rax = parent frame
    try a.movRegMem32(.rcx, .r8, abi.vm_depth_off);
    try a.subRegImm32(.rcx, 1);
    try a.movMemReg32(.r8, abi.vm_depth_off, .rcx);
    try a.movRegMem(.r10, .rax, abi.frame_base_off); // r10 = parent.base
    try a.movRegReg(.rcx, .r10);
    try a.addRegImm32(.rcx, p.nreg);
    try a.movMemReg(.r8, abi.vm_stack_top_off, .rcx);
    // -- step 10: episode-ctx refresh onto the caller activation ---------
    try a.movRegMem(.r11, .rax, abi.frame_closure_off);
    try a.movMemReg(.r9, @offsetOf(Ctx, "closure"), .r11);
    try a.movMemReg(.r9, @offsetOf(Ctx, "base"), .r10);
    try a.movRegMem(.rcx, .rax, abi.frame_call_seq_off);
    try a.movMemReg(.r9, @offsetOf(Ctx, "call_seq"), .rcx);
    // ret_resume_pc (u32) from the parent's frozen one-past-call cursor.
    try a.movRegMem(.rcx, .rax, abi.frame_pc_off);
    try a.movMemReg32(.r9, @offsetOf(Ctx, "ret_resume_pc"), .rcx);
    // -- step 11: the formation witness (no tick — opRet does not tick) --
    try a.incMemQword(.r8, abi.vm_self_ret_pops_off);
    // Fall through = POP-OK: the caller emits popped_frames++, the
    // `.ret_pop` ledger row, and the ret-cont compare chain.
}

/// Doc 87 Phase 3: inline Shape A glue entry-wall sequence.
/// Emitted at `body_entry` of a glue trace BEFORE `emitAbiPark` and `seed_plan`.
/// Validates every precondition (silence blackout, descent budget, episode
/// `glue_ok` + optional `unicode_pinned`, `depth >= 2`, caller pin
/// `proto`/`pc`/`ret_dest`/`ret_count`, adjacency `frame.base == parent.base + shift`,
/// `frame.ctl == 0`, `!parent.in_flight`, `parent.ctl == 0`, open upvalues
/// `open_upvalue_ceiling <= frame.base`, slab capacity, and `next_call_seq`
/// room for `1R1C`). On any failure jumps straight to `decline` (`prologue_fail`)
/// leaving `rdi`/`rsi`/`rdx`/`rbx` and all frames untouched; on pass shifts
/// `rdi`/`rsi` from `callee_base` down to `caller_base`.
/// Doc 89 §6.15 link contract part 4: between the caller-pin walk and the
/// shape walls it checks the glue's entry contract (`boundary.GlueContract`);
/// a miss goes to `caller_miss`, like a caller-pin miss. The motion
/// permission's universal part (it refuses every shape) declines first,
/// before the walk. The motion permission and the unicode pin decline to
/// `motion_decline`, which stamps `NativeResult.glue_motion_held` on its
/// way to `prologue_fail`'s tail, so the runtime learns which wall refused
/// without recomputing it.
pub fn emitInlineGlueEnter(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    abi: trace_code.FrameMotionAbi,
    t: *const Trace,
    gm: trace_code.GlueMeta,
    plan: artifact.SeedPlan,
    decline: x64.Label,
    motion_decline: x64.Label,
    caller_miss: x64.Label,
) !void {
    const Ctx = trace_code.NativeSeedCtx;
    const is_1r1c = gm.is1R1C();
    // Step 1: descent budget (universal across all glues in a caller chain;
    // decremented on commit in emitInlineGlueMove).
    try a.cmpDwordMemImm(.rdx, @offsetOf(NativeResult, "descent_budget"), 0);
    try a.jcc(.e, decline);
    // Step 2: caller-shape depth check (`depth >= pop_count + 1`). A depth
    // shortfall can match a shallower sibling glue in `glue_caller_next`, so
    // it routes to `caller_miss` before any shape-specific wall runs.
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    // Doc 89 §6.15 link contract part 4: the motion permission's universal
    // part, which refuses every glue shape (`glue_ok == 0`, or a silent
    // burst with rows in its ledger), declines before the walk and the
    // contract: no sibling behind this one could pass it, and a held
    // region declines here on every call. The shape-specific remainder
    // stays after the contract (Step 6).
    try a.cmpByteMemImm(.r9, @offsetOf(Ctx, "glue_ok"), 0);
    try a.jcc(.e, motion_decline);
    const not_silent = try a.label();
    try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "silent_active"), 0);
    try a.jcc(.e, not_silent);
    try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "ledger_len"), 0);
    try a.jcc(.ne, motion_decline);
    a.bind(not_silent);
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.cmpRegImm32(.rax, @as(i32, gm.pop_count) + 1);
    try a.jcc(.b, caller_miss);
    // Compute rax = &frames[depth - 1].
    try a.subRegImm32(.rax, 1);
    try a.movRegImm64(.r10, abi.frame_size);
    try a.imulRegReg(.rax, .r10);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    // Steps 3–5: walk `pop_count` popped frames down to the common ancestor,
    // verifying caller pin (→ `caller_miss`), adjacency, and frame control
    // (→ `decline`) at every level.
    // On exit: rax = &frames[depth - pop_count] (lowest popped frame),
    // r10 = &frames[depth - 1 - pop_count] (common ancestor), rcx = ancestor.base.
    var pi: usize = 0;
    while (pi < gm.pop_count) : (pi += 1) {
        const pop = gm.pops[pi];
        try a.movRegReg(.r10, .rax);
        try a.subRegImm32(.r10, abi.frame_size);
        // Caller pin: parent.closure.proto, parent.pc, frame.ret_dest, frame.ret_count.
        try a.movRegMem(.rcx, .r10, abi.frame_closure_off);
        try a.movRegMem(.rcx, .rcx, abi.closure_proto_off);
        try a.movRegImm64(.r11, @bitCast(@as(u64, @intFromPtr(pop.parent_proto))));
        try a.cmpRegReg(.rcx, .r11);
        try a.jcc(.ne, caller_miss);
        try a.movRegMem(.rcx, .r10, abi.frame_pc_off);
        try a.movRegImm64(.r11, pop.parent_resume_pc);
        try a.cmpRegReg(.rcx, .r11);
        try a.jcc(.ne, caller_miss);
        try a.movzxRegMem16(.rcx, .rax, abi.frame_ret_dest_off);
        try a.cmpRegImm32(.rcx, pop.ret_dest);
        try a.jcc(.ne, caller_miss);
        try a.movzxRegMem16(.rcx, .rax, abi.frame_ret_count_off);
        try a.cmpRegImm32(.rcx, pop.ret_count);
        try a.jcc(.ne, caller_miss);
        // Adjacency: frame.base == parent.base + pop.shift; keep rcx = parent.base.
        try a.movRegMem(.rcx, .r10, abi.frame_base_off);
        try a.movRegReg(.r11, .rcx);
        if (pop.shift != 0) try a.addRegImm32(.r11, @intCast(pop.shift));
        try a.cmpRegMem(.r11, .rax, abi.frame_base_off);
        try a.jcc(.ne, decline);
        // Frame control wall: popped frame ctl == 0 (and in_flight == 0 for intermediate
        // popped frames); parent in_flight == 0 and ctl == 0.
        if (pi == 0) {
            try a.cmpByteMemImm(.rax, abi.frame_in_flight_off + 1, 0);
            try a.jcc(.ne, decline);
        } else {
            try a.cmpByteMemImm(.rax, abi.frame_in_flight_off, 0);
            try a.jcc(.ne, decline);
            try a.cmpByteMemImm(.rax, abi.frame_in_flight_off + 1, 0);
            try a.jcc(.ne, decline);
        }
        if (pi + 1 == gm.pop_count) {
            try a.cmpByteMemImm(.r10, abi.frame_in_flight_off, 0);
            try a.jcc(.ne, decline);
            try a.cmpByteMemImm(.r10, abi.frame_in_flight_off + 1, 0);
            try a.jcc(.ne, decline);
        } else {
            try a.movRegReg(.rax, .r10);
        }
    }
    // Doc 89 §6.15 link contract part 4: the entry contract, after the walk
    // proved this call's frame layout (each popped frame sits at its
    // parent's base plus the pop's shift, so every contract slot lies in a
    // live frame) and before the shape walls, so a sibling's silence or
    // glue gate cannot shadow a fitting sibling behind it. Contract slots
    // are ancestor-relative; read them from the unshifted `rdi`/`rsi` (the
    // callee's base). r11 is the scratch: rax, r10, rcx, r8 and r9 carry the
    // walk's results.
    const contract = boundary.GlueContract.init(t, plan);
    for (t.entry_guards) |g| {
        if (!contract.checks(g)) continue;
        try emitContractCheck(a, g.ty, @as(i32, g.slot) - @as(i32, gm.total_pop_shift), caller_miss);
    }
    // Step 6: shape-specific walls checked AFTER caller-pin match so a
    // non-1R1C glue never blocks a 1R1C sibling behind it in `glue_caller_next`.
    // Silence blackout (non-1R1C requires non-silent; 1R1C participates in
    // caller-keyed silent rings and resident callee sets, doc 87 Phase 4),
    // and the episode glue gate (1R1C allows glue_ok >= 1; other kRmC
    // shapes require glue_ok == 2). The universal part of both, all a 1R1C
    // glue needs, declined before the walk.
    if (!is_1r1c) {
        try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "silent_active"), 0);
        try a.jcc(.ne, motion_decline);
        try a.cmpByteMemImm(.r9, @offsetOf(Ctx, "glue_ok"), 2);
        try a.jcc(.ne, motion_decline);
    }
    if (t.requires_unicode_pin) {
        try a.cmpByteMemImm(.r9, @offsetOf(Ctx, "unicode_pinned"), 1);
        try a.jcc(.ne, motion_decline);
    }
    // Depth growth wall (`depth + net_growth <= max_call_depth`).
    if (gm.push_count > gm.pop_count) {
        const growth: u32 = gm.push_count - gm.pop_count;
        try a.movRegMem32(.r11, .r8, abi.vm_depth_off);
        try a.cmpRegImm32(.r11, @intCast(abi.max_call_depth - growth));
        try a.jcc(.a, decline);
    }
    // Step 7: open upvalue wall (`vm.open_upvalue_ceiling <= lowest_popped.base`).
    // One comparison proves none of the `pop_count` popped frames has an open upvalue.
    try a.movRegMem(.r11, .r8, abi.vm_open_upvalue_ceiling_off);
    try a.cmpRegMem(.r11, .rax, abi.frame_base_off);
    try a.jcc(.a, decline);
    // Step 8: capacity wall (`ancestor.base + slot_bound <= ctx.reg_capacity`).
    const slot_bound: i32 = @intCast(gm.entrySlotBound(t.anchor.proto.num_registers));
    try a.addRegImm32(.rcx, slot_bound);
    try a.cmpRegMem(.rcx, .r9, @offsetOf(Ctx, "reg_capacity"));
    try a.jcc(.a, decline);
    // Step 9: sequence headroom for the link and every restoring exit.
    if (gm.sequenceCount() > 0) {
        try a.movRegMem(.rcx, .r8, abi.vm_next_call_seq_off);
        try a.movRegImm64(.r11, @bitCast(gm.lastEntrySequence()));
        try a.cmpRegReg(.rcx, .r11);
        try a.jcc(.a, decline);
    }
    // Step 10: shift rdi/rsi from initial callee_base down to ancestor_base.
    const total_shift_i32: i32 = @intCast(gm.total_pop_shift);
    if (total_shift_i32 != 0) {
        try a.subRegImm32(.rdi, total_shift_i32);
        try a.subRegImm32(.rsi, total_shift_i32 * 8);
    }
}

/// Doc 89 §6.15 link contract part 4: one entry-contract guard on the slab
/// cell `disp` slots from `rdi`/`rsi`, the full predicate of
/// `EntryGuardType.accepts`: the tag; for `.table`/`.string` the object
/// header's type as well; for a value pin the canonical payload. A miss
/// jumps to `miss`. Clobbers r11 only.
fn emitContractCheck(a: *x64.Assembler, ty: trace_code.EntryGuardType, disp: i32, miss: x64.Label) !void {
    switch (ty) {
        .int, .float, .nil, .boolean => {
            const tag: u8 = switch (ty) {
                .int => TAG_INT,
                .float => TAG_FLOAT,
                .nil => TAG_NIL,
                else => TAG_BOOL,
            };
            try a.cmpByteMemImm(.rdi, disp, tag);
            try a.jcc(.ne, miss);
        },
        .number => {
            const ok = try a.label();
            try a.cmpByteMemImm(.rdi, disp, TAG_INT);
            try a.jcc(.e, ok);
            try a.cmpByteMemImm(.rdi, disp, TAG_FLOAT);
            try a.jcc(.ne, miss);
            a.bind(ok);
        },
        .table, .string => {
            try a.cmpByteMemImm(.rdi, disp, TAG_HEAP);
            try a.jcc(.ne, miss);
            try a.movRegMem(.r11, .rsi, disp * 8);
            try a.cmpByteMemImm(.r11, HEADER_TYPE_OFF, if (ty == .table) TABLE_TYPE else STRING_TYPE);
            try a.jcc(.ne, miss);
        },
        .false_, .true_ => {
            try a.cmpByteMemImm(.rdi, disp, TAG_BOOL);
            try a.jcc(.ne, miss);
            try a.cmpQwordMemImm8(.rsi, disp * 8, @intFromBool(ty == .true_));
            try a.jcc(.ne, miss);
        },
    }
}

/// Doc 87 Phase 3: inline Shape A glue frame-motion commit sequence.
/// Emitted at a glue trace's `.link` AFTER `emitExitWrites` flushed all caller
/// and new-callee φs. Commits the `1R1C` in-place frame rewrite or `1R0C` frame
/// pop directly in x86-64, updates `stack_top`/`next_call_seq`/`tick`/
/// `region_context`/`NativeSeedCtx`, decrements `descent_budget`, bumps
/// `pushed_frames`/`popped_frames`, and shifts `rdi`/`rsi` to the target frame's
/// base (`1R1C` shifts up by `caller_base_shift`; `1R0C` stays at `caller_base`).
pub fn emitInlineGlueMove(
    a: *x64.Assembler,
    ctx: *const trace_code.NativeSeedCtx,
    abi: trace_code.FrameMotionAbi,
    gm: trace_code.GlueMeta,
    target_pc: i32,
) !void {
    const Ctx = trace_code.NativeSeedCtx;
    // Step 1: decrement descent_budget and bump pushed_frames/popped_frames.
    // Note: kR0C still bumps pushed_frames by 1 so `consumeNativeEntryHead`'s
    // `pushed_frames > 0` branch always catches glue frame motion.
    try a.movRegMem32(.rax, .rdx, @offsetOf(NativeResult, "descent_budget"));
    try a.subRegImm32(.rax, 1);
    try a.movMemReg32(.rdx, @offsetOf(NativeResult, "descent_budget"), .rax);
    const push_bump: u64 = @max(@as(u64, gm.push_count), 1);
    if (push_bump == 1) {
        try a.incMemQword(.rdx, @offsetOf(NativeResult, "pushed_frames"));
    } else {
        try a.movRegImm64(.rax, @bitCast(push_bump));
        try a.addMemReg(.rdx, @offsetOf(NativeResult, "pushed_frames"), .rax);
    }
    if (gm.pop_count == 1) {
        try a.incMemQword(.rdx, @offsetOf(NativeResult, "popped_frames"));
    } else {
        try a.movRegImm64(.rax, @bitCast(@as(u64, gm.pop_count)));
        try a.addMemReg(.rdx, @offsetOf(NativeResult, "popped_frames"), .rax);
    }
    // Step 2: load r9 = &ctx, r8 = vm, r11 = depth, r10 = &frames[depth - 1 - pop_count].
    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.movRegMem(.r8, .r9, @offsetOf(Ctx, "vm"));
    try a.movRegMem32(.rax, .r8, abi.vm_depth_off);
    try a.movRegReg(.r11, .rax);
    try a.subRegImm32(.rax, @as(i32, gm.pop_count) + 1);
    try a.movRegImm64(.rcx, abi.frame_size);
    try a.imulRegReg(.rax, .rcx);
    try a.addRegMem(.rax, .r8, abi.vm_frames_off);
    try a.movRegReg(.r10, .rax);
    // Update vm.depth = depth - pop_count + push_count.
    if (gm.push_count > gm.pop_count) {
        try a.addRegImm32(.r11, @intCast(gm.push_count - gm.pop_count));
        try a.movMemReg32(.r8, abi.vm_depth_off, .r11);
    } else if (gm.pop_count > gm.push_count) {
        try a.subRegImm32(.r11, @intCast(gm.pop_count - gm.push_count));
        try a.movMemReg32(.r8, abi.vm_depth_off, .r11);
    }

    if (gm.push_count > 0) {
        // Push `push_count` frames above common ancestor `r10`.
        // `r10` walks caller -> callee; `rax` is `r10 + frame_size` (the pushed frame).
        try a.addRegImm32(.rax, abi.frame_size);
        var j: usize = 0;
        while (j < gm.push_count) : (j += 1) {
            const gcall = gm.pushes[j];
            // The caller's register count, or more: a `__call`'s shifted
            // argument span can end past the caller's window, and tier 0
            // puts the callee above it (`enterCallee`, doc 61 P1).
            const base_step: i32 = gcall.base_off - if (j == 0) 0 else gm.pushes[j - 1].base_off;
            // Freeze immediate caller's resume PC.
            try a.movMemImm32(.r10, abi.frame_pc_off, @intCast(gcall.call_pc + 1));
            // new_cl = payloads[ancestor_base + callee_slot].
            try a.movRegMem(.rcx, .rsi, @as(i32, @intCast(gcall.callee_slot)) * 8);
            try a.movMemReg(.rax, abi.frame_closure_off, .rcx);
            // Mint call_seq.
            try a.movRegMem(.rcx, .r8, abi.vm_next_call_seq_off);
            try a.movMemReg(.rax, abi.frame_call_seq_off, .rcx);
            try a.addRegImm32(.rcx, 1);
            try a.movMemReg(.r8, abi.vm_next_call_seq_off, .rcx);
            // Frame base, from the immediate caller's.
            try a.movRegMem(.rcx, .r10, abi.frame_base_off);
            if (base_step != 0) try a.addRegImm32(.rcx, base_step);
            try a.movMemReg(.rax, abi.frame_base_off, .rcx);
            // Return wiring, varargs, cache invalidation, flags.
            try a.movRegImm64(.rcx, gcall.ret_dest);
            try a.storeMemReg(.rax, 2, abi.frame_ret_dest_off, .rcx);
            try a.movRegImm64(.rcx, gcall.ret_count);
            try a.storeMemReg(.rax, 2, abi.frame_ret_count_off, .rcx);
            try a.movMemImm32(.rax, abi.frame_varargs_base_off, 0);
            try a.movMemImm32(.rax, abi.frame_varargs_count_off, 0);
            try a.movMemImm32(.rax, abi.frame_code_cache_gen_off, -1);
            try a.movWordMemImm(.rax, abi.frame_in_flight_off, 0);
            if (j + 1 < gm.push_count) {
                try a.movRegReg(.r10, .rax);
                try a.addRegImm32(.rax, abi.frame_size);
            }
        }
        // Final target frame is `rax`: stamp pc, sync ctx & stack_top & tick & regionContext.
        try a.movMemImm32(.rax, abi.frame_pc_off, target_pc);
        try a.movRegMem(.rcx, .rax, abi.frame_closure_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "closure"), .rcx);
        try a.movRegImm64(.rcx, @bitCast(@as(u64, @intFromPtr(gm.target_proto))));
        try a.movMemReg(.r9, @offsetOf(Ctx, "proto"), .rcx);
        try a.movRegMem(.rcx, .rax, abi.frame_call_seq_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "call_seq"), .rcx);
        try a.movMemReg(.r8, abi.vm_region_call_seq_off, .rcx);
        try a.movRegMem(.rcx, .rax, abi.frame_base_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "base"), .rcx);
        try a.addRegImm32(.rcx, @intCast(gm.target_proto.num_registers));
        try a.movMemReg(.r8, abi.vm_stack_top_off, .rcx);
        if (gm.push_count == 1) {
            try a.incMemQword(.r8, abi.vm_tick_off);
        } else {
            try a.movRegImm64(.rcx, @bitCast(@as(u64, gm.push_count)));
            try a.addMemReg(.r8, abi.vm_tick_off, .rcx);
        }
        try a.movMemReg32(.r8, abi.vm_region_depth_off, .r11);
        try a.movByteMemImm(.r8, abi.vm_region_valid_off, 1);
        // Shift rdi/rsi up from ancestor_base to target frame base.
        const target_shift_i32: i32 = @intCast(gm.target_base_shift);
        if (target_shift_i32 != 0) {
            try a.addRegImm32(.rdi, target_shift_i32);
            try a.addRegImm32(.rsi, target_shift_i32 * 8);
        }
    } else {
        // kR0C: resume common ancestor `r10` at target_pc, update stack_top & ctx.
        const anc = gm.ancestorProto();
        try a.movMemImm32(.r10, abi.frame_pc_off, target_pc);
        try a.movRegMem(.rcx, .r10, abi.frame_base_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "base"), .rcx);
        try a.addRegImm32(.rcx, @intCast(anc.num_registers));
        try a.movMemReg(.r8, abi.vm_stack_top_off, .rcx);
        try a.movRegImm64(.rcx, @bitCast(@as(u64, @intFromPtr(anc))));
        try a.movMemReg(.r9, @offsetOf(Ctx, "proto"), .rcx);
        try a.movRegMem(.rcx, .r10, abi.frame_closure_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "closure"), .rcx);
        try a.movRegMem(.rcx, .r10, abi.frame_call_seq_off);
        try a.movMemReg(.r9, @offsetOf(Ctx, "call_seq"), .rcx);
        try a.movMemReg32(.r8, abi.vm_region_depth_off, .r11);
        try a.movMemReg(.r8, abi.vm_region_call_seq_off, .rcx);
        try a.movByteMemImm(.r8, abi.vm_region_valid_off, 1);
        // rdi/rsi already point to ancestor_base.
    }
}

/// Doc 55 §2d: a promotable exit's permanent silent switch. It tests the
/// exit's data cell and branches to the out-of-line silent epilogue when a
/// `*SilentExitMetadata` is published there, and otherwise falls through to
/// the reporting path. The code is never rewritten after compile; a flip is a
/// cell write (see `artifact.SilentSite`). It clobbers rax and the flags, and
/// both are dead at every call site: the `.link` / linked-loop-done / bridge
/// sites are followed by `emitLedgerAppend` (which loads rax fresh), and the
/// ordinary deopt site precedes `jmp deopt_exit`, whose flush block clobbers
/// rax (`exit_target` is staged in memory for exactly that reason). Returns
/// the check's start offset.
pub fn emitSilentCheck(a: *x64.Assembler, metadata_cell: *usize, epilogue: x64.Label) !usize {
    const check_off = a.code.items.len;
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(metadata_cell))));
    try a.cmpQwordMemImm8(.rax, 0, 0);
    try a.jcc(.ne, epilogue);
    return check_off;
}

/// B-3a's silent tail, reached only through `emitSilentCheck` while the exit's
/// `metadata_cell` holds a published `*SilentExitMetadata`.
pub fn emitSilentEpilogue(a: *x64.Assembler, kind: SilentSiteKind, metadata_cell: *usize, shared_exit: usize, trace_id: u32) !void {
    const can_silence = try a.label();
    const owned = try a.label();
    const qualified_done = try a.label();
    const zero_done = try a.label();
    const reset_zero = try a.label();
    const exhausted = try a.label();

    // A reporting prefix cannot be represented by the silent ABI. Continue at the
    // exact original reporting target whenever this span has emitted any row. This
    // also prevents re-entering silence after an off-cycle reporting suffix begins.
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(metadata_cell))));
    try a.movRegMem(.rax, .rax, 0);
    try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "ledger_len"), 0);
    try a.jcc(.e, can_silence);
    try a.movRegMem(.rax, .rax, @offsetOf(SilentExitMetadata, "reporting_target"));
    try a.jmpReg(.rax);
    a.bind(can_silence);

    // Final round-5 ordering: kind-specific materialization is complete before this
    // store, and every promoted epilogue publishes the exact cumulative rbx baseline.
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "silent_cum"), .rbx);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "silent_active"), 1);

    // rax = *SilentExitMetadata (loaded above).
    // First-cell ownership: preserve the first promoted edge observed in this call.
    try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "silent_cell"), 0);
    try a.jcc(.ne, owned);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "silent_cell"), .rax);
    a.bind(owned);

    // r8 = dynamic local = current rbx - this body's entry rbx; rcx = edge cell.
    try a.movRegReg(.r8, .rbx);
    try a.subRegMem(.r8, .rdx, @offsetOf(NativeResult, "entry_rbx"));
    try a.movRegMem(.rcx, .rax, @offsetOf(SilentExitMetadata, "summary"));
    try a.movMemReg(.rcx, @offsetOf(SilentSummaryCell, "last_local"), .r8);

    // Round-6 exactness: every firing records ITSELF — its count, its ordinal, and
    // that it was the most recent edge to fire. Zig then indexes the summary by
    // measurement rather than by `(first_phase + t) % len` arithmetic, which is only
    // sound for a single live ring in which every trace owns exactly one phase.
    // r9 = this firing's one-based silent-transition ordinal (the counter at
    // `silent_transitions` is bumped at the tail, after the kind switch).
    try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "firings"));
    // Doc 88 §7.2: the edge's first firing in this call links its metadata
    // into the touched chain, so the drain visits only the edges that fired.
    // rax = metadata, rcx = its summary cell; r9 is reloaded just below.
    const touched_done = try a.label();
    try a.cmpQwordMemImm8(.rcx, @offsetOf(SilentSummaryCell, "firings"), 1);
    try a.jcc(.ne, touched_done);
    try a.movRegMem(.r9, .rdx, @offsetOf(NativeResult, "silent_touched"));
    try a.movMemReg(.rax, @offsetOf(SilentExitMetadata, "touched_next"), .r9);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "silent_touched"), .rax);
    a.bind(touched_done);
    try a.movRegMem(.r9, .rdx, @offsetOf(NativeResult, "silent_transitions"));
    try a.incReg(.r9);
    try a.movMemReg(.rcx, @offsetOf(SilentSummaryCell, "last_ordinal"), .r9);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "silent_last_cell"), .rax);

    // Preserve dynamic progress evidence independently from aggregated work.
    // Provenance verdict merging needs occurrence count, not merely a sum that
    // could have come from a different number of firings.
    //
    // Doc 55 §1 applied to the silent path: a firing out of a COMMITTING exit
    // (every kind but `.deopt`, mirroring `LedgerKind.commitsGuestWork`) is
    // progress even at `local == 0` — a one-trip loop's loop-done, a
    // continuation's link terminal. Only a `.deopt` firing needs a nonzero
    // local, since tier 0 re-runs its iteration. The kind is compile-time.
    const not_productive = try a.label();
    if (kind == .deopt) {
        try a.cmpRegImm32(.r8, 0);
        try a.jcc(.e, not_productive);
    }
    try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "productive_firings"));
    try a.movMemReg(.rcx, @offsetOf(SilentSummaryCell, "last_productive_ordinal"), .r9);
    a.bind(not_productive);

    // Doc 52 P1: resident edges are barren-exempt — their firings neither
    // advance nor reset the activation's zero-run. Each arm tests the per-edge
    // flag (rax = metadata, still live) immediately before its zero-run
    // mutation and jumps straight to `zero_done`; all summary-cell work above
    // is keyed to the edge's own cells and unaffected. Activation edges pay
    // the test + fall through — the cost-honesty note in doc 52.
    switch (kind) {
        .deopt => {
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "region_work"), .r8);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "selection_work"), .r8);
            try a.cmpRegMem(.r8, .rax, @offsetOf(SilentExitMetadata, "min_useful"));
            try a.jcc(.b, qualified_done);
            try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "qualifying_rows"));
            a.bind(qualified_done);
            try a.cmpQwordMemImm8(.rax, @offsetOf(SilentExitMetadata, "barren_exempt"), 0);
            try a.jcc(.ne, zero_done);
            try a.cmpRegImm32(.r8, 0);
            try a.jcc(.ne, reset_zero);
            try a.incMemQword(.rdx, @offsetOf(NativeResult, "cur_zero_run"));
            try a.jmp(zero_done);
        },
        .loop_done_linked => {
            // region_work += 1; selection_work += max(local, 1).
            try a.movRegImm64(.r9, 1);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "region_work"), .r9);
            try a.cmpRegImm32(.r8, 0);
            const local_nonzero = try a.label();
            try a.jcc(.ne, local_nonzero);
            try a.movRegImm64(.r8, 1);
            a.bind(local_nonzero);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "selection_work"), .r8);
            try a.cmpRegMem(.r8, .rax, @offsetOf(SilentExitMetadata, "min_useful"));
            try a.jcc(.b, qualified_done);
            try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "qualifying_rows"));
            a.bind(qualified_done);
            try a.cmpQwordMemImm8(.rax, @offsetOf(SilentExitMetadata, "barren_exempt"), 0);
            try a.jcc(.ne, zero_done);
            try a.jmp(reset_zero);
        },
        .link_terminal => {
            // Structural only: no work cells; a zero-work link advances the barren run.
            try a.cmpQwordMemImm8(.rax, @offsetOf(SilentExitMetadata, "barren_exempt"), 0);
            try a.jcc(.ne, zero_done);
            try a.incMemQword(.rdx, @offsetOf(NativeResult, "cur_zero_run"));
            try a.jmp(zero_done);
        },
        .region_bridge => {
            // Structural region work is zero, but selection charges max(local, 1).
            // Zero region work advances the barren run even when local is nonzero.
            try a.cmpRegImm32(.r8, 0);
            const local_nonzero = try a.label();
            try a.jcc(.ne, local_nonzero);
            try a.movRegImm64(.r8, 1);
            a.bind(local_nonzero);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "selection_work"), .r8);
            try a.cmpRegMem(.r8, .rax, @offsetOf(SilentExitMetadata, "min_useful"));
            try a.jcc(.b, qualified_done);
            try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "qualifying_rows"));
            a.bind(qualified_done);
            try a.cmpQwordMemImm8(.rax, @offsetOf(SilentExitMetadata, "barren_exempt"), 0);
            try a.jcc(.ne, zero_done);
            try a.incMemQword(.rdx, @offsetOf(NativeResult, "cur_zero_run"));
            try a.jmp(zero_done);
        },
        // Doc 89 §6.15 item 5 (corrected, round 10): an armed exit
        // materializes, so an own-record exit is charged this way too.
        .exit_side => {
            // Doc 56 §4.8.2 item 4, the `.exit_side` replay row byte for
            // byte: the parent's laps plus the interrupted iteration,
            // committed forward at `P`. region_work += local + 1;
            // selection_work += local + 1; qualifying when local + 1 >=
            // min_useful; the work is never zero, so the barren run resets.
            // r8 = local + 1 is built after `last_local` was stored above;
            // the shared tail reloads r8 before reading it.
            try a.incReg(.r8);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "region_work"), .r8);
            try a.addMemReg(.rcx, @offsetOf(SilentSummaryCell, "selection_work"), .r8);
            try a.cmpRegMem(.r8, .rax, @offsetOf(SilentExitMetadata, "min_useful"));
            try a.jcc(.b, qualified_done);
            try a.incMemQword(.rcx, @offsetOf(SilentSummaryCell, "qualifying_rows"));
            a.bind(qualified_done);
            try a.cmpQwordMemImm8(.rax, @offsetOf(SilentExitMetadata, "barren_exempt"), 0);
            try a.jcc(.ne, zero_done);
            try a.jmp(reset_zero);
        },
    }
    a.bind(reset_zero);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "cur_zero_run"), 0);
    a.bind(zero_done);

    try a.incMemQword(.rdx, @offsetOf(NativeResult, "silent_transitions"));
    try a.movRegMem(.r8, .rdx, @offsetOf(NativeResult, "silent_transitions"));
    try a.cmpRegMem(.r8, .rdx, @offsetOf(NativeResult, "silent_budget"));
    try a.jcc(.ae, exhausted);
    try a.movRegMem(.r8, .rdx, @offsetOf(NativeResult, "cur_zero_run"));
    // Final round-5 barren comparison is absolute: cur_zero_run >= max_barren_run,
    // with max_barren_run staged directly in barren_budget.
    try a.cmpRegMem(.r8, .rdx, @offsetOf(NativeResult, "barren_budget"));
    try a.jcc(.ae, exhausted);

    // Continue through the same per-exit slot as the reporting path.
    try a.movRegMem(.rax, .rax, @offsetOf(SilentExitMetadata, "slot"));
    try a.movRegMem(.rax, .rax, 0);
    try a.jmpReg(.rax);

    a.bind(exhausted);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
    try a.movRegImm64(.rax, @bitCast(@as(u64, shared_exit)));
    try a.jmpReg(.rax);
}

pub fn nativeExitLabel(a: *x64.Assembler, exit_labels: []?x64.Label, instr_idx: usize) !x64.Label {
    if (exit_labels[instr_idx]) |l| return l;
    const l = try a.label();
    exit_labels[instr_idx] = l;
    return l;
}

pub fn jccNativeExit(a: *x64.Assembler, exit_labels: []?x64.Label, instr_idx: usize, cc: x64.Cond) !void {
    try a.jcc(cc, try nativeExitLabel(a, exit_labels, instr_idx));
}

pub fn jmpNativeExit(a: *x64.Assembler, exit_labels: []?x64.Label, instr_idx: usize) !void {
    try a.jmp(try nativeExitLabel(a, exit_labels, instr_idx));
}

pub fn nativeLinkedLoopDoneLabel(a: *x64.Assembler, linked_loop_done_labels: []?x64.Label, instr_idx: usize) !x64.Label {
    if (linked_loop_done_labels[instr_idx]) |l| return l;
    const l = try a.label();
    linked_loop_done_labels[instr_idx] = l;
    return l;
}

pub fn isNumericForLoopDoneGuard(t: *const Trace, instr_idx: usize) bool {
    return t.isNumericForLoopDoneGuard(instr_idx);
}

/// Part A-v (doc 17 §A2.1/§A2.3): true for a trace-local composite outer-loop
/// re-test whose bridge has at least one dominance-safe slot update to commit.
///
/// "Same-proto outer re-test" is represented without region metadata: committed
/// guard provenance must identify a source-level branch condition owned by the
/// anchor proto, and its post-fetch PC must precede this continuation's anchor.
/// This excludes inlined-callee guards, forward branches, and numeric-for
/// loop-done guards. The set E is the slot-bound phi set whose update ref was
/// defined before the guard; a slot-bound phi is precisely a value live at the
/// trace successor/back-edge. Internal phis do not name VM slots and are
/// excluded. A ref defined before the guard does NOT prove its slot was written
/// before it (konst interning, CSE), so candidacy also requires E to agree with
/// the guard's exit snapshot (`TraceCode.bridgeMatchesExitSnapshot`).
pub fn isCompositeBridgeCandidate(t: *const Trace, instr_idx: usize) bool {
    return t.classifyBridgeCandidate(instr_idx);
}

pub const CALLOUT_SAVED_GP = ngalloc.CALLOUT_SAVED_GP;

/// Save every SysV caller-saved home the JIT body may keep live across a
/// mid-body callout — rdi/rsi (SoA bases), rdx (*NativeResult), and the
/// r8–r11 / xmm2–xmm15 the allocation placed a value in
/// (`callout_gp_mask`/`callout_xmm_mask`) — into the pre-reserved
/// `callout_save_base` frame area. Shared by every `BodyCallout` lowering
/// (doc 23 D4 generalized this out of the href callout); paired with
/// `emitCalloutRestore`.
pub fn emitCalloutSave(a: *x64.Assembler, alloc: *const Alloc) !void {
    std.debug.assert(alloc.callout_save_count != 0); // save area must be reserved
    var off: u32 = alloc.callout_save_base;
    // rdi (tags base), rsi (payloads base), rdx (*NativeResult).
    try a.movMemReg(.rsp, @intCast(off * 8), .rdi);
    off += 1;
    try a.movMemReg(.rsp, @intCast(off * 8), .rsi);
    off += 1;
    try a.movMemReg(.rsp, @intCast(off * 8), .rdx);
    off += 1;
    // Every caller-saved GP register (r8–r11) any value lives in, not just
    // homes — transients in these registers may be live across the callout.
    for (CALLOUT_SAVED_GP) |r| {
        if (alloc.callout_gp_mask & ngalloc.regBit(r) == 0) continue;
        try a.movMemReg(.rsp, @intCast(off * 8), r);
        off += 1;
    }
    // Every allocated XMM (xmm2–xmm15): same reasoning — a transient float
    // live across the callout would be clobbered.
    for (XMM_ALLOC_ORDER) |r| {
        if (alloc.callout_xmm_mask & ngalloc.regBit(r) == 0) continue;
        try a.movsdMemReg(.rsp, @intCast(off * 8), r);
        off += 1;
    }
    // Sanity: we used exactly the reserved number of slots.
    std.debug.assert(off == alloc.callout_save_base + alloc.callout_save_count);
}

/// Extract the C-ABI return type of a callee function or function-pointer type.
pub fn CalloutReturnType(comptime FnOrPtr: type) type {
    return switch (@typeInfo(FnOrPtr)) {
        .@"fn" => |f| f.return_type.?,
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"fn" => |f| f.return_type.?,
            else => @compileError("expected function or function pointer, got " ++ @typeName(FnOrPtr)),
        },
        else => @compileError("expected function or function pointer, got " ++ @typeName(FnOrPtr)),
    };
}

/// Widen a SysV x86-64 integer/bool/enum/pointer return value from `src`
/// (typically `.rax`) into `dst`, using the EXACT ABI width of `Ret`.
///
/// The SysV x86-64 ABI leaves upper bits above the return type's width
/// undefined (e.g. bits 32..63 of `rax` for `u32` / `enum(u32)` returns).
/// Deriving the move/extension instruction from `Ret` at comptime ensures no
/// callout can compare or store uninitialized upper bits, or silently
/// truncate a wider enum/integer.
pub fn emitCopyReturn(a: *x64.Assembler, dst: x64.Reg, src: x64.Reg, comptime Ret: type) !void {
    switch (@typeInfo(Ret)) {
        .bool => try a.movzxRegReg8(dst, src),
        .pointer => if (dst != src) try a.movRegReg(dst, src),
        .@"enum" => |e| try emitCopyReturn(a, dst, src, e.tag_type),
        .int => |int| switch (int.bits) {
            8 => if (int.signedness == .unsigned)
                try a.movzxRegReg8(dst, src)
            else
                try a.movsxRegReg8(dst, src),
            16 => if (int.signedness == .unsigned)
                try a.movzxRegReg16(dst, src)
            else
                try a.movsxRegReg16(dst, src),
            32 => if (int.signedness == .unsigned)
                try a.movRegReg32(dst, src)
            else
                try a.movsxdRegReg(dst, src),
            64 => if (dst != src) try a.movRegReg(dst, src),
            else => @compileError("unsupported C-ABI return width: " ++ @typeName(Ret)),
        },
        else => @compileError("unsupported C-ABI integer return type: " ++ @typeName(Ret)),
    }
}

/// Copy a C-ABI callout's return register into `dst`, deriving the exact
/// zero/sign-extension width from `CalleeFn`'s return type.
pub fn emitCopyCalloutReturn(a: *x64.Assembler, dst: x64.Reg, src: x64.Reg, comptime CalleeFn: type) !void {
    try emitCopyReturn(a, dst, src, CalloutReturnType(CalleeFn));
}

/// Restore everything `emitCalloutSave` saved, in reverse order. Deliberately
/// never touches rax/rcx (GP scratch) or xmm0/xmm1 (float scratch): a callout
/// stashes its result there so it survives the restore. Restore must happen
/// BEFORE any result check that can side-exit — the deopt flush at
/// `jccNativeExit` relies on slot homes being correct.
pub fn emitCalloutRestore(a: *x64.Assembler, alloc: *const Alloc) !void {
    var off: u32 = alloc.callout_save_base + alloc.callout_save_count;
    {
        var ri: usize = XMM_ALLOC_ORDER.len;
        while (ri > 0) {
            ri -= 1;
            if (alloc.callout_xmm_mask & ngalloc.regBit(XMM_ALLOC_ORDER[ri]) == 0) continue;
            off -= 1;
            try a.movsdRegMem(XMM_ALLOC_ORDER[ri], .rsp, @intCast(off * 8));
        }
    }
    {
        var ri: usize = CALLOUT_SAVED_GP.len;
        while (ri > 0) {
            ri -= 1;
            if (alloc.callout_gp_mask & ngalloc.regBit(CALLOUT_SAVED_GP[ri]) == 0) continue;
            off -= 1;
            try a.movRegMem(CALLOUT_SAVED_GP[ri], .rsp, @intCast(off * 8));
        }
    }
    off -= 1;
    try a.movRegMem(.rdx, .rsp, @intCast(off * 8));
    off -= 1;
    try a.movRegMem(.rsi, .rsp, @intCast(off * 8));
    off -= 1;
    try a.movRegMem(.rdi, .rsp, @intCast(off * 8));
    std.debug.assert(off == alloc.callout_save_base);
}

/// Emit the mid-body callout for a float-kernel producer (`fsin`/`fcos`
/// unary; `pow` and doc 25's float `mod`/`idiv` binary — doc 23 D4). The native body calls THE SAME noinline
/// `fmath` kernel tier-0 and tier-1a execute — never an inline SSE
/// re-derivation — so cross-tier bit-identity holds by construction (there is
/// exactly one compiled body of each kernel in the process). SysV float call:
/// operands in xmm0(/xmm1), result in xmm0; the restore only touches xmm2–xmm15 /
/// r8–r11 / rdi/rsi/rdx, so the result rides through it in xmm0. No side-exit:
/// the operand is a proven numeric (dominating `guard_float`/`guard_int`) and
/// the kernel is total (NaN in → NaN out).
pub fn emitFloatCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    ins: trace.IrInstr,
    i: usize,
) !void {
    try emitCalloutSave(a, alloc);

    // arg0: the proven-numeric operand into xmm0 (== XMM_SCRATCH0); a proven
    // int promotes via the shared cvtsi2sd discipline. The two-arg kernels
    // (`pow`, and doc 25's float mod/idiv) additionally stage their second
    // operand into xmm1 — staging order is safe because operand homes are
    // never the scratch XMMs.
    const is_binary = ins.op == .pow or ins.op == .mod or ins.op == .idiv or ins.op == .flogb or ins.op == .fatan2 or ins.op == .rem;
    try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), kinds[ins.a]);
    if (is_binary)
        try floatOperandToXmm(a, XMM_SCRATCH1, placeOfRef(alloc, ins.b), kinds[ins.b]);

    // Call the fmath kernel via an absolute address in rax. Same alignment
    // dance as emitHrefCallout: the body runs with rsp % 16 == 8, SysV wants
    // rsp % 16 == 0 at the call.
    const kernel: usize = switch (ins.op) {
        .fsin => @intFromPtr(&fmath.sinRuntime),
        .fcos => @intFromPtr(&fmath.cosRuntime),
        .fexp => @intFromPtr(&fmath.expRuntime),
        .flog => @intFromPtr(&fmath.logRuntime),
        .flogb => @intFromPtr(&fmath.logBaseRuntime),
        .ftan => @intFromPtr(&fmath.tanRuntime),
        .fasin => @intFromPtr(&fmath.asinRuntime),
        .facos => @intFromPtr(&fmath.acosRuntime),
        .fatan2 => @intFromPtr(&fmath.atan2Runtime),
        .rem => @intFromPtr(&fmath.remRuntime),
        .ftrunc => @intFromPtr(&fmath.truncRuntime),
        .fmodf_frac => @intFromPtr(&fmath.modfFracRuntime),
        .pow => @intFromPtr(&fmath.powRuntime),
        .mod => @intFromPtr(&fmath.fmodRuntime),
        .idiv => @intFromPtr(&fmath.floordivRuntime),
        else => unreachable,
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(kernel));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    // Result is in xmm0; restore (which leaves xmm0 alone), then home it.
    try emitCalloutRestore(a, alloc);
    switch (placeOfRef(alloc, i)) {
        .xmm => |x| if (x != XMM_SCRATCH0) try a.movapsRegReg(x, XMM_SCRATCH0),
        .mem => |m| try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0),
        .reg, .imm, .fk => unreachable, // a float result never homes in a GP register
    }
}

/// Doc 35: emit the mid-body callout for `ffloor`/`fceil`. Unlike
/// `emitFloatCallout` (which produces a float in xmm0), these kernels
/// return an i64 in rax (SysV integer return convention). The caller
/// then checks for the out-of-range sentinel (`FLOOR_CEIL_SENTINEL =
/// minInt(i64)`) and side-exits if hit. Result lands in a GP register
/// home, not an XMM.
pub fn emitFloorCeilCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    // arg0: the proven-numeric operand into xmm0.
    try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), kinds[ins.a]);

    // Call the fmath kernel (f64→i64, result in rax).
    const kernel: usize = switch (ins.op) {
        .ffloor => @intFromPtr(&fmath.floorRuntime),
        .fceil => @intFromPtr(&fmath.ceilRuntime),
        else => unreachable,
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(kernel));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    comptime std.debug.assert(CalloutReturnType(@TypeOf(fmath.floorRuntime)) == CalloutReturnType(@TypeOf(fmath.ceilRuntime)));
    try emitCopyCalloutReturn(a, .rax, .rax, @TypeOf(fmath.floorRuntime));

    // Restore callee-saved regs (rax is the return value, not clobbered
    // by the restore — the restore touches only r8–r11/rdi/rsi/rdx/xmm2+).
    try emitCalloutRestore(a, alloc);

    // Sentinel check: rax == minInt(i64) → side-exit. Use `movabs rcx, sentinel`
    // + `cmp rax, rcx` → je exit. rcx is a scratch register.
    const sentinel: i64 = fmath.FLOOR_CEIL_SENTINEL;
    try a.movRegImm64(.rcx, @bitCast(sentinel));
    try a.cmpRegReg(.rax, .rcx);
    try jccNativeExit(a, exit_labels, i, .e); // equal → out-of-range → side-exit

    // Home the result (an integer) in the allocated GP register or spill.
    try regToPlace(a, placeOfRef(alloc, i), .rax);
}

/// doc 25 D1: inline int `%` / `//`. `cqo`/`idiv` + the floor adjustment
/// reproduce `@mod`/`@divFloor` exactly for every non-special pair; the two
/// specials are handled without ever reaching the (trapping) hardware
/// instruction: a ZERO divisor side-exits at this instruction (tier-0
/// re-raises `DivisionByZero` from the same exit snapshot tier-1a errors
/// at), and `(minInt, -1)` materializes the oracle's DEFINED value inline
/// (`mod` → 0, `idiv` → minInt) and CONTINUES — tier-1a doesn't exit there,
/// so native must not either (codex blocker, doc 25). `idiv` clobbers
/// rdx:rax, and rdx carries the live `*NativeResult`, so rdx is parked in
/// the allocator-owned `div_save` frame slot for the duration; rax/rcx are
/// body scratch. A trace that gave rdx to the body (`ngalloc.AbiValue`)
/// parks nothing: `*NativeResult` is in its cell, which the exit stubs
/// reload, and no body value in rdx spans a division. The result
/// canonically ends in rax on every path.
pub fn emitIntDivMod(
    a: *x64.Assembler,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    const park: ?i32 = if (alloc.div_save) |s| @as(i32, @intCast(s)) * 8 else null;
    std.debug.assert((park == null) == (alloc.abiDisp(.result) != null));
    // Park rdx. The mov leaves rdx itself intact, so the zero-divisor exit
    // below still runs with a valid *NativeResult in rdx.
    if (park) |d| try a.movMemReg(.rsp, d, .rdx);
    try placeToReg(a, .rax, placeOfRef(alloc, ins.a)); // dividend
    try placeToReg(a, .rcx, placeOfRef(alloc, ins.b)); // divisor
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .e); // y == 0 → tier-0 raises
    // (minInt, -1) probe. rdx is clobbered from here on — no exit until it
    // is restored at the end.
    const go = try a.label();
    const done = try a.label();
    try a.movRegImm64(.rdx, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
    try a.xorRegReg(.rdx, .rax); // 0 iff dividend == minInt
    try a.jcc(.ne, go);
    try a.cmpRegImm32(.rcx, -1);
    try a.jcc(.ne, go);
    // The pair: mod/rem → 0; idiv → minInt (rax already holds the dividend).
    if (ins.op == .mod or ins.op == .rem) try a.xorRegReg(.rax, .rax);
    try a.jmp(done);
    a.bind(go);
    try a.cqo();
    try a.idivReg(.rcx); // rax = trunc quotient, rdx = trunc remainder
    // `rem` (math.fmod) keeps the truncated remainder directly in rdx.
    // `mod`/`idiv` apply Lua's floor adjust: rem != 0 and sign(rem) != sign(divisor).
    if (ins.op == .rem) {
        try a.movRegReg(.rax, .rdx);
    } else if (ins.op == .mod) {
        // Result = remainder (+ divisor when adjusting), canonicalized into
        // rax; the truncated quotient is dead → xor scratch.
        const move = try a.label();
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, move);
        try a.movRegReg(.rax, .rdx);
        try a.xorRegReg(.rax, .rcx);
        try a.jcc(.ns, move); // same signs → no adjust
        try a.addRegReg(.rdx, .rcx); // rem += divisor
        a.bind(move);
        try a.movRegReg(.rax, .rdx);
    } else {
        // Result = quotient (already rax); the remainder is dead after the
        // sign test → clobber it.
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, done);
        try a.xorRegReg(.rdx, .rcx);
        try a.jcc(.ns, done); // same signs → no adjust
        try a.subRegImm32(.rax, 1); // quot -= 1
    }
    a.bind(done);
    try regToPlace(a, placeOfRef(alloc, i), .rax); // home is never rax/rcx/rdx
    if (park) |d| try a.movRegMem(.rdx, .rsp, d); // unpark
}

/// Emit the mid-body callout for an allocating interned-string producer
/// (`tostr_int`/`tostr_num` — doc 24 D5). Same shape as `emitHrefCallout`:
/// save, SysV args (rdi = the baked `*Heap`; the guarded scalar in rsi for the
/// int body, xmm0 for the float body), call the shared noinline `stralloc`
/// body through an absolute pointer, stash the `StrResult` across the
/// restore, then test-and-exit (`emitStrResultCheck`). A failure word is OOM
/// with a CLEAN id stream (no `Heap.link` preceded the fallible step —
/// stralloc.zig's audit): the ordinary deopt exit resumes tier-0 at the
/// header and the replay re-raises the OOM; a precise trace's stub raises it
/// in place. On success the `*GcHeader` (kind `.heap`) lands in the op's home.
pub fn emitTostrCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    // Stage the operand BEFORE overwriting rdi (a `.mem` home reads via rsp,
    // untouched by the save; a `.reg` home is r8–r11, also untouched).
    if (ins.op == .tostr_int) {
        try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    } else {
        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), kinds[ins.a]);
    }
    // arg0: the Heap, baked absolute (stable for the VM's lifetime).
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));

    // Call the stralloc body via an absolute address in rax. Same alignment
    // dance as emitHrefCallout (body runs with rsp % 16 == 8).
    const body: usize = switch (ins.op) {
        .tostr_int => @intFromPtr(&stralloc.tostrIntRuntime),
        .tostr_num => @intFromPtr(&stralloc.tostrNumRuntime),
        else => unreachable,
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(body));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    try emitStrResultCheck(a, alloc, i, exit_labels);
}

pub const isStrAllocOp = trace_ir.isStrAllocOp;

/// The shared post-call tail of every allocating stralloc callout (doc 45
/// D5): the shim returned a `StrResult` word in rax. The result check must
/// come AFTER the restore (the deopt flush relies on slot homes being
/// correct), so stash it in rcx — scratch, never a home, untouched by the
/// restore. A word below `StrResult.fail_limit` (unsigned) is a failure →
/// this instruction's exit. An ordinary stub ignores rcx (tier-0 replays the
/// iteration); a PRECISE stub is entered straight from the `jcc` with rcx
/// intact and splits on it: 0 (a decline) resumes, nonzero is the Status it
/// raises (`.raise`). Otherwise rcx is the `*GcHeader`.
pub fn emitStrResultCheck(
    a: *x64.Assembler,
    alloc: *const Alloc,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCopyReturn(a, .rcx, .rax, stralloc.StrResult);
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, @intCast(stralloc.StrResult.fail_limit));
    try jccNativeExit(a, exit_labels, i, .b); // failure word → side-exit / raise
    try regToPlace(a, placeOfRef(alloc, i), .rcx);
}

/// Emit the mid-body callout for a snew-class producer (`ssub`/`srev`/
/// `schar1`/`srep2` — doc 24 D4/c3 — and, doc 26, the case producers
/// `supper`/`slower`, which ride srev's exact arg shape). Same shape as
/// `emitTostrCallout`: save,
/// SysV args (rdi = the baked `*Heap`, then the op's operands), call the
/// shared noinline `stralloc` shim — which calls THE SAME core tier-0 runs —
/// through an absolute pointer, stash the `StrResult` across the restore,
/// then test-and-exit (`emitStrResultCheck`). Both D5 failure arms (OOM, or
/// the tier-0 raise: invalid codepoint — a decline) leave a CLEAN id stream
/// (no `Heap.link` preceded the fallible step — stralloc.zig's audit): the
/// ordinary deopt exit resumes tier-0 at the header and the replay re-raises
/// the identical error (or re-hits the OOM) at the same logical point; a
/// precise stub raises the OOM in place and resumes the decline. On success
/// the fresh-or-interned `*GcHeader` (kind `.heap`) lands in the op's home.
///
/// Operand staging is hazard-free in any order: homes are r8–r11 / rbp /
/// r12–r15 / rsp-relative spills — never rsi/rdx/rcx (reserved) — and the
/// save wrote rdi/rsi/rdx to the frame already. rcx doubles as ssub's fourth
/// arg AND the post-call `runtime_error` stash; the call consumes the arg
/// before the stash is written, so there is no conflict.
pub fn emitSnewCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    // arg1 (rsi): the string `*GcHeader` (ssub/srev/srep2) or the codepoint
    // int (schar1) — `ins.a` in every shape.
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    switch (ins.op) {
        // ssub(heap, s, i, j): start in rdx, end in rcx (the aux ref — the one
        // three-operand op; analyzeInner extended its liveness to here).
        .ssub, .tconcat, .sgsub => {
            try placeToReg(a, .rdx, placeOfRef(alloc, ins.b));
            try placeToReg(a, .rcx, placeOfRef(alloc, @intCast(ins.aux)));
        },
        // srep2(heap, s, n): count in rdx.
        .srep2, .sjpart, .sjoin, .sfmt => try placeToReg(a, .rdx, placeOfRef(alloc, ins.b)),
        .srev, .schar1, .supper, .slower, .sencode, .sdecode => {},
        else => unreachable,
    }
    // arg0: the Heap, baked absolute (stable for the VM's lifetime).
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));

    // Call the stralloc shim via an absolute address in rax. Same alignment
    // dance as emitHrefCallout (body runs with rsp % 16 == 8).
    const body: usize = switch (ins.op) {
        .ssub => @intFromPtr(&stralloc.ssubRuntime),
        .srev => @intFromPtr(&stralloc.srevRuntime),
        .schar1 => @intFromPtr(&stralloc.schar1Runtime),
        .srep2 => @intFromPtr(&stralloc.srep2Runtime),
        .sjpart => @intFromPtr(&stralloc.sjpartRuntime),
        .sjoin => @intFromPtr(&stralloc.sjoinRuntime),
        .supper => @intFromPtr(&stralloc.supperRuntime),
        .slower => @intFromPtr(&stralloc.slowerRuntime),
        .sencode => @intFromPtr(&stralloc.sencodeRuntime),
        .sdecode => @intFromPtr(&stralloc.sdecodeRuntime),
        .tconcat => @intFromPtr(&stralloc.tconcatRuntime),
        .sgsub => @intFromPtr(&stralloc.sgsubRuntime),
        .sfmt => @intFromPtr(&stralloc.sfmtRuntime),
        else => unreachable,
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(body));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    try emitStrResultCheck(a, alloc, i, exit_labels);
}

/// Emit the mid-body callout for `sconcat` (`a .. b`):
/// - Fast path when both operands are proven strings: 3-arg `sconcatStrRuntime(heap, sa, sb)`.
/// - General path when either operand is int/float: hazard-free 5-arg `sconcatRuntime(heap, tag_a, pay_a, tag_b, pay_b)`.
pub fn emitSconcatCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    const ka = kinds[ins.a];
    const kb = kinds[ins.b];
    try emitCalloutSave(a, alloc);
    const body: usize = if (ka == .heap and kb == .heap) blk: {
        try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
        try placeToReg(a, .rdx, placeOfRef(alloc, ins.b));
        try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
        break :blk @intFromPtr(&stralloc.sconcatStrRuntime);
    } else blk: {
        // Hazard-free 5-arg staging: `rdx` is never a home, so reading `ins.a`
        // into `rdx` first leaves `r8` free for `ins.b` even if `ins.a` lived in `r8`.
        try stagePayloadToReg(a, .rdx, placeOfRef(alloc, ins.a), ka);
        try stagePayloadToReg(a, .r8, placeOfRef(alloc, ins.b), kb);
        try a.movRegImm32(.rsi, valueTagOfKind(ka));
        try a.movRegImm32(.rcx, valueTagOfKind(kb));
        try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
        break :blk @intFromPtr(&stralloc.sconcatRuntime);
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(body));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitStrResultCheck(a, alloc, i, exit_labels);
}

/// Emit the mid-body callout for `scp` (`string.codepoint`, single result —
/// doc 26 D4). A SEPARATE emitter, not a mode flag on `emitSnewCallout`,
/// because the shape differs on every axis that matters: no heap argument
/// (`scpRuntime` is the one non-allocating stralloc shim — args (s, i, j) in
/// rdi/rsi/rdx), an int result rather than a `*GcHeader`, and the failure
/// sentinel is −1 rather than null — compared FULL-WIDTH signed (`cmp r64,
/// imm32` sign-extends, so this is a 64-bit compare; a real codepoint is
/// 0…0x10FFFF and can never alias it). −1 (empty range) side-exits and tier-0
/// replays the call to its nil result — through whatever continuation follows
/// (nil-consuming or raising), which native never needs to know.
///
/// Operand staging is hazard-free: homes are r8–r11 / rbp / r12–r15 /
/// rsp-relative spills — never rdi/rsi/rdx — and `emitCalloutSave` wrote
/// rdi/rsi (the SoA bases) to the frame already, so loading the three arg
/// registers in any order clobbers no unread source.
pub fn emitScpCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    // scpRuntime(s, i, j) or scodesStepRuntime(s, pos): string in rdi, int in rsi.
    try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.b));
    if (ins.op == .scp)
        try placeToReg(a, .rdx, placeOfRef(alloc, @intCast(ins.aux)));

    // Call the shim via an absolute address in rax. Same alignment dance as
    // emitHrefCallout (body runs with rsp % 16 == 8).
    const body: usize = if (ins.op == .scp) @intFromPtr(&stralloc.scpRuntime) else @intFromPtr(&stralloc.scodesStepRuntime);
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(body));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    // rax = the codepoint, or −1 (empty range). The result check must come
    // AFTER the restore (the deopt flush relies on slot homes being correct),
    // so stash it in rcx — scratch, never a home, untouched by the restore.
    comptime std.debug.assert(CalloutReturnType(@TypeOf(stralloc.scpRuntime)) == CalloutReturnType(@TypeOf(stralloc.scodesStepRuntime)));
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(stralloc.scpRuntime));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, -1);
    try jccNativeExit(a, exit_labels, i, .e); // −1 → side-exit, tier-0 replays to nil
    try regToPlace(a, placeOfRef(alloc, i), .rcx);
}

/// Emit the mid-body callout for a doc 30 match op (`sfindp`/`smatch`/
/// `sgmatch`) — the status-result class. One emitter for the three because
/// they share the whole protocol and differ only in arg staging and the
/// success predicate: save, SysV args, call the shared noinline `stralloc`
/// shim (the SAME core every tier runs — P3), stash the i64 result across the
/// restore in rcx (scratch, never a home), then test-and-exit:
///
/// - `sfindp(s, init, pat)` — heap-FREE. Success is a 1-based char index
///   ≥ 1; every failure status is negative and 0 is never returned, so
///   `result ≤ 0 → exit` (full-width signed — `cmp r64, imm32`).
/// - `smatch(heap, s, init, pat)` — fills `heap.match_scratch`. Success is
///   exactly 0 (`≠ 0 → exit`; positives are never returned).
/// - `sgmatch(heap, state, expected_pat)` — one composite gmatch-iterator
///   step, read-only on the state. `expected_pat` is the record-time pattern
///   konst (`t.consts[aux]`), resolved HERE at emission to a baked
///   `*GcHeader` (stable: non-moving GC, consts rooted by the trace) — the
///   shim's identity check replaces `guard_sid` on this path (round-2 B02).
///   Success is exactly 0; a no-match end-of-iteration is a negative status
///   → side-exit, and tier-0's replay produces the loop-ending nil itself.
///
/// Every negative status (doc 30 M03: no_match, malformed, …, bad_init)
/// side-exits with a CLEAN id stream — none of the three shims links — and
/// tier-0 replays the iteration, re-raising any matcher error itself at the
/// same logical point.
///
/// Operand staging is hazard-free in any order: homes are r8–r11 / rbp /
/// r12–r15 / rsp-relative spills — never the arg registers — and the save
/// wrote rdi/rsi/rdx to the frame already. rcx doubles as smatch's fourth
/// arg AND the result stash (the ssub precedent): the call consumes the arg
/// before the stash is written.
pub fn emitMatchCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    t: *const Trace,
    heap: ?*gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    switch (ins.op) {
        // sfindpRuntime(s, init, pat): heap-free three-arg shape.
        .sfindp => {
            try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));
            try placeToReg(a, .rsi, placeOfRef(alloc, ins.b));
            try placeToReg(a, .rdx, placeOfRef(alloc, @intCast(ins.aux)));
        },
        // smatchRuntime(heap, s, init, pat): heap first, pattern in rcx.
        .smatch => {
            try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
            try placeToReg(a, .rdx, placeOfRef(alloc, ins.b));
            try placeToReg(a, .rcx, placeOfRef(alloc, @intCast(ins.aux)));
            try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap.?))));
        },
        // sgmatchRuntime(heap, state, expected_pat): the pattern is baked.
        .sgmatch => {
            try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
            const pat = t.consts[@intCast(ins.aux)].asHeap();
            try a.movRegImm64(.rdx, @bitCast(@as(u64, @intFromPtr(pat))));
            try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap.?))));
        },
        else => unreachable,
    }

    const body: usize = switch (ins.op) {
        .sfindp => @intFromPtr(&stralloc.sfindpRuntime),
        .smatch => @intFromPtr(&stralloc.smatchRuntime),
        .sgmatch => @intFromPtr(&stralloc.sgmatchRuntime),
        else => unreachable,
    };
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(body));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    // The result check must come AFTER the restore (the deopt flush relies on
    // slot homes being correct), so stash the status in rcx.
    comptime {
        const R = CalloutReturnType(@TypeOf(stralloc.sfindpRuntime));
        std.debug.assert(CalloutReturnType(@TypeOf(stralloc.smatchRuntime)) == R);
        std.debug.assert(CalloutReturnType(@TypeOf(stralloc.sgmatchRuntime)) == R);
    }
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(stralloc.sfindpRuntime));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    if (ins.op == .sfindp)
        try jccNativeExit(a, exit_labels, i, .le) // ≤ 0 → side-exit
    else
        try jccNativeExit(a, exit_labels, i, .ne); // ≠ 0 → side-exit
    try regToPlace(a, placeOfRef(alloc, i), .rcx);
}

/// Emit the mid-body callout for `scap_str` (doc 30): intern the span in
/// scratch slot `ins.b`. The snew protocol verbatim — save, args (rdi = the
/// baked `*Heap`, rsi = the slot IMMEDIATE), call `scapStrRuntime`, then the
/// shared `emitStrResultCheck` tail (a failure word → this op's exit: an OOM or a
/// stale-scratch decline, neither preceded by a `Heap.link`, so the id stream
/// is clean). Emitted even when the capture is dead (B02: `.alloc` ops
/// execute for id-stream fidelity — tropt never DCEs it).
pub fn emitScapStrCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    try a.movRegImm64(.rsi, @as(i64, ins.b));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));

    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&stralloc.scapStrRuntime))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    try emitStrResultCheck(a, alloc, i, exit_labels);
}

/// Emit the mid-body callout for `str2num_i`/`str2num_f` (doc 30): the ONE
/// `arith.toNumber` core on a proven-string operand. `str2numRuntime` returns
/// the two-eightbyte `Str2NumResult` in rax (status) : rdx (raw value bits) —
/// SysV small-struct return. Both must survive the restore, and the restore
/// overwrites rdx (the parked `*NativeResult`), so the stash is: status →
/// rcx, value bits → rax (neither is touched by the restore). The recorder
/// baked the OBSERVED kind into the op — status ≠ expected (wrong kind, or
/// −1 = not a number) side-exits, and tier-0's replay produces the other
/// kind / the nil / the raise itself. Heap-free, pure, no id-stream impact.
pub fn emitStr2NumCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));

    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&stralloc.str2numRuntime))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    comptime std.debug.assert(CalloutReturnType(@TypeOf(stralloc.str2numRuntime)) == stralloc.Str2NumResult);
    try emitCopyReturn(a, .rcx, .rax, @FieldType(stralloc.Str2NumResult, "status"));
    try emitCopyReturn(a, .rax, .rdx, @FieldType(stralloc.Str2NumResult, "value"));
    try emitCalloutRestore(a, alloc);
    const expected: i32 = if (ins.op == .str2num_i) 0 else 1;
    try a.cmpRegImm32(.rcx, expected);
    try jccNativeExit(a, exit_labels, i, .ne); // kind mismatch / non-number → exit
    // Home the value: int → GP/spill via the shared path; float → the raw
    // f64 bits movq into the XMM home (or a raw 8-byte spill store — bits
    // are bits). A float result never homes in a GP register.
    if (ins.op == .str2num_i) {
        try regToPlace(a, placeOfRef(alloc, i), .rax);
    } else switch (placeOfRef(alloc, i)) {
        .xmm => |x| try a.movqXmmReg(x, .rax),
        .mem => |m| try a.movMemReg(.rsp, m.frameDisp(), .rax),
        .reg, .imm, .fk => unreachable,
    }
}

/// Emit the mid-body callout for `sgm_setpos` (doc 30 §6): commit the gmatch
/// cursor into the state's slot 3 — the deferred store, sunk below every
/// guard, so reaching it means the iteration is committed. `sgmSetposRuntime`
/// re-verifies the B03 cell shape (in-lane `.value` int cell) and writes an
/// int over an int — no GC barrier, no allocation. 0 = written; a negative
/// status (bad_layout — the shape raced away) side-exits with NOTHING
/// written, and tier-0 replays the whole iteration. Value-less: no home.
pub fn emitSgmSetposCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    try emitCalloutSave(a, alloc);

    try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.b));

    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&stralloc.sgmSetposRuntime))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(stralloc.sgmSetposRuntime));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .ne); // bad_layout → side-exit
}

/// Emit the per-iteration hash-cell resolution call-out for a `.heap`-rooted href.
/// The sequence saves all live caller-saved homes (rdi/rsi SoA bases + GP + XMM)
/// into the pre-reserved frame area, sets up SysV ABI arguments, calls
/// `resolveHashCell`, restores, checks the result, and stores the cell pointer in
/// the href's home. On a 0 return (cell not found) the trace side-exits.
pub fn emitHrefCallout(
    a: *x64.Assembler,
    t: *const Trace,
    alloc: *const Alloc,
    kinds: []const Kind,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    _ = kinds;

    // 1. Save all caller-saved homes into the reserved frame area.
    try emitCalloutSave(a, alloc);

    // 2. Set up SysV ABI arguments:
    //    rdi = *GcHeader (table pointer, `.ptr` or `.heap`)
    //    rsi = key tag bits (`TAG_HEAP` for a dynamic string key, else konst tag)
    //    rdx = key payload bits (dynamic string `*GcHeader` or konst payload)
    // Stage operands through scratch rax/rcx first so a dynamic key living in
    // rdi cannot be clobbered before it is moved into rdx.
    const key_ins = t.instrs[ins.b];
    if (key_ins.op == .konst) {
        const key = t.consts[@intCast(key_ins.aux)];
        const key_tag: u64 = @intFromEnum(key.tag);
        const key_payload: u64 = key.payload.bits;
        try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));
        try a.movRegImm64(.rsi, @bitCast(key_tag));
        try a.movRegImm64(.rdx, @bitCast(key_payload));
    } else {
        try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.movRegReg(.rdi, .rax);
        try a.movRegImm64(.rsi, TAG_HEAP);
        try a.movRegReg(.rdx, .rcx);
    }

    // 3. Call resolveHashCell via an absolute address in rax.
    // The JIT body runs with rsp % 16 == 8 (return-address push from the
    // C-ABI entry call). SysV requires rsp % 16 == 0 at a `call` site, so
    // bump the stack by 8 to fix alignment, then undo after the call.
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@intFromPtr(&resolveHashCell)));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);

    // rax now holds the cell pointer (or 0 on miss). The result check must
    // come AFTER the restore (the deopt flush at jccNativeExit relies on slot
    // homes being correct), so stash rax in rcx — scratch, not a home, and
    // emitCalloutRestore never touches it — then restore, then test rcx.
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(resolveHashCell));

    // 5. Restore everything saved in step 1 (rcx/xmm0 untouched).
    try emitCalloutRestore(a, alloc);

    // 6. Check the result (stashed in rcx). 0 = cell not found → side-exit.
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .e); // ZF=1 → rcx==0 → miss

    // 7. Store the cell pointer (in rcx) into the href's home.
    try regToPlace(a, placeOfRef(alloc, i), .rcx);
}

/// General `#t` / `rawlen(t)` callout (`IrOp.tlen`): saves caller-saved homes,
/// calls `tableLengthRuntime(tbl)` (total — no allocation, no error, no exit),
/// restores caller-saved homes, and writes the `i64` border into `i`'s home.
pub fn emitTlenCallout(
    a: *x64.Assembler,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
) !void {
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rdi, placeOfRef(alloc, ins.a));
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@intFromPtr(&tableLengthRuntime)));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(tableLengthRuntime));
    try emitCalloutRestore(a, alloc);
    try regToPlace(a, placeOfRef(alloc, i), .rcx);
}

/// doc 49 — the hrefk inline hash-cell resolution for a dynamic-root href
/// carrying an `HrefAux`-encoded `(slot, mask)`. Replaces the
/// `resolveHashCell` callout for that shape: ~7 instructions, 4 loads, NO
/// call, NO caller-saved save/restore (and `bodyCalloutOf` reserves no save
/// frame for it).
///
/// Guard order is contractual (doc 49 codex rounds 1–3):
///   1. `hash.mask == K` — establishes capacity, bounds `S <= K` (encode
///      guarantees it), and non-null `nodes` (empty map has mask 0, K >= 3).
///      Reloading `nodes` from the LIVE table each iteration makes same-mask
///      reallocation safe.
///   2. LIVE-CELL guard: `node[S].value.tag != nil`. Without it a store-only
///      chain could write through a DEAD node (delete + unrelated insert
///      restores the aggregate count) without bumping `live` — diverging from
///      the tier-1a `fieldPtr` oracle, which rejects dead nodes. Ordered
///      BEFORE the key guards: a dead heap key keeps its id in `key_id` but
///      its payload is zero, not a pointer.
///   3. Key tag == the konst's tag (heap_ref for the v1 string keys).
///   4. Key IDENTITY by stable `GcHeader.id`, read from the node's `key_id`
///      — NEVER payload bits: keyframe restore gives interned strings new
///      addresses; ids survive (the same reason `guard_func` pins `proto.id`).
/// Any failure side-exits at this instruction — the same exit the callout's
/// miss path uses, so provenance/ledger semantics are unchanged.
pub fn emitHrefK(
    a: *x64.Assembler,
    t: *const Trace,
    alloc: *const Alloc,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    const dec = trace.HrefAux.decode(ins.aux).?; // caller dispatched on decode
    const konst_ins = t.instrs[ins.b];
    const key = t.consts[@intCast(konst_ins.aux)];
    // v1 records hrefk for heap (interned string) keys only (`hrefAuxFor`).
    std.debug.assert(key.isHeap());
    const key_id: u32 = key.asHeap().id;
    const node_off: i32 = @as(i32, @intCast(dec.slot)) * layout.NODE_SIZE;

    // rax/rcx are the body scratch pair (never homes) — same discipline as
    // the dynamic guard_table/guard_func emitters.
    // 1. rax = *GcHeader (== *Table; header is the first field).
    try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
    //    mask guard: capacity changed (rehash/grow/fresh table shape) → exit.
    try a.cmpDwordMemImm(.rax, layout.HASH_MASK_FROM_HEADER, dec.mask);
    try jccNativeExit(a, exit_labels, i, .ne);
    //    rax = nodes base (non-null: mask == K >= 3 proves a live array).
    try a.movRegMem(.rax, .rax, layout.HASH_NODES_FROM_HEADER);
    // 2. live-cell guard: value tag at the slot must not be nil (dead/absent).
    try a.cmpByteMemImm(.rax, node_off + layout.NODE_VALUE_OFF + layout.VALUE_TAG_OFF, layout.TAG_NIL);
    try jccNativeExit(a, exit_labels, i, .e);
    // 3. key tag guard.
    try a.cmpByteMemImm(.rax, node_off + layout.NODE_KEY_TAG_OFF, @intFromEnum(key.tag));
    try jccNativeExit(a, exit_labels, i, .ne);
    // 4. key identity guard by stable id, read from the node's own copy of
    //    the key's id (no load through the key pointer).
    try a.cmpDwordMemImm(.rax, node_off + layout.NODE_KEY_ID_OFF, key_id);
    try jccNativeExit(a, exit_labels, i, .ne);
    // Cell pointer: &node.value.
    try a.addRegImm32(.rax, node_off + layout.NODE_VALUE_OFF);
    try regToPlace(a, placeOfRef(alloc, i), .rax);
}

/// `guard_absent` (doc 45 D7): prove the runtime raw lookup `t[k]` is still nil,
/// side-exiting when a value (or a metatable, or a non-table) has appeared.
///
/// The common numeric shape is INLINED — every check reads the table's LIVE
/// layout through the header pointer (lane, asize, data/present, hash size);
/// nothing is pinned to the recording's addresses, so lane widening, growth and
/// rehash between iterations are all observed truthfully:
///
///   1. `header.type == .table` and `metatable == null` — else the guard fails
///      (a metatable would dispatch `__index`; absence may not suppress it).
///   2. grid lane → full-lookup callout (virtual rows are never nil).
///   3. `key <u asize` (LuaJIT-style unsigned compare — rejects negative keys
///      via wrap, same as `ArrayPart.inArray`): in-array absence is the lane's
///      own nil encoding — bool lane in-band byte 0, `.value` lane nil tag,
///      numeric lanes a CLEAR presence-bitmap bit. All reads are behind the
///      bounds check; the bitmap is only dereferenced for bitmap lanes.
///   4. out of array: an EMPTY hash (live-entry count 0) proves absence with
///      no lookup at all — the binary-trees leaf shape `t[2]` on `{item}`.
///      A non-empty hash falls back to the callout (the key may be resident).
///
/// String keys always take the full-lookup callout (interning gives them no
/// cheap inline test). The callout is `table_runtime.isAbsent` — the SAME
/// predicate tier-1a runs, so every tier agrees by construction. The callout
/// preserves live homes via the shared save/restore ABI (`bodyCalloutOf` maps
/// this op, so the save area is reserved whenever the trace contains one —
/// even though the inline path usually skips the call).
pub fn emitGuardAbsent(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    const is_int_key = kinds[ins.b] == .int;
    const pass = try a.label();
    const callout = try a.label();

    if (is_int_key) {
        const lane_off: i32 = ArrLayout.array_base + ArrLayout.lane;
        // rax = table header. rax/rcx are the body scratch pair (never homes).
        try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
        // 1. type. The metatable is the dominating `guard_table`'s (doc 77
        // §4.1): this is a raw lookup, as `table_runtime.isAbsent` is.
        try a.cmpByteMemImm(.rax, HEADER_TYPE_OFF, TABLE_TYPE);
        try jccNativeExit(a, exit_labels, i, .ne); // not a table → guard fails
        // 2. grid meta-lane → full lookup.
        try a.cmpByteMemImm(.rax, lane_off, @intCast(GRID_LANE));
        try a.jcc(.e, callout);
        // 3. bounds: key <u asize?
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.cmpRegMem(.rcx, .rax, ArrLayout.array_base + ArrLayout.asize);
        const in_array = try a.label();
        try a.jcc(.b, in_array);
        // 4. out of array: empty hash proves absence; else the callout decides.
        try a.cmpDwordMemImm(.rax, HASH_SIZE_FROM_HEADER, 0);
        try a.jcc(.ne, callout);
        try a.jmp(pass);

        a.bind(in_array);
        const bool_lane = try a.label();
        const value_lane = try a.label();
        try a.cmpByteMemImm(.rax, lane_off, @intCast(BOOL_LANE));
        try a.jcc(.e, bool_lane);
        try a.cmpByteMemImm(.rax, lane_off, @intCast(VALUE_LANE));
        try a.jcc(.e, value_lane);
        // Numeric lanes (i8…i64/u8/f64): presence bitmap — a SET bit means the
        // slot holds a value, so the absence guard fails.
        try a.movRegMem(.rax, .rax, ArrLayout.array_base + ArrLayout.present);
        try a.btMemReg(.rax, 0, .rcx);
        try jccNativeExit(a, exit_labels, i, .b); // CF=1 → present → guard fails
        try a.jmp(pass);

        a.bind(bool_lane); // in-band encoding: 0 = absent, 1 = false, 2 = true
        try a.movRegMem(.rax, .rax, ArrLayout.array_base + ArrLayout.data);
        try a.loadRegMemSib(.rax, .rax, .rcx, 1, false, 0); // movzx byte
        try a.cmpRegImm32(.rax, 0);
        try jccNativeExit(a, exit_labels, i, .ne); // non-zero byte → present
        try a.jmp(pass);

        a.bind(value_lane); // 16-byte tagged Values, nil in-band → tag probe
        try a.movRegMem(.rax, .rax, ArrLayout.array_base + ArrLayout.data);
        try a.shlRegImm8(.rcx, 4); // idx*16 (SIB can't scale by 16)
        try a.addRegReg(.rcx, .rax); // rcx = &data[idx]
        try a.cmpByteMemImm(.rcx, VALUE_TAG_OFF, TAG_NIL);
        try jccNativeExit(a, exit_labels, i, .ne); // non-nil tag → present
        try a.jmp(pass);
    }

    // Slow path (string keys unconditionally; int keys on grid / non-empty-hash
    // fallback): the shared full semantic lookup, THE predicate tier-1a runs.
    a.bind(callout);
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
    try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
    try a.movRegReg(.rdi, .rax);
    try a.movRegReg(.rsi, .rcx);
    const runtime = @import("table_runtime.zig");
    const helper = if (is_int_key) @intFromPtr(&runtime.absentInt) else @intFromPtr(&runtime.absentString);
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, helper)));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    comptime std.debug.assert(CalloutReturnType(@TypeOf(runtime.absentInt)) == CalloutReturnType(@TypeOf(runtime.absentString)));
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(runtime.absentInt));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .e); // helper says "not absent" → guard fails
    a.bind(pass);
}

/// `tnext` (`next(t, ctrl)` / `for k, v in pairs(t)`): advance one step over
/// table `a` after control key `b`.
///
/// Fast path (inline, zero callout, zero spills — uses only rax/rcx):
/// when `a` and `b` live in GP register homes and `b` is a non-nil, non-float
/// key outside the array part (`b >=u asize` for ints), check `t.hash.iter_valid`
/// and `isLastReturned(b)` inline, scan `iter_keys[pos+1..]` skipping dead
/// nodes, store `t.hash.iter_pos`, and yield `&nodes[slot]` directly (or exit
/// immediately on EOF with zero callout).
///
/// Cold fallback (`callout`): calls `table_runtime.tnextRuntime(heap, tbl,
/// ctrl_tag, ctrl_payload)` for array-part steps, `ctrl == nil`, float/spilled
/// controls, binary-search resync after delete/out-of-order `ctrl`, or unbuilt
/// views (returns 0 = must-exit, 1 = EOF, >= 2 = `*const [2]Value`).
pub fn emitTnext(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    const ctrl_kind = kinds[ins.b];
    const ctrl_tag: u8 = switch (ctrl_kind) {
        .nil => layout.TAG_NIL,
        .int => layout.TAG_INT,
        .float => layout.TAG_FLOAT,
        .bool => layout.TAG_BOOL,
        .heap, .ptr, .func, .native => layout.TAG_HEAP,
        else => unreachable,
    };
    const tbl_place = placeOfRef(alloc, ins.a);
    const ctrl_place = placeOfRef(alloc, ins.b);
    const expect_eof = ins.aux != 0;

    const done = try a.label();
    const callout = try a.label();

    // Inline hash-part fast path when both operands are in GP register homes
    // and ctrl is a GP-payload non-nil value (int, bool, or heap ref).
    if (ctrl_kind != .nil and ctrl_kind != .float) {
        if (tbl_place == .reg and ctrl_place == .reg) {
            const treg = tbl_place.reg;
            const creg = ctrl_place.reg;
            // For int ctrl, ensure `!ArrayPart.inArray(ctrl, asize)` (unsigned >= asize).
            if (ctrl_kind == .int) {
                try a.cmpRegMem(creg, treg, layout.ArrLayout.array_base + layout.ArrLayout.asize);
                try a.jcc(.b, callout);
            }
            // Require a built sorted view (`iter_valid != 0`).
            try a.cmpByteMemImm(treg, layout.HASH_ITER_VALID_FROM_HEADER, 0);
            try a.jcc(.e, callout);
            // pos = t.hash.iter_pos; require pos < iter_len.
            try a.movRegMem32(.rax, treg, layout.HASH_ITER_POS_FROM_HEADER);
            try a.movRegMem32(.rcx, treg, layout.HASH_ITER_LEN_FROM_HEADER);
            try a.cmpRegReg(.rax, .rcx);
            try a.jcc(.ae, callout);
            // n = &nodes[iter_keys[pos].slot]  (IterKey is 24 bytes, Node is 32 bytes).
            try a.leaRegMemSib(.rcx, .rax, .rax, 2, 0);
            try a.shlRegImm8(.rcx, 3);
            try a.addRegMem(.rcx, treg, layout.HASH_ITER_KEYS_FROM_HEADER);
            try a.movRegMem32(.rcx, .rcx, layout.ITER_KEY_SLOT_OFF);
            try a.shlRegImm8(.rcx, 5);
            try a.addRegMem(.rcx, treg, layout.HASH_NODES_FROM_HEADER);
            // Verify `isLastReturned(ctrl)`: key_tag == ctrl_tag, live value, key_payload == ctrl.
            try a.cmpByteMemImm(.rcx, layout.NODE_KEY_TAG_OFF, ctrl_tag);
            try a.jcc(.ne, callout);
            try a.cmpByteMemImm(.rcx, layout.NODE_VALUE_OFF + layout.VALUE_TAG_OFF, layout.TAG_NIL);
            try a.jcc(.e, callout);
            try a.cmpRegMem(creg, .rcx, layout.NODE_KEY_PAYLOAD_OFF);
            try a.jcc(.ne, callout);

            // Advance `lo = pos + 1 .. iter_len - 1`, skipping any deleted (nil-value) nodes.
            const scan = try a.label();
            a.bind(scan);
            try a.incReg(.rax);
            try a.movRegMem32(.rcx, treg, layout.HASH_ITER_LEN_FROM_HEADER);
            try a.cmpRegReg(.rax, .rcx);
            if (expect_eof) {
                try a.jcc(.ae, done);
            } else {
                try jccNativeExit(a, exit_labels, i, .ae);
            }
            try a.leaRegMemSib(.rcx, .rax, .rax, 2, 0);
            try a.shlRegImm8(.rcx, 3);
            try a.addRegMem(.rcx, treg, layout.HASH_ITER_KEYS_FROM_HEADER);
            try a.movRegMem32(.rcx, .rcx, layout.ITER_KEY_SLOT_OFF);
            try a.shlRegImm8(.rcx, 5);
            try a.addRegMem(.rcx, treg, layout.HASH_NODES_FROM_HEADER);
            try a.cmpByteMemImm(.rcx, layout.NODE_VALUE_OFF + layout.VALUE_TAG_OFF, layout.TAG_NIL);
            try a.jcc(.e, scan);

            // Found live node at rcx, index rax.
            if (expect_eof) {
                try jmpNativeExit(a, exit_labels, i);
            } else {
                try a.movMemReg32(treg, layout.HASH_ITER_POS_FROM_HEADER, .rax);
                try regToPlace(a, placeOfRef(alloc, i), .rcx);
                try a.jmp(done);
            }
        }
    }

    // Cold fallback: shared `table_runtime.tnextRuntime(heap, header, ctrl_tag, ctrl_payload)`.
    a.bind(callout);
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, tbl_place);
    try a.movRegImm32(.rdx, ctrl_tag);
    switch (ctrl_kind) {
        .nil => try a.xorRegReg(.rcx, .rcx),
        .float => {
            try floatOperandToXmm(a, XMM_SCRATCH0, ctrl_place, .float);
            try a.movqRegXmm(.rcx, XMM_SCRATCH0);
        },
        else => try placeToReg(a, .rcx, ctrl_place),
    }
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    const runtime = @import("table_runtime.zig");
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tnextRuntime))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(runtime.tnextRuntime));
    try emitCalloutRestore(a, alloc);
    if (expect_eof) {
        try a.cmpRegImm32(.rcx, 1);
        try jccNativeExit(a, exit_labels, i, .ne);
    } else {
        try a.cmpRegImm32(.rcx, 1);
        try jccNativeExit(a, exit_labels, i, .be);
        try regToPlace(a, placeOfRef(alloc, i), .rcx);
    }
    a.bind(done);
}

inline fn valueTagOfKind(k: Kind) u8 {
    return switch (k) {
        .nil => layout.TAG_NIL,
        .int => layout.TAG_INT,
        .float => layout.TAG_FLOAT,
        .bool => layout.TAG_BOOL,
        .heap, .ptr, .func, .native => layout.TAG_HEAP,
        else => unreachable,
    };
}

fn stagePayloadToReg(a: *x64.Assembler, dst: x64.Reg, place: Place, k: Kind) !void {
    switch (k) {
        .nil => try a.xorRegReg(dst, dst),
        .float => {
            try floatOperandToXmm(a, XMM_SCRATCH0, place, .float);
            try a.movqRegXmm(dst, XMM_SCRATCH0);
        },
        else => try placeToReg(a, dst, place),
    }
}

/// Doc 45 D3/D5/D6: precise-only general table store `t[k] = v` via
/// `table_runtime.tset(heap, hdr, ktag, kpay, vtag, vpay)`.
///
/// Hazard-free 6-arg SysV staging: `rsi` and `rcx` are never homes, so reading
/// `tbl` → `rsi` and `key` → `rcx` first leaves `r9` free to receive `val`
/// without clobbering any unread operand; `r8`/`rdx`/`rdi` load immediates last.
pub fn emitTset(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    const key_kind = kinds[ins.b];
    const val_kind = kinds[@intCast(ins.aux)];
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    try stagePayloadToReg(a, .rcx, placeOfRef(alloc, ins.b), key_kind);
    try stagePayloadToReg(a, .r9, placeOfRef(alloc, @intCast(ins.aux)), val_kind);
    try a.movRegImm32(.r8, valueTagOfKind(val_kind));
    try a.movRegImm32(.rdx, valueTagOfKind(key_kind));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    const runtime = @import("table_runtime.zig");
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tset))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(runtime.tset));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .ne);
}

/// Positional constructor store `tset_run` via `table_runtime.tsetRun(heap, hdr, k0, n)`.
/// Values `0..n-1` were staged in `heap.fmt_args` by preceding `sfmt_arg` ops.
pub fn emitTsetRun(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    try a.movRegImm32(.rdx, @intCast(ins.aux));
    try a.movRegImm32(.rcx, ins.b);
    const runtime = @import("table_runtime.zig");
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tsetRun))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(runtime.tsetRun));
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    try jccNativeExit(a, exit_labels, i, .ne);
}

/// Common tri-state `MutStatus` tail after a callout:
/// - `rax == 0x000` (.ok): falls through
/// - `rax == 0x001` (.out_of_memory): exits with `rcx = 1` → `.raise`
/// - `rax == 0x100` (.decline): exits with `rcx = 0` → `.committed`
fn emitMutStatusExit(
    a: *x64.Assembler,
    alloc: *const Alloc,
    i: usize,
    exit_labels: []?x64.Label,
    comptime CalleeFn: type,
) !void {
    const runtime = @import("table_runtime.zig");
    comptime {
        std.debug.assert(CalloutReturnType(CalleeFn) == runtime.MutStatus);
        std.debug.assert(@intFromEnum(runtime.MutStatus.ok) == 0);
        std.debug.assert(@as(u8, @truncate(@intFromEnum(runtime.MutStatus.decline))) == 0);
        std.debug.assert(@intFromEnum(runtime.MutStatus.out_of_memory) == @intFromEnum(runtime.Status.out_of_memory));
        std.debug.assert(@intFromEnum(runtime.MutStatus.out_of_memory) < 256);
    }
    try emitCopyCalloutReturn(a, .rcx, .rax, CalleeFn);
    try emitCalloutRestore(a, alloc);
    try a.cmpRegImm32(.rcx, 0);
    // `movzx` leaves EFLAGS intact: ZF=0 for both 0x001 and 0x100, while
    // low byte in `rcx` becomes 1 (.out_of_memory) or 0 (.decline).
    try a.movzxRegReg8(.rcx, .rcx);
    try jccNativeExit(a, exit_labels, i, .ne);
}

/// `table_runtime.tinsertAppend(heap, hdr, vtag, vpay)` or
/// `table_runtime.tinsertAt(heap, hdr, pos, vtag, vpay)`.
pub fn emitTinsert(
    a: *x64.Assembler,
    alloc: *const Alloc,
    kinds: []const Kind,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    const runtime = @import("table_runtime.zig");
    const val_kind = kinds[@intCast(ins.aux)];
    try emitCalloutSave(a, alloc);
    if (ins.b == ins.a) {
        try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
        try stagePayloadToReg(a, .rcx, placeOfRef(alloc, @intCast(ins.aux)), val_kind);
        try a.movRegImm32(.rdx, valueTagOfKind(val_kind));
        try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
        try a.subRegImm32(.rsp, 8);
        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tinsertAppend))));
        try a.callReg(.rax);
        try a.addRegImm32(.rsp, 8);
    } else {
        // Read ins.a -> rsi and ins.b -> rdx BEFORE staging ins.aux -> r8
        // (r8 may be a home for ins.a or ins.b).
        try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
        try placeToReg(a, .rdx, placeOfRef(alloc, ins.b));
        try stagePayloadToReg(a, .r8, placeOfRef(alloc, @intCast(ins.aux)), val_kind);
        try a.movRegImm32(.rcx, valueTagOfKind(val_kind));
        try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
        try a.subRegImm32(.rsp, 8);
        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tinsertAt))));
        try a.callReg(.rax);
        try a.addRegImm32(.rsp, 8);
    }
    comptime std.debug.assert(CalloutReturnType(@TypeOf(runtime.tinsertAppend)) == CalloutReturnType(@TypeOf(runtime.tinsertAt)));
    try emitMutStatusExit(a, alloc, i, exit_labels, @TypeOf(runtime.tinsertAppend));
}

/// `table_runtime.tremove(heap, hdr, has_pos, pos_in, expect_spec)`.
/// When `ins.ty` is non-nil/non-unknown, materializes `heap.next_pair[0].payload`.
pub fn emitTremove(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    const runtime = @import("table_runtime.zig");
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    if (ins.b != ins.a) {
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.movRegImm32(.rdx, 1);
    } else {
        try a.movRegImm32(.rcx, 0);
        try a.movRegImm32(.rdx, 0);
    }
    try a.movRegImm32(.r8, @bitCast(ins.aux));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tremove))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitMutStatusExit(a, alloc, i, exit_labels, @TypeOf(runtime.tremove));

    if (ins.ty != .unknown and ins.ty != .nil) {
        const pay_addr = @intFromPtr(&heap.next_pair[0].payload);
        try a.movRegImm64(.rax, @bitCast(@as(u64, pay_addr)));
        switch (placeOfRef(alloc, i)) {
            .reg => |r| try a.movRegMem(r, .rax, 0),
            .xmm => |x| try a.movsdRegMem(x, .rax, 0),
            .mem => |m| {
                try a.movRegMem(.rax, .rax, 0);
                try a.movMemReg(.rsp, m.frameDisp(), .rax);
            },
            .imm, .fk => unreachable,
        }
    }
}

/// `table_runtime.tmove(heap, src_hdr, dst_hdr, tpos)` (`(f, e)` in `heap.join_parts[0..2]`).
pub fn emitTmove(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    const runtime = @import("table_runtime.zig");
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    try placeToReg(a, .rdx, placeOfRef(alloc, ins.b));
    try placeToReg(a, .rcx, placeOfRef(alloc, @intCast(ins.aux)));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tmove))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitMutStatusExit(a, alloc, i, exit_labels, @TypeOf(runtime.tmove));
}

/// `table_runtime.tsort(heap, hdr)` (default `<` comparator heapsort).
pub fn emitTsort(
    a: *x64.Assembler,
    alloc: *const Alloc,
    heap: *gc.Heap,
    ins: trace.IrInstr,
    i: usize,
    exit_labels: []?x64.Label,
) !void {
    std.debug.assert(alloc.callout_save_count != 0);
    const runtime = @import("table_runtime.zig");
    try emitCalloutSave(a, alloc);
    try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(heap))));
    try a.subRegImm32(.rsp, 8);
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&runtime.tsort))));
    try a.callReg(.rax);
    try a.addRegImm32(.rsp, 8);
    try emitMutStatusExit(a, alloc, i, exit_labels, @TypeOf(runtime.tsort));
}

pub fn emitHStore(a: *x64.Assembler, kinds: []const Kind, alloc: *const Alloc, ins: trace.IrInstr) !void {
    if (kinds[ins.b] == .float) {
        // Stage the value into XMM_SCRATCH0 first (independent of rax/rcx), then
        // write tag + payload through the cell pointer.
        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
        const creg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.movByteMemImm(creg, VALUE_TAG_OFF, TAG_FLOAT);
        try a.movsdMemReg(creg, VALUE_PAYLOAD_OFF, XMM_SCRATCH0);
    } else {
        // int OR bool (doc 43 P1). Load the value before resolving the cell
        // pointer: a spilled href resolves through rcx (never rax), and value
        // homes are outside rax/rcx. A `.bool` value is a clean 0/1 GP by
        // convention, so the raw 8-byte payload store reproduces
        // `Value.boolean`'s full-width layout bit-for-bit (as the int arm does
        // `Value.int`'s).
        try placeToReg(a, .rax, placeOfRef(alloc, ins.b));
        const creg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.movByteMemImm(creg, VALUE_TAG_OFF, if (kinds[ins.b] == .bool) TAG_BOOL else TAG_INT);
        try a.storeMemReg(creg, 8, VALUE_PAYLOAD_OFF, .rax);
    }
}

/// `presence_proven`: the slot is known present here (`Alloc.astorePresenceProven`),
/// so the scalar lanes skip the presence-bit set.
pub fn emitAStore(a: *x64.Assembler, t: *const Trace, kinds: []const Kind, alloc: *const Alloc, ins: trace.IrInstr, presence_proven: bool, at: ?usize) !void {
    const aref_ins = t.instrs[ins.a];
    if (alloc.arefImm(ins.a)) |k| return emitAStoreConst(a, kinds, alloc, aref_ins, ins, k, presence_proven, at);
    if (ins.aux == VALUE_LANE) {
        // doc 32: `.value`-lane store — write a full tagged Value (tag byte + 8-byte
        // payload) and **no presence bit**; the lane has no bitmap (nil is in-band,
        // and the recorder aborts a nil store). Every value fits a type-erased lane,
        // so unlike the narrow lanes there is no width/range concern: the tag is what
        // preserves integer-vs-float identity, exactly as `emitHStore` does for a hash
        // cell. The seven padding bytes are left untouched — nothing observes them
        // (equality compares semantic fields; keyframe capture goes through
        // `array.get`), and tier-0's `encode` does not define them either.
        //
        // Address in rcx, computed index-first for the same reason as the VALUE_LANE
        // aload: `arrayFieldReg(…, .rax)` may return `.rax`, so the data base must be
        // fetched only after the index is already parked in scratch rcx.
        if (kinds[ins.b] == .float) {
            // Stage the value into XMM_SCRATCH0 before touching rax/rcx.
            try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
            const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
            try a.movRegReg(.rcx, ireg);
            try a.shlRegImm8(.rcx, 4);
            const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
            try a.addRegReg(.rcx, datareg); // rcx = &data[idx0] (Value*)
            try a.movByteMemImm(.rcx, VALUE_TAG_OFF, TAG_FLOAT);
            try a.movsdMemReg(.rcx, VALUE_PAYLOAD_OFF, XMM_SCRATCH0);
        } else {
            const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
            try a.movRegReg(.rcx, ireg);
            try a.shlRegImm8(.rcx, 4);
            const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
            try a.addRegReg(.rcx, datareg); // rcx = &data[idx0] (Value*)
            // Load the value into rax only now — the data base is already consumed,
            // and rcx (the address) is scratch so no value home can alias it.
            try placeToReg(a, .rax, placeOfRef(alloc, ins.b));
            try a.movByteMemImm(.rcx, VALUE_TAG_OFF, TAG_INT);
            try a.storeMemReg(.rcx, 8, VALUE_PAYLOAD_OFF, .rax);
        }
        return;
    }
    if (ins.aux == F64_LANE) {
        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
        const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.leaRegMemSib(.rax, datareg, ireg, 8, 0);
        try a.movsdMemReg(.rax, 0, XMM_SCRATCH0);
        if (presence_proven) return;
        const preg = try arrayFieldReg(a, alloc, aref_ins.a, .present, .rax, at);
        const pireg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.btsMemReg(preg, 0, pireg);
    } else if (ins.aux == BOOL_LANE) {
        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
        const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.leaRegMemSib(.rax, datareg, ireg, 1, 0);
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.incReg(.rcx);
        try a.storeMemReg(.rax, 1, 0, .rcx);
    } else {
        const w = intLaneWidth(ins.aux);
        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
        const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.leaRegMemSib(.rax, datareg, ireg, w, 0);
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.storeMemReg(.rax, w, 0, .rcx);

        if (presence_proven) return;
        const preg = try arrayFieldReg(a, alloc, aref_ins.a, .present, .rax, at);
        const pireg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.btsMemReg(preg, 0, pireg);
    }
}

/// `emitAStore` at a constant key `k`: every lane addresses `[data + k*w]`
/// directly and the presence bit is the immediate `bts` form, so neither the
/// index nor an element address needs a register.
fn emitAStoreConst(a: *x64.Assembler, kinds: []const Kind, alloc: *const Alloc, aref_ins: trace.IrInstr, ins: trace.IrInstr, k: u32, presence_proven: bool, at: ?usize) !void {
    if (ins.aux == VALUE_LANE) {
        // The data base goes to rcx (never a home), leaving rax for the value.
        const off = arefImmDisp(k, 16);
        if (kinds[ins.b] == .float) {
            try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
            const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rcx, at);
            try a.movByteMemImm(datareg, off + VALUE_TAG_OFF, TAG_FLOAT);
            try a.movsdMemReg(datareg, off + VALUE_PAYLOAD_OFF, XMM_SCRATCH0);
        } else {
            const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rcx, at);
            try placeToReg(a, .rax, placeOfRef(alloc, ins.b));
            try a.movByteMemImm(datareg, off + VALUE_TAG_OFF, TAG_INT);
            try a.storeMemReg(datareg, 8, off + VALUE_PAYLOAD_OFF, .rax);
        }
        return;
    }
    if (ins.aux == F64_LANE) {
        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
        try a.movsdMemReg(datareg, arefImmDisp(k, 8), XMM_SCRATCH0);
    } else {
        // The value goes to rcx: the data base may be the rax fallback.
        const w: u8 = if (ins.aux == BOOL_LANE) 1 else intLaneWidth(ins.aux);
        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, at);
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        if (ins.aux == BOOL_LANE) try a.incReg(.rcx); // 0→1 (false), 1→2 (true)
        try a.storeMemReg(datareg, w, arefImmDisp(k, w), .rcx);
        if (ins.aux == BOOL_LANE) return; // presence is in-band
    }
    if (presence_proven) return;
    const preg = try arrayFieldReg(a, alloc, aref_ins.a, .present, .rax, at);
    try a.btsMemImm8(preg, presenceQwordDisp(k), presenceBit(k));
}

pub fn emitGStore(a: *x64.Assembler, t: *const Trace, alloc: *const Alloc, ins: trace.IrInstr, at: ?usize) !void {
    const gcell_ins = t.instrs[ins.a];
    const garow_ins = t.instrs[gcell_ins.a];
    if (ins.aux == F64_LANE) {
        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
        const datareg = try arrayFieldReg(a, alloc, garow_ins.a, .data, .rax, at);
        const flatreg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.leaRegMemSib(.rax, datareg, flatreg, 8, 0);
        try a.movsdMemReg(.rax, 0, XMM_SCRATCH0);
    } else {
        const w = intLaneWidth(ins.aux);
        const datareg = try arrayFieldReg(a, alloc, garow_ins.a, .data, .rax, at);
        const flatreg = try refBaseReg(a, alloc, ins.a, .rcx);
        try a.leaRegMemSib(.rax, datareg, flatreg, w, 0);
        try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
        try a.storeMemReg(.rax, w, 0, .rcx);
    }
    const preg = try arrayFieldReg(a, alloc, garow_ins.a, .present, .rax, at);
    const pflat = try refBaseReg(a, alloc, ins.a, .rcx);
    try a.btsMemReg(preg, 0, pflat);

    // Raise the row's logical length as `gridSet` does:
    // `row_len[row0] = max(row_len[row0], col)`, `col` 1-based. The guards prove
    // only `col <= stride`, so a store past the row's length is legitimate, and
    // without this a later deflation would drop the cell (native printed nil where
    // tier-0 printed the value). The allocator keeps the garow token and the
    // column live to here. A grid with a row to store into has a `row_len`.
    const tb = try refBaseReg(a, alloc, garow_ins.a, .rax);
    try a.movRegMem(.rax, tb, ArrLayout.array_base + ArrLayout.row_len);
    try placeToReg(a, .rcx, placeOfRef(alloc, gcell_ins.a)); // rcx = row0
    try a.leaRegMemSib(.rax, .rax, .rcx, 4, 0); // rax = &row_len[row0]
    try placeToReg(a, .rcx, placeOfRef(alloc, gcell_ins.b)); // rcx = col
    const done = try a.label();
    try a.cmpMem32Reg(.rax, 0, .rcx);
    try a.jcc(.ae, done); // row_len >= col: already covers the cell
    try a.storeMemReg(.rax, 4, 0, .rcx);
    a.bind(done);
}

/// Doc 67 §5.2: emit the slab writes `boundary.forEachExitWrite` lists for
/// exit `exit_instr` of shape `shape` — the fact builder reads the same list.
pub fn emitExitWrites(a: *x64.Assembler, t: *const Trace, kinds: []const Kind, alloc: *const Alloc, shape: boundary.ExitShape, exit_instr: usize) !void {
    const Sink = struct {
        a: *x64.Assembler,
        t: *const Trace,
        kinds: []const Kind,
        alloc: *const Alloc,

        pub fn write(self: @This(), w: boundary.Write) !void {
            if (w.kind == .boxed) {
                try flushBoxedSlot(self.a, @as(i32, w.slot), try boxedTagSpill(self.t, self.kinds, self.alloc, w.ref.?), w.place);
            } else try flushSlot(self.a, @as(i32, w.slot), w.kind, w.place);
        }
    };
    try boundary.forEachExitWrite(t, kinds, alloc, shape, exit_instr, Sink{ .a = a, .t = t, .kinds = kinds, .alloc = alloc });
}

pub fn emitLinkedLoopDoneSnapshot(
    a: *x64.Assembler,
    t: *const Trace,
    kinds: []const Kind,
    alloc: *const Alloc,
    exit_instr: usize,
) !void {
    // Doc 39: unreachable for a peeled trace — the linked branch that creates
    // this stub's label is gated on `!t.peeled` in `lower`.
    std.debug.assert(!t.peeled);
    var si = exit_instr + 1;
    while (si < t.instrs.len) : (si += 1) {
        const p = t.instrs[si];
        switch (p.op) {
            .astore => try emitAStore(a, t, kinds, alloc, p, false, null), // exit stub: guards past exit_instr never ran
            .hstore => try emitHStore(a, kinds, alloc, p),
            // Doc 43 P5: a loop-done-sunk closed-cell store — same Value-cell
            // shape as hstore, same emitter.
            .ustore => try emitHStore(a, kinds, alloc, p),
            .gstore => try emitGStore(a, t, alloc, p, null),
            .phi, .loop, .link => break,
            // Defensive belt: the linked branch is only emitted when
            // `loopDoneSnapshotSupported` accepted the range — now a closed
            // whitelist of exactly the store arms above — so ANY other op here
            // means the gate and this walk drifted apart. Fail the compile
            // rather than emit a snapshot that silently skips a store (the
            // sgm_setpos un-advanced-cursor bug class, generalized).
            else => return error.UnsupportedLoopDoneStore,
        }
    }

    // The visible loop variable is skipped: the loop-done exit resumes past it.
    try emitExitWrites(a, t, kinds, alloc, .loop_done_linked, exit_instr);
}

/// The carried-home write-back a coarse exit owes the slab
/// (`boundary.ExitShape.carried`). Re-boxes each carried home with its
/// kind's tag: int homes write TAG_INT from a GP reg / spill cell; a float
/// home writes TAG_FLOAT + `movsd` from its XMM (a register-homed float
/// can't go through `movMemReg`). flushSlot dispatches.
pub fn emitCarriedHomesFlush(a: *x64.Assembler, t: *const Trace, kinds: []const Kind, alloc: *const Alloc) !void {
    try emitExitWrites(a, t, kinds, alloc, .carried, 0);
}

/// Part A-v (doc 17 §A2.1): materialize the guest state at the bridge's guard.
/// The carried homes go first, exactly as the ordinary deopt's flush writes
/// them: a carried slot whose update follows the guard is in neither E nor the
/// exit snapshot, and after local iterations of a `.loop` source the slab
/// holds only its entry value (codex doc 61 Phase 0 review, blocker 1). Then
/// the compile-time set E: slot-bound phis are the trace successor's live
/// VM-slot writebacks, restricted to updates defined before `exit_instr`.
/// Candidacy already proved this set equals the exit snapshot's state on every
/// live slot, so the two together commit exactly the guest state at the guard.
/// Post-guard phis and internal optimizer phis are deliberately excluded.
pub fn emitCompositeBridgeSnapshot(
    a: *x64.Assembler,
    t: *const Trace,
    kinds: []const Kind,
    alloc: *const Alloc,
    exit_instr: usize,
) !void {
    try emitExitWrites(a, t, kinds, alloc, .region_bridge, exit_instr);
}
