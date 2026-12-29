//! x86-64 code emission for verified Phase 2A closed-shape record plans.
//! Emits contiguous unboxed AoS or Gate 4 hot/cold split + packed ctrl layouts,
//! scalar-replaced non-escaping records, inlined pure/mutating local helpers,
//! zero-syscall stack scratch / >=2 MiB hugepage+prefault mmap policy, and
//! exact VM runtime error diagnostics.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const Bodies = @import("cli_arith_ops.zig").Bodies;
const num = @import("dense_loop_number.zig");
const cmp = @import("dense_loop_compare.zig");
const cfg = @import("record_shape_cfg.zig");
const q = @import("record_shape_proof.zig");
const lay = @import("record_shape_layout.zig");
const alloc = @import("record_shape_alloc.zig");
const arith = @import("record_shape_arith.zig");
const fault = @import("record_shape_fault.zig");
const Options = @import("passes.zig").Options;
const A = x.Assembler;
const L = x.Label;
const Plan = q.Plan;

const Literal = struct { label: L, bytes: []const u8 };

fn copy(a: *A, dst: i32, src: i32) !void {
    if (dst == src) return;
    try a.movRegMem(.rax, .rbp, src);
    try a.movRegMem(.rdx, .rbp, src + 8);
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemReg(.rbp, dst + 8, .rdx);
}

fn save(a: *A, dst: i32) !void {
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemReg(.rbp, dst + 8, .rdx);
}

fn immediate(a: *A, dst: i32, bits: i64, tag: i32) !void {
    try a.movRegImm64(.rax, bits);
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemImm32(.rbp, dst + 8, tag);
}

/// Compute `dst = base_reg + idx_reg * stride` without clobbering `base_reg` or `idx_reg`.
/// `dst` must differ from `base_reg` and `idx_reg`.
fn emitScaledAddr(a: *A, dst: x.Reg, base_reg: x.Reg, idx_reg: x.Reg, stride: u16) !void {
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

fn primStride(elem_mask: u8) u16 {
    if (elem_mask == 0 or elem_mask == q.nil) return 0;
    if (elem_mask == q.int or elem_mask == q.float) return 8;
    if (elem_mask == q.boolean) return 1;
    return 16;
}

const Emitter = struct {
    a: *A,
    ctx: *q.Context,
    path: []const u8,
    print: rt.Labels,
    l: cli.Labels,
    mem: alloc.Labels,
    errors: [num.messages.len]L,
    classify: L,
    compare: L,
    show: L,
    finish: L,
    bodies: Bodies = .{},
    faults: fault.FaultTable,
    parses: bool = false,
    missing: bool = false,
    key_errors: bool = false,
    compares: bool = false,
    has_arrays: bool = false,
    literals: std.ArrayList(Literal) = .empty,
    literal_bytes: usize = 0,
    cloned_bytes: usize = 0,

    fn literal(e: *Emitter, bytes: []const u8) !L {
        e.literal_bytes +|= bytes.len;
        if (e.literal_bytes > 2 * 1024 * 1024) return error.OutOfMemory;
        const label = try e.a.label();
        try e.literals.append(e.ctx.mem, .{ .label = label, .bytes = bytes });
        return label;
    }

    fn indexFaultLabel(e: *Emitter, proto: *const bc.Proto, pc: u32, reg: ?u16, type_name: []const u8, line: u32) !L {
        const msg = if (reg) |r| blk: {
            if (bc_names.originOf(proto, pc, r)) |orig| {
                break :blk try std.fmt.allocPrint(e.ctx.mem, "attempt to index a {s} value ({s} '{s}') at ", .{
                    type_name, @tagName(orig.kind), orig.name,
                });
            }
            break :blk try std.fmt.allocPrint(e.ctx.mem, "attempt to index a {s} value at ", .{type_name});
        } else try std.fmt.allocPrint(e.ctx.mem, "attempt to index a {s} value at ", .{type_name});
        return e.faults.add(e.a, msg, line);
    }

    fn emitScalarIndexFault(e: *Emitter, proto: *const bc.Proto, pc: u32, reg: ?u16, slot: i32, fact: q.Fact, line: u32) !void {
        const a = e.a;
        if (fact.mask == q.nil) {
            try a.jmp(try e.indexFaultLabel(proto, pc, reg, "nil", line));
            return;
        }
        if (fact.mask == q.int or fact.mask == q.float or fact.mask == q.number) {
            try a.jmp(try e.indexFaultLabel(proto, pc, reg, "number", line));
            return;
        }
        if (fact.mask == q.boolean) {
            try a.jmp(try e.indexFaultLabel(proto, pc, reg, "boolean", line));
            return;
        }
        try a.movRegMem(.rax, .rbp, slot + 8);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.e, try e.indexFaultLabel(proto, pc, reg, "nil", line));
        try a.cmpRegImm32(.rax, 3);
        try a.jcc(.e, try e.indexFaultLabel(proto, pc, reg, "boolean", line));
        try a.jmp(try e.indexFaultLabel(proto, pc, reg, "number", line));
    }

    /// Emit `desc*` (`rdi`) + 0-based `row_idx` (`rsi`) field load for `field` of `layout`.
    /// Result placed in `rax` (payload) and `rdx` (tag). Preserves `rdi`, `rsi`.
    fn emitRowFieldLoad(e: *Emitter, layout: *const lay.Layout, f_idx: u8) !void {
        const a = e.a;
        const f = layout.fields[f_idx];
        switch (f.rep) {
            .always_nil => {
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.rdx, .rdx);
            },
            .pure_int, .pure_float => {
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movRegMem(.rax, .r8, @intCast(f.payload_off));
                try a.movRegImm32(.rdx, if (f.rep == .pure_int) 1 else 2);
            },
            .pure_bool => {
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rax, .r8, 0);
                if (f.ctrl_shift != 0) try a.shrRegImm8(.rax, f.ctrl_shift);
                try a.andRegImm32(.rax, 1);
                try a.movRegImm32(.rdx, 3);
            },
            .opt_int, .opt_float => {
                const absent = try a.label();
                const done = try a.label();
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rax, .r8, 0);
                try a.testRegImm32(.rax, @as(i32, 1) << f.ctrl_shift);
                try a.jcc(.e, absent);
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movRegMem(.rax, .r8, @intCast(f.payload_off));
                try a.movRegImm32(.rdx, if (f.rep == .opt_int) 1 else 2);
                try a.jmp(done);
                a.bind(absent);
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.rdx, .rdx);
                a.bind(done);
            },
            .opt_bool => {
                // 2-bit ctrl: 0 = nil, 1 = false, 2 = true
                const is_nil = try a.label();
                const done = try a.label();
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rax, .r8, 0);
                if (f.ctrl_shift != 0) try a.shrRegImm8(.rax, f.ctrl_shift);
                try a.andRegImm32(.rax, 3);
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, is_nil);
                try a.subRegImm32(.rax, 1);
                try a.movRegImm32(.rdx, 3);
                try a.jmp(done);
                a.bind(is_nil);
                try a.xorRegReg(.rdx, .rdx);
                a.bind(done);
            },
            .dyn_scalar => {
                const is_nil = try a.label();
                const done = try a.label();
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rdx, .r8, 0);
                if (f.ctrl_shift != 0) try a.shrRegImm8(.rdx, f.ctrl_shift);
                try a.andRegImm32(.rdx, 3);
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, is_nil);
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movRegMem(.rax, .r8, @intCast(f.payload_off));
                try a.jmp(done);
                a.bind(is_nil);
                try a.xorRegReg(.rax, .rax);
                a.bind(done);
            },
        }
    }

    /// Compute address of ctrl byte `ctrl_byte` for row `rsi` of `desc*` (`rdi`) into `r8`.
    /// Clobbers `r10`, `r8`. Preserves `rdi`, `rsi`, `rax`, `rdx`, `rcx`.
    fn emitCtrlByteAddr(e: *Emitter, layout: *const lay.Layout, ctrl_byte: u16) !void {
        const a = e.a;
        if (layout.split) {
            try a.movRegMem(.r10, .rdi, alloc.base_ptr);
            try emitScaledAddr(a, .r8, .r10, .rsi, layout.ctrl_stride);
            if (ctrl_byte != 0) try a.addRegImm32(.r8, @intCast(ctrl_byte));
        } else {
            try a.movRegMem(.r10, .rdi, alloc.hot_ptr);
            try emitScaledAddr(a, .r8, .r10, .rsi, layout.hot_stride);
            const off: u16 = layout.aos_ctrl_off + ctrl_byte;
            if (off != 0) try a.addRegImm32(.r8, @intCast(off));
        }
    }

    /// Store `(rax = payload, rdx = tag)` into field `f_idx` of row `rsi` in `desc*` (`rdi`).
    /// Preserves `rdi`, `rsi`.
    fn emitRowFieldStore(e: *Emitter, layout: *const lay.Layout, f_idx: u8) !void {
        const a = e.a;
        const f = layout.fields[f_idx];
        switch (f.rep) {
            .always_nil => {},
            .pure_int, .pure_float => {
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movMemReg(.r8, @intCast(f.payload_off), .rax);
            },
            .pure_bool => {
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rcx, .r8, 0);
                const bit: u8 = @as(u8, 1) << f.ctrl_shift;
                try a.andRegImm32(.rcx, @as(i32, ~bit & 0xff));
                try a.andRegImm32(.rax, 1);
                if (f.ctrl_shift != 0) try a.shlRegImm8(.rax, f.ctrl_shift);
                try a.orRegReg(.rcx, .rax);
                try a.movByteMemReg(.r8, 0, .rcx);
            },
            .opt_int, .opt_float => {
                const store_nil = try a.label();
                const done = try a.label();
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rcx, .r8, 0);
                const bit: u8 = @as(u8, 1) << f.ctrl_shift;
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, store_nil);
                try a.orRegImm32(.rcx, bit);
                try a.movByteMemReg(.r8, 0, .rcx);
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movMemReg(.r8, @intCast(f.payload_off), .rax);
                try a.jmp(done);
                a.bind(store_nil);
                try a.andRegImm32(.rcx, @as(i32, ~bit & 0xff));
                try a.movByteMemReg(.r8, 0, .rcx);
                a.bind(done);
            },
            .opt_bool => {
                // 2-bit ctrl: tag==0 -> 0, tag!=0 -> (rax&1) + 1
                const is_nil = try a.label();
                const write_ctrl = try a.label();
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, is_nil);
                try a.andRegImm32(.rax, 1);
                try a.addRegImm32(.rax, 1);
                try a.jmp(write_ctrl);
                a.bind(is_nil);
                try a.xorRegReg(.rax, .rax);
                a.bind(write_ctrl);
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rcx, .r8, 0);
                const mask2: u8 = @as(u8, 3) << f.ctrl_shift;
                try a.andRegImm32(.rcx, @as(i32, ~mask2 & 0xff));
                if (f.ctrl_shift != 0) try a.shlRegImm8(.rax, f.ctrl_shift);
                try a.orRegReg(.rcx, .rax);
                try a.movByteMemReg(.r8, 0, .rcx);
            },
            .dyn_scalar => {
                try e.emitCtrlByteAddr(layout, f.ctrl_byte);
                try a.movzxRegMem8(.rcx, .r8, 0);
                const mask2: u8 = @as(u8, 3) << f.ctrl_shift;
                try a.andRegImm32(.rcx, @as(i32, ~mask2 & 0xff));
                try a.movRegReg(.r9, .rdx);
                try a.andRegImm32(.r9, 3);
                if (f.ctrl_shift != 0) try a.shlRegImm8(.r9, f.ctrl_shift);
                try a.orRegReg(.rcx, .r9);
                try a.movByteMemReg(.r8, 0, .rcx);
                const ptr_off: i32 = if (layout.split and f.group == .cold) alloc.cold_ptr else alloc.hot_ptr;
                const stride: u16 = if (layout.split and f.group == .cold) layout.cold_stride else layout.hot_stride;
                try a.movRegMem(.r10, .rdi, ptr_off);
                try emitScaledAddr(a, .r8, .r10, .rsi, stride);
                try a.movMemReg(.r8, @intCast(f.payload_off), .rax);
            },
        }
    }

    /// Store all fields of a scalar-replaced `RecordSite` (`r_idx`) into row `rsi` of `desc*` (`rdi`).
    /// Preserves `rdi`, `rsi`.
    fn emitStoreRecordToRow(e: *Emitter, sh: *const q.Shape, r_idx: u8) !void {
        const a = e.a;
        const rs = &e.ctx.sites[r_idx];
        const layout = &sh.layout;
        // Fast path: contiguous AoS with zero ctrl bytes (e.g. retained_records 24 B/rec):
        // compute row pointer ONCE in r8 and emit flat stores!
        if (!layout.split and layout.ctrl_stride == 0 and layout.hot_stride > 0) {
            var all_pure = true;
            for (layout.fields[0..layout.field_count]) |f| {
                if (f.rep != .pure_int and f.rep != .pure_float and f.rep != .always_nil) {
                    all_pure = false;
                    break;
                }
            }
            if (all_pure) {
                try a.movRegMem(.r10, .rdi, alloc.hot_ptr);
                try emitScaledAddr(a, .r8, .r10, .rsi, layout.hot_stride);
                for (layout.fields[0..layout.field_count], 0..) |f, f_idx| {
                    if (f.rep == .always_nil) continue;
                    try a.movRegMem(.rax, .rbp, rs.field_offsets[f_idx]);
                    try a.movMemReg(.r8, @intCast(f.payload_off), .rax);
                }
                return;
            }
        }
        // General path: zero ctrl bytes for this row, then write every field.
        if (layout.ctrl_stride > 0) {
            for (0..layout.ctrl_stride) |cb| {
                try e.emitCtrlByteAddr(layout, @intCast(cb));
                try a.movByteMemImm(.r8, 0, 0);
            }
        } else if (!layout.split) {
            const cbytes = layout.hot_stride - layout.aos_ctrl_off;
            if (cbytes > 0) {
                for (0..cbytes) |cb| {
                    try e.emitCtrlByteAddr(layout, @intCast(cb));
                    try a.movByteMemImm(.r8, 0, 0);
                }
            }
        }
        for (0..layout.field_count) |f_idx| {
            const f = layout.fields[f_idx];
            if (f.rep == .always_nil) continue;
            try a.movRegMem(.rax, .rbp, rs.field_offsets[f_idx]);
            try a.movRegMem(.rdx, .rbp, rs.field_offsets[f_idx] + 8);
            try e.emitRowFieldStore(layout, @intCast(f_idx));
        }
    }

    fn emitStoreMergedRecordToRow(e: *Emitter, sh: *const q.Shape, reg_slot: i32) !void {
        const a = e.a;
        const layout = &sh.layout;
        if (layout.ctrl_stride > 0) {
            for (0..layout.ctrl_stride) |cb| {
                try e.emitCtrlByteAddr(layout, @intCast(cb));
                try a.movByteMemImm(.r8, 0, 0);
            }
        } else if (!layout.split) {
            const cbytes = layout.hot_stride - layout.aos_ctrl_off;
            if (cbytes > 0) {
                for (0..cbytes) |cb| {
                    try e.emitCtrlByteAddr(layout, @intCast(cb));
                    try a.movByteMemImm(.r8, 0, 0);
                }
            }
        }
        for (0..layout.field_count) |f_idx| {
            const f = layout.fields[f_idx];
            if (f.rep == .always_nil) continue;
            try a.movRegMem(.r9, .rbp, reg_slot);
            try a.movRegMem(.rax, .r9, @as(i32, @intCast(f_idx)) * 16);
            try a.movRegMem(.rdx, .r9, @as(i32, @intCast(f_idx)) * 16 + 8);
            try e.emitRowFieldStore(layout, @intCast(f_idx));
        }
    }

    /// Decode a 1-based Lua index at `idx_slot` (fact `idx_f`) into 0-based `rsi`.
    /// On read: jumps to `on_oob` if not an exact integer in `1..[rdi+length]`.
    /// On write: jumps to `errors[8]` (nil key) / `errors[9]` (NaN key), or `on_oob` if non-positive/non-int.
    fn emitDecodeIndex(
        e: *Emitter,
        idx_slot: i32,
        idx_f: q.Fact,
        in_bounds: bool,
        for_write: bool,
        line: u32,
        on_oob: L,
    ) !void {
        const a = e.a;
        if (in_bounds and idx_f.mask == q.int) {
            try a.movRegMem(.rsi, .rbp, idx_slot);
            try a.subRegImm32(.rsi, 1);
            return;
        }
        if (idx_f.mask == q.int) {
            try a.movRegMem(.rsi, .rbp, idx_slot);
            try a.subRegImm32(.rsi, 1);
            if (!for_write) {
                try a.cmpRegMem(.rsi, .rdi, alloc.length);
                try a.jcc(.ae, on_oob);
            }
            return;
        }
        const is_int = try a.label();
        const is_flt = try a.label();
        const ready = try a.label();
        try a.movRegMem(.rax, .rbp, idx_slot);
        try a.movRegMem(.rcx, .rbp, idx_slot + 8);
        try a.cmpRegImm32(.rcx, 1);
        try a.jcc(.e, is_int);
        try a.cmpRegImm32(.rcx, 2);
        try a.jcc(.e, is_flt);
        if (for_write) {
            try a.cmpRegImm32(.rcx, 0);
            try a.jcc(.ne, on_oob);
            e.key_errors = true;
            try a.movRegImm32(.r11, line);
            try a.jmp(e.errors[8]);
        } else {
            try a.jmp(on_oob);
        }

        a.bind(is_flt);
        try a.movqXmmReg(x.xmm0, .rax);
        try a.ucomisdRegReg(x.xmm0, x.xmm0);
        if (for_write) {
            const not_nan = try a.label();
            try a.jcc(.np, not_nan);
            e.key_errors = true;
            try a.movRegImm32(.r11, line);
            try a.jmp(e.errors[9]);
            a.bind(not_nan);
        } else {
            try a.jcc(.p, on_oob);
        }
        try a.cvttsd2siRegReg(.rsi, x.xmm0);
        try a.cvtsi2sdRegReg(x.xmm1, .rsi);
        try a.ucomisdRegReg(x.xmm0, x.xmm1);
        try a.jcc(.ne, on_oob);
        try a.jmp(ready);

        a.bind(is_int);
        try a.movRegReg(.rsi, .rax);

        a.bind(ready);
        try a.subRegImm32(.rsi, 1);
        if (!for_write) {
            try a.cmpRegMem(.rsi, .rdi, alloc.length);
            try a.jcc(.ae, on_oob);
        }
    }

    fn emitCompare(e: *Emitter, plan: *Plan, pc: u32) !void {
        const a = e.a;
        const p = plan.graph.p;
        const i = p.code[pc];
        const n = plan.graph.nodes[pc];
        const line = plan.info[pc].line;
        const branch = bc.cmpBranchOf(i.op);
        const eq = bc.eqFormOf(i.op);
        const rel = if (branch) |f| f.rel else switch (i.op) {
            .lt => bc.CmpRel.lt,
            .le => bc.CmpRel.le,
            .ge => bc.CmpRel.ge,
            .gt => bc.CmpRel.gt,
            else => bc.CmpRel.eq,
        };
        const k = if (branch != null) bc.cmpConstant(i, p) else if (eq != null) bc.eqConstant(i, p) else null;
        const bf = plan.values[n.b];
        const cf: ?q.Fact = if (k == null) plan.values[n.c] else null;

        // Equality involving objects (record / record_array / prim_array / row_ref) vs nil or scalar.
        if (rel == .eq) {
            const neg = eq != null and eq.?.negate;
            const b_obj = bf.obj != .none;
            const c_obj = cf != null and cf.?.obj != .none;
            if (b_obj or c_obj) {
                const obj_f = if (b_obj) bf else cf.?;
                const obj_slot = if (b_obj) plan.reg(i.b) else plan.reg(i.c);
                const other_is_nil = if (b_obj)
                    (if (k) |kv| kv.isNil() else (cf.?.obj == .none and cf.?.mask == q.nil))
                else
                    (bf.obj == .none and bf.mask == q.nil);
                const other_maybe_nil = if (b_obj)
                    (if (k) |kv| kv.isNil() else (cf.?.obj == .none and (cf.?.mask & q.nil) != 0))
                else
                    (bf.obj == .none and (bf.mask & q.nil) != 0);

                if (obj_f.obj == .row_ref and (obj_f.mask & q.nil) != 0 and other_maybe_nil) {
                    if (other_is_nil) {
                        // row_ref == nil  <=>  desc_ptr == 0
                        try a.cmpQwordMemImm8(.rbp, obj_slot, 0);
                        try a.setcc(if (neg) .ne else .e, .rax);
                        try a.movzxRegReg8(.rax, .rax);
                        return;
                    } else {
                        // row_ref == dyn_scalar  <=>  desc_ptr == 0 and other_tag == 0
                        const other_slot = if (b_obj) plan.reg(i.c) else plan.reg(i.b);
                        try a.movRegMem(.rax, .rbp, obj_slot);
                        try a.orRegMem(.rax, .rbp, other_slot + 8);
                        try a.cmpRegImm32(.rax, 0);
                        try a.setcc(if (neg) .ne else .e, .rax);
                        try a.movzxRegReg8(.rax, .rax);
                        return;
                    }
                }
                // Non-nil object vs scalar or nil -> always false (or true if negated)
                try a.movRegImm32(.rax, if (neg) 1 else 0);
                return;
            }
        }

        // Fast pure-int comparison!
        const lhs_int = bf.mask == q.int and bf.obj == .none;
        const rhs_int = if (k) |v| v.isInt() else (cf.?.mask == q.int and cf.?.obj == .none);
        if (lhs_int and rhs_int) {
            try a.movRegMem(.rsi, .rbp, plan.reg(i.b));
            if (k) |v| {
                const iv = v.asInt();
                if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                    try a.cmpRegImm32(.rsi, @intCast(iv));
                } else {
                    try a.movRegImm64(.rcx, iv);
                    try a.cmpRegReg(.rsi, .rcx);
                }
            } else {
                try a.cmpRegMem(.rsi, .rbp, plan.reg(i.c));
            }
            try a.setcc(switch (rel) {
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
                .eq => if (eq != null and eq.?.negate) .ne else .e,
            }, .rax);
            try a.movzxRegReg8(.rax, .rax);
            return;
        }

        // General scalar comparison via sealed dense_loop_compare.emit + full nil/bool fault checks!
        e.compares = true;
        try a.movRegMem(.rsi, .rbp, plan.reg(i.b));
        try a.movRegMem(.rdx, .rbp, plan.reg(i.b) + 8);
        if (k) |v| {
            if (v.isInt()) {
                try a.movRegImm64(.rcx, v.asInt());
                try a.movRegImm32(.r8, 1);
            } else if (v.isFloat()) {
                try a.movRegImm64(.rcx, @bitCast(v.asFloat()));
                try a.movRegImm32(.r8, 2);
            } else if (v.isBool()) {
                try a.movRegImm32(.rcx, @intFromBool(v.asBool()));
                try a.movRegImm32(.r8, 3);
            } else {
                try a.xorRegReg(.rcx, .rcx);
                try a.xorRegReg(.r8, .r8);
            }
        } else {
            try a.movRegMem(.rcx, .rbp, plan.reg(i.c));
            try a.movRegMem(.r8, .rbp, plan.reg(i.c) + 8);
        }

        if (rel != .eq) {
            const b_bad = (bf.mask & (q.nil | q.boolean)) != 0;
            const c_bad = if (k) |v| (!v.isInt() and !v.isFloat()) else ((cf.?.mask & (q.nil | q.boolean)) != 0);
            if (b_bad or c_bad) {
                const reverse = rel == .gt or rel == .ge;
                const b_ok = try a.label();
                const both_ok = try a.label();
                // Check if lhs is non-numeric (tag 0=nil or 3=bool)
                const b_nil = try a.label();
                const b_bool = try a.label();
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, b_nil);
                try a.cmpRegImm32(.rdx, 3);
                try a.jcc(.e, b_bool);
                try a.jmp(b_ok);

                a.bind(b_nil);
                try a.cmpRegImm32(.r8, 0);
                try a.jcc(.e, try e.faults.add(a, "attempt to compare two nil values at ", line));
                try a.cmpRegImm32(.r8, 3);
                try a.jcc(.e, try e.faults.add(a, if (reverse) "attempt to compare boolean with nil at " else "attempt to compare nil with boolean at ", line));
                try a.jmp(try e.faults.add(a, if (reverse) "attempt to compare number with nil at " else "attempt to compare nil with number at ", line));

                a.bind(b_bool);
                try a.cmpRegImm32(.r8, 3);
                try a.jcc(.e, try e.faults.add(a, "attempt to compare two boolean values at ", line));
                try a.cmpRegImm32(.r8, 0);
                try a.jcc(.e, try e.faults.add(a, if (reverse) "attempt to compare nil with boolean at " else "attempt to compare boolean with nil at ", line));
                try a.jmp(try e.faults.add(a, if (reverse) "attempt to compare number with boolean at " else "attempt to compare boolean with number at ", line));

                a.bind(b_ok);
                try a.cmpRegImm32(.r8, 0);
                try a.jcc(.e, try e.faults.add(a, if (reverse) "attempt to compare nil with number at " else "attempt to compare number with nil at ", line));
                try a.cmpRegImm32(.r8, 3);
                try a.jcc(.e, try e.faults.add(a, if (reverse) "attempt to compare boolean with number at " else "attempt to compare number with boolean at ", line));
                a.bind(both_ok);
            }
        }
        try rt.call(a, e.compare);
        try a.movRegImm32Sx(.rcx, if (rel == .ge or rel == .gt) -1 else 1);
        try a.cmpRegImm32(.rax, 2);
        try a.cmovccRegReg(.e, .rax, .rcx);
        try a.cmpRegImm32(.rax, 0);
        try a.setcc(switch (rel) {
            .lt => .l,
            .le => .le,
            .gt => .g,
            .ge => .ge,
            .eq => if (eq != null and eq.?.negate) .ne else .e,
        }, .rax);
        try a.movzxRegReg8(.rax, .rax);
    }

    fn emitCall(e: *Emitter, plan: *Plan, pc: u32) std.mem.Allocator.Error!void {
        const a = e.a;
        const g = plan.graph;
        const i = g.p.code[pc];
        const n = g.nodes[pc];
        const dst = plan.reg(i.a);
        const line = plan.info[pc].line;
        switch (plan.values[n.a].special) {
            .print => {
                for (n.tail, 0..) |id, k| {
                    if (k != 0) try rt.call(a, e.print.tab);
                    const f = plan.values[id];
                    const src = plan.reg(i.a + 1 + @as(u16, @intCast(k)));
                    if (f.special == .literal) {
                        try cli.span(a, try e.literal(f.text), f.text.len);
                        try rt.call(a, e.print.span);
                    } else {
                        try a.movRegMem(.rdi, .rbp, src);
                        try a.movRegMem(.rdx, .rbp, src + 8);
                        try rt.call(a, if ((f.mask & q.boolean) != 0) e.show else e.l.show);
                    }
                }
                try rt.call(a, e.print.line);
            },
            .tonumber => {
                const input = plan.values[n.tail[0]];
                if (input.special == .none) return copy(a, dst, plan.reg(i.a + 1));
                e.parses = true;
                const base = plan.info[pc].radix;
                try a.movRegImm32(.rdx, base);
                if (input.special == .literal) {
                    try cli.argument(a, try e.literal(input.text), input.text.len);
                    try rt.call(a, e.l.parse);
                } else if (input.exact.? == 0) {
                    try cli.argument(a, e.l.path, e.path.len);
                    try rt.call(a, e.l.parse);
                } else {
                    if (base != 0) {
                        e.missing = true;
                        try a.movRegImm32(.rcx, line);
                    }
                    try a.movRegImm64(.rdi, input.exact.?);
                    try rt.call(a, e.l.argv);
                }
                try save(a, dst);
            },
            .floor => {
                const arg_f = plan.values[n.tail[0]];
                const src = plan.reg(i.a + 1);
                if (arg_f.mask == q.int) {
                    try copy(a, dst, src);
                } else {
                    try a.movRegMem(.rsi, .rbp, src);
                    try a.movRegMem(.rdx, .rbp, src + 8);
                    if ((arg_f.mask & q.boolean) != 0) {
                        try a.cmpRegImm32(.rdx, 3);
                        try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'floor' (number expected, got boolean) at ", line));
                    }
                    if ((arg_f.mask & q.nil) != 0) {
                        try a.cmpRegImm32(.rdx, 0);
                        try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'floor' (number expected, got nil) at ", line));
                    }
                    try a.movRegImm32(.r11, line);
                    try e.bodies.call(a, .{ .code = .floor, .left = .{ .kind = .dynamic }, .right = .{ .kind = .dynamic }, .line = line });
                    try save(a, dst);
                }
            },
            .abs => {
                const arg_f = plan.values[n.tail[0]];
                const src = plan.reg(i.a + 1);
                if (arg_f.mask == q.int) {
                    try a.movRegMem(.rax, .rbp, src);
                    try a.movRegReg(.rdx, .rax);
                    try a.sarRegImm8(.rdx, 63);
                    try a.xorRegReg(.rax, .rdx);
                    try a.subRegReg(.rax, .rdx);
                    try a.movMemReg(.rbp, dst, .rax);
                    try a.movMemImm32(.rbp, dst + 8, 1);
                } else if (arg_f.mask == q.float) {
                    try a.movRegMem(.rax, .rbp, src);
                    try a.movRegImm64(.rcx, 0x7fffffffffffffff);
                    try a.andRegReg(.rax, .rcx);
                    try a.movMemReg(.rbp, dst, .rax);
                    try a.movMemImm32(.rbp, dst + 8, 2);
                } else {
                    const is_flt = try a.label();
                    const done = try a.label();
                    try a.movRegMem(.rax, .rbp, src);
                    try a.movRegMem(.rdx, .rbp, src + 8);
                    try a.cmpRegImm32(.rdx, 0);
                    try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'abs' (number expected, got nil) at ", line));
                    try a.cmpRegImm32(.rdx, 3);
                    try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'abs' (number expected, got boolean) at ", line));
                    try a.cmpRegImm32(.rdx, 2);
                    try a.jcc(.e, is_flt);
                    try a.movRegReg(.rcx, .rax);
                    try a.sarRegImm8(.rcx, 63);
                    try a.xorRegReg(.rax, .rcx);
                    try a.subRegReg(.rax, .rcx);
                    try a.jmp(done);
                    a.bind(is_flt);
                    try a.movRegImm64(.rcx, 0x7fffffffffffffff);
                    try a.andRegReg(.rax, .rcx);
                    a.bind(done);
                    try save(a, dst);
                }
            },
            .sqrt => {
                const arg_f = plan.values[n.tail[0]];
                const src = plan.reg(i.a + 1);
                if (arg_f.mask == q.float) {
                    try a.movsdRegMem(x.xmm0, .rbp, src);
                    try a.sqrtsdRegReg(x.xmm0, x.xmm0);
                    try a.movsdMemReg(.rbp, dst, x.xmm0);
                    try a.movMemImm32(.rbp, dst + 8, 2);
                } else if (arg_f.mask == q.int) {
                    try a.cvtsi2sdRegMem(x.xmm0, .rbp, src);
                    try a.sqrtsdRegReg(x.xmm0, x.xmm0);
                    try a.movsdMemReg(.rbp, dst, x.xmm0);
                    try a.movMemImm32(.rbp, dst + 8, 2);
                } else {
                    const is_flt = try a.label();
                    const do_sqrt = try a.label();
                    try a.movRegMem(.rax, .rbp, src);
                    try a.movRegMem(.rdx, .rbp, src + 8);
                    try a.cmpRegImm32(.rdx, 0);
                    try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'sqrt' (number expected, got nil) at ", line));
                    try a.cmpRegImm32(.rdx, 3);
                    try a.jcc(.e, try e.faults.add(a, "bad argument #1 to 'sqrt' (number expected, got boolean) at ", line));
                    try a.cmpRegImm32(.rdx, 2);
                    try a.jcc(.e, is_flt);
                    try a.cvtsi2sdRegReg(x.xmm0, .rax);
                    try a.jmp(do_sqrt);
                    a.bind(is_flt);
                    try a.movqXmmReg(x.xmm0, .rax);
                    a.bind(do_sqrt);
                    try a.sqrtsdRegReg(x.xmm0, x.xmm0);
                    try a.movsdMemReg(.rbp, dst, x.xmm0);
                    try a.movMemImm32(.rbp, dst + 8, 2);
                }
            },
            .closure => {
                const child = plan.info[pc].child.?;
                const start = a.code.items.len;
                const np = child.graph.p.num_params;
                for (0..np) |k| {
                    if (k < n.tail.len) {
                        try copy(a, child.reg(@intCast(k)), plan.reg(i.a + 1 + @as(u16, @intCast(k))));
                    } else {
                        try immediate(a, child.reg(@intCast(k)), 0, 0);
                    }
                }
                const done = try a.label();
                try e.body(child, done, dst);
                if (plan.graph.p.main_chunk) e.cloned_bytes +|= a.code.items.len - start;
                if (e.cloned_bytes > 131072) return error.OutOfMemory;
                a.bind(done);
            },
            else => unreachable,
        }
    }

    fn emitPrimArrayRead(e: *Emitter, s_idx: u8, idx_slot: i32, idx_f: q.Fact, in_bounds: bool, dst: i32, line: u32) !void {
        const a = e.a;
        const s = &e.ctx.sites[s_idx];
        const stride = primStride(s.elem_mask);
        if (stride == 0) {
            try immediate(a, dst, 0, 0);
            return;
        }
        const oob = try a.label();
        const done = try a.label();
        try e.emitDecodeIndex(idx_slot, idx_f, in_bounds, false, line, oob);
        try a.movRegMem(.r10, .rdi, alloc.hot_ptr);
        if (stride == 8) {
            try a.loadRegMemSib(.rax, .r10, .rsi, 8, false, 0);
            try a.movMemReg(.rbp, dst, .rax);
            try a.movMemImm32(.rbp, dst + 8, if (s.elem_mask == q.int) 1 else 2);
        } else if (stride == 1) {
            try a.loadRegMemSib(.rax, .r10, .rsi, 1, false, 0);
            try a.movMemReg(.rbp, dst, .rax);
            try a.movMemImm32(.rbp, dst + 8, 3);
        } else {
            try emitScaledAddr(a, .r8, .r10, .rsi, 16);
            try a.movRegMem(.rax, .r8, 0);
            try a.movRegMem(.rdx, .r8, 8);
            try save(a, dst);
        }
        if (!in_bounds or idx_f.mask != q.int) {
            try a.jmp(done);
            a.bind(oob);
            try immediate(a, dst, 0, 0);
            a.bind(done);
        }
    }

    fn emitPrimArrayWrite(e: *Emitter, s_idx: u8, idx_slot: i32, idx_f: q.Fact, val_slot: i32, in_bounds: bool, line: u32) !void {
        const a = e.a;
        const s = &e.ctx.sites[s_idx];
        const stride = primStride(s.elem_mask);
        if (stride == 0) return;
        const bad = try a.label();
        try e.emitDecodeIndex(idx_slot, idx_f, in_bounds, true, line, bad);
        if (!in_bounds) {
            // Check 1 <= idx <= length + 1 (0 <= rsi <= length), grow if needed!
            try a.cmpRegImm32(.rsi, 0);
            try a.jcc(.l, bad);
            try a.push(.rdi);
            try a.push(.rsi);
            try a.addRegImm32(.rsi, 1);
            try a.movRegImm32(.rdx, stride);
            try rt.call(a, e.mem.grow);
            try a.pop(.rsi);
            try a.pop(.rdi);
            try a.cmpRegImm32(.rax, 0);
            try a.jcc(.ne, e.errors[4]);
            // Update length = max(length, rsi + 1)
            const len_ok = try a.label();
            try a.movRegReg(.rax, .rsi);
            try a.addRegImm32(.rax, 1);
            try a.cmpRegMem(.rax, .rdi, alloc.length);
            try a.jcc(.be, len_ok);
            try a.movMemReg(.rdi, alloc.length, .rax);
            a.bind(len_ok);
        } else if (s.fill_reads_self) {
            const len_ok = try a.label();
            try a.movRegReg(.rax, .rsi);
            try a.addRegImm32(.rax, 1);
            try a.cmpRegMem(.rax, .rdi, alloc.length);
            try a.jcc(.be, len_ok);
            try a.movMemReg(.rdi, alloc.length, .rax);
            a.bind(len_ok);
        }
        try a.movRegMem(.r10, .rdi, alloc.hot_ptr);
        try a.movRegMem(.rax, .rbp, val_slot);
        if (stride == 8) {
            try a.storeMemSibReg(.r10, .rsi, 8, 0, .rax);
        } else if (stride == 1) {
            try a.storeMemSibReg(.r10, .rsi, 1, 0, .rax);
        } else {
            try a.movRegMem(.rdx, .rbp, val_slot + 8);
            try emitScaledAddr(a, .r8, .r10, .rsi, 16);
            try a.movMemReg(.r8, 0, .rax);
            try a.movMemReg(.r8, 8, .rdx);
        }
        if (!in_bounds or idx_f.mask != q.int) {
            const done = try a.label();
            try a.jmp(done);
            a.bind(bad);
            try a.movRegImm32(.r11, line);
            try a.jmp(e.errors[4]);
            a.bind(done);
        }
    }

    fn body(e: *Emitter, plan: *Plan, ret_target: L, ret_dst: ?i32) std.mem.Allocator.Error!void {
        const a = e.a;
        const g = plan.graph;
        const p = g.p;
        const labels = try e.ctx.mem.alloc(L, p.code.len + 1);
        for (labels) |*lbl| lbl.* = try a.label();

        for (p.code, 0..) |i, raw_pc| {
            const pc: u32 = @intCast(raw_pc);
            a.bind(labels[pc]);
            if (!p.dom.reachable(pc)) continue;
            const n = g.nodes[pc];
            const info = plan.info[pc];
            const dst = plan.reg(i.a);

            switch (i.op) {
                .loop, .close_upvalues => {},
                .load_nil => for (0..i.b + 1) |k| try immediate(a, plan.reg(i.a + @as(u16, @intCast(k))), 0, 0),
                .load_bool => {
                    try immediate(a, dst, i.b, 3);
                    if (i.c != 0) try a.jmp(labels[pc + 2]);
                },
                .load_int => try immediate(a, dst, i.aux, 1),
                .load_const => {
                    const v = p.constants[i.b];
                    if (v.isInt()) {
                        try immediate(a, dst, v.asInt(), 1);
                    } else if (v.isFloat()) {
                        try immediate(a, dst, @bitCast(v.asFloat()), 2);
                    } else if (v.isBool()) {
                        try immediate(a, dst, @intFromBool(v.asBool()), 3);
                    } else if (v.isNil()) {
                        try immediate(a, dst, 0, 0);
                    }
                },
                .move => try copy(a, dst, plan.reg(i.b)),
                .get_global, .closure => {},
                .get_upval => try copy(a, dst, info.upval_slot),
                .new_table => {
                    const s_idx = info.site.?;
                    const s = &e.ctx.sites[s_idx];
                    switch (s.kind) {
                        .record_array, .prim_array => {
                            e.has_arrays = true;
                            if (s.in_loop) {
                                try alloc.address(a, .rdi, s.offset);
                                try rt.call(a, e.mem.release);
                            }
                            try alloc.address(a, .rax, s.offset);
                            try a.movMemReg(.rbp, dst, .rax);
                            try a.movMemImm32(.rbp, dst + 8, 0);
                        },
                        .record => {
                            const sh = &e.ctx.shapes[e.ctx.findShape(s.shape)];
                            // Clear tag of any non-always-written field so reused loop records start nil!
                            for (sh.layout.fields[0..sh.layout.field_count], 0..) |f, f_idx| {
                                if (!f.always_written) {
                                    try a.movMemImm32(.rbp, s.field_offsets[f_idx] + 8, 0);
                                    try a.movMemImm32(.rbp, s.field_offsets[f_idx], 0);
                                }
                            }
                            if (s.nested_parent == null) {
                                try alloc.address(a, .rax, s.offset);
                                try a.movMemReg(.rbp, dst, .rax);
                                try a.movMemImm32(.rbp, dst + 8, 0);
                            }
                        },
                        .unknown => {},
                    }
                },
                .set_list => {
                    const s_idx: u8 = @intCast(@ctz(plan.values[n.c].sites));
                    const s = &e.ctx.sites[s_idx];
                    const k0: i64 = i.aux;
                    const count = n.tail.len;
                    if (count == 0) continue;
                    try a.movRegMem(.rdi, .rbp, plan.reg(i.c));
                    if (s.kind == .record_array) {
                        const sh = &e.ctx.shapes[e.ctx.findShape(s.shape)];
                        const needed: u64 = @intCast(k0 - 1 + @as(i64, @intCast(count)));
                        if (sh.layout.total_stride > 0) {
                            try a.push(.rdi);
                            try a.movRegImm64(.rsi, @intCast(needed));
                            try a.movRegImm32(.rdx, sh.layout.total_stride);
                            try rt.call(a, e.mem.grow);
                            try a.pop(.rdi);
                            try a.cmpRegImm32(.rax, 0);
                            try a.jcc(.ne, e.errors[4]);
                        }
                        try a.movRegImm64(.rax, @intCast(needed));
                        const len_ok = try a.label();
                        try a.cmpRegMem(.rax, .rdi, alloc.length);
                        try a.jcc(.be, len_ok);
                        try a.movMemReg(.rdi, alloc.length, .rax);
                        a.bind(len_ok);
                        for (n.tail, 0..) |id, k| {
                            const r_idx: u8 = @intCast(@ctz(plan.values[id].sites));
                            try a.movRegImm64(.rsi, k0 - 1 + @as(i64, @intCast(k)));
                            try e.emitStoreRecordToRow(sh, r_idx);
                        }
                    } else if (s.kind == .prim_array) {
                        const stride = primStride(s.elem_mask);
                        const needed: u64 = @intCast(k0 - 1 + @as(i64, @intCast(count)));
                        if (stride > 0) {
                            try a.push(.rdi);
                            try a.movRegImm64(.rsi, @intCast(needed));
                            try a.movRegImm32(.rdx, stride);
                            try rt.call(a, e.mem.grow);
                            try a.pop(.rdi);
                            try a.cmpRegImm32(.rax, 0);
                            try a.jcc(.ne, e.errors[4]);
                        }
                        try a.movRegImm64(.rax, @intCast(needed));
                        const len_ok = try a.label();
                        try a.cmpRegMem(.rax, .rdi, alloc.length);
                        try a.jcc(.be, len_ok);
                        try a.movMemReg(.rdi, alloc.length, .rax);
                        a.bind(len_ok);
                        if (stride > 0) {
                            try a.movRegMem(.r10, .rdi, alloc.hot_ptr);
                            for (0..count) |k| {
                                const vslot = plan.reg(i.a + @as(u16, @intCast(k)));
                                try a.movRegImm64(.rsi, k0 - 1 + @as(i64, @intCast(k)));
                                try a.movRegMem(.rax, .rbp, vslot);
                                if (stride == 8) {
                                    try a.storeMemSibReg(.r10, .rsi, 8, 0, .rax);
                                } else if (stride == 1) {
                                    try a.storeMemSibReg(.r10, .rsi, 1, 0, .rax);
                                } else {
                                    try a.movRegMem(.rdx, .rbp, vslot + 8);
                                    try emitScaledAddr(a, .r8, .r10, .rsi, 16);
                                    try a.movMemReg(.r8, 0, .rax);
                                    try a.movMemReg(.r8, 8, .rdx);
                                }
                            }
                        }
                    }
                },
                .get_field => {
                    const obj = plan.values[n.b];
                    if (obj.special == .math) {
                        if (info.bits) |bits| {
                            try immediate(a, dst, bits, if (plan.values[n.out].mask == q.int) 1 else 2);
                        }
                        continue;
                    }
                    if (obj.obj == .none) {
                        try e.emitScalarIndexFault(p, pc, i.b, plan.reg(i.b), obj, info.line);
                        continue;
                    }
                    if (info.sub_prefix.len != 0) {
                        // Nested sub-record reference: check nil if nullable row_ref, then copy ref!
                        if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                            try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                            try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                        }
                        try copy(a, dst, plan.reg(i.b));
                        continue;
                    }
                    if (info.field_idx == null) {
                        // Reading an unwritten field on a valid record/row_ref -> check nil if nullable row_ref, else nil.
                        if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                            try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                            try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                        }
                        try immediate(a, dst, 0, 0);
                        continue;
                    }
                    const f_idx = info.field_idx.?;
                    if (obj.obj == .record) {
                        if (@popCount(obj.sites) == 1) {
                            const rs = &e.ctx.sites[@ctz(obj.sites)];
                            try copy(a, dst, rs.field_offsets[f_idx]);
                        } else {
                            try a.movRegMem(.r8, .rbp, plan.reg(i.b));
                            try a.movRegMem(.rax, .r8, @as(i32, f_idx) * 16);
                            try a.movRegMem(.rdx, .r8, @as(i32, f_idx) * 16 + 8);
                            try save(a, dst);
                        }
                    } else {
                        // RowRef read!
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                        if ((obj.mask & q.nil) != 0) {
                            try a.cmpRegImm32(.rdi, 0);
                            try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                        }
                        try a.movRegMem(.rsi, .rbp, plan.reg(i.b) + 8);
                        const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                        try e.emitRowFieldLoad(&sh.layout, f_idx);
                        try save(a, dst);
                    }
                },
                .set_field => {
                    const obj = plan.values[n.a];
                    if (obj.obj == .none) {
                        try e.emitScalarIndexFault(p, pc, i.a, plan.reg(i.a), obj, info.line);
                        continue;
                    }
                    if (info.attach_child_site != null) {
                        // Child's fields already alias directly into parent's flattened slots!
                        continue;
                    }
                    const f_idx = info.field_idx orelse continue;
                    const vslot = plan.reg(i.c);
                    if (obj.obj == .record) {
                        if (@popCount(obj.sites) == 1) {
                            const rs = &e.ctx.sites[@ctz(obj.sites)];
                            try copy(a, rs.field_offsets[f_idx], vslot);
                        } else {
                            try a.movRegMem(.r8, .rbp, plan.reg(i.a));
                            try a.movRegMem(.rax, .rbp, vslot);
                            try a.movRegMem(.rdx, .rbp, vslot + 8);
                            try a.movMemReg(.r8, @as(i32, f_idx) * 16, .rax);
                            try a.movMemReg(.r8, @as(i32, f_idx) * 16 + 8, .rdx);
                        }
                    } else {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                        if ((obj.mask & q.nil) != 0) {
                            try a.cmpRegImm32(.rdi, 0);
                            try a.jcc(.e, try e.indexFaultLabel(p, pc, i.a, "nil", info.line));
                        }
                        try a.movRegMem(.rsi, .rbp, plan.reg(i.a) + 8);
                        const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                        try a.movRegMem(.rax, .rbp, vslot);
                        try a.movRegMem(.rdx, .rbp, vslot + 8);
                        try e.emitRowFieldStore(&sh.layout, f_idx);
                    }
                },
                .get_index => {
                    const obj = plan.values[n.b];
                    const key = plan.values[n.c];
                    if (obj.special == .arg) continue;
                    if (obj.obj == .none) {
                        try e.emitScalarIndexFault(p, pc, i.b, plan.reg(i.b), obj, info.line);
                        continue;
                    }
                    if (key.special == .literal) {
                        // Static string-key field read `t["x"]`
                        if (info.sub_prefix.len != 0) {
                            if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                                try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try copy(a, dst, plan.reg(i.b));
                            continue;
                        }
                        const f_idx = info.field_idx orelse {
                            if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                                try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try immediate(a, dst, 0, 0);
                            continue;
                        };
                        if (obj.obj == .record) {
                            if (@popCount(obj.sites) == 1) {
                                const rs = &e.ctx.sites[@ctz(obj.sites)];
                                try copy(a, dst, rs.field_offsets[f_idx]);
                            } else {
                                try a.movRegMem(.r8, .rbp, plan.reg(i.b));
                                try a.movRegMem(.rax, .r8, @as(i32, f_idx) * 16);
                                try a.movRegMem(.rdx, .r8, @as(i32, f_idx) * 16 + 8);
                                try save(a, dst);
                            }
                        } else {
                            try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                            if ((obj.mask & q.nil) != 0) {
                                try a.cmpRegImm32(.rdi, 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try a.movRegMem(.rsi, .rbp, plan.reg(i.b) + 8);
                            const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                            try e.emitRowFieldLoad(&sh.layout, f_idx);
                            try save(a, dst);
                        }
                        continue;
                    }
                    if (obj.obj == .record_array) {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                        const oob = try a.label();
                        const done = try a.label();
                        try e.emitDecodeIndex(plan.reg(i.c), key, info.in_bounds, false, info.line, oob);
                        try a.movMemReg(.rbp, dst, .rdi);
                        try a.movMemReg(.rbp, dst + 8, .rsi);
                        if (!info.in_bounds or key.mask != q.int) {
                            try a.jmp(done);
                            a.bind(oob);
                            try immediate(a, dst, 0, 0);
                            a.bind(done);
                        }
                        continue;
                    }
                    if (obj.obj == .prim_array) {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                        const s_idx: u8 = @intCast(@ctz(obj.sites));
                        try e.emitPrimArrayRead(s_idx, plan.reg(i.c), key, info.in_bounds, dst, info.line);
                        continue;
                    }
                    unreachable;
                },
                .set_index => {
                    const obj = plan.values[n.a];
                    const key = plan.values[n.b];
                    if (obj.obj == .none) {
                        try e.emitScalarIndexFault(p, pc, i.a, plan.reg(i.a), obj, info.line);
                        continue;
                    }
                    if (key.special == .literal) {
                        if (info.attach_child_site != null) continue;
                        const f_idx = info.field_idx orelse continue;
                        const vslot = plan.reg(i.c);
                        if (obj.obj == .record) {
                            if (@popCount(obj.sites) == 1) {
                                const rs = &e.ctx.sites[@ctz(obj.sites)];
                                try copy(a, rs.field_offsets[f_idx], vslot);
                            } else {
                                try a.movRegMem(.r8, .rbp, plan.reg(i.a));
                                try a.movRegMem(.rax, .rbp, vslot);
                                try a.movRegMem(.rdx, .rbp, vslot + 8);
                                try a.movMemReg(.r8, @as(i32, f_idx) * 16, .rax);
                                try a.movMemReg(.r8, @as(i32, f_idx) * 16 + 8, .rdx);
                            }
                        } else {
                            try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                            if ((obj.mask & q.nil) != 0) {
                                try a.cmpRegImm32(.rdi, 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.a, "nil", info.line));
                            }
                            try a.movRegMem(.rsi, .rbp, plan.reg(i.a) + 8);
                            const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                            try a.movRegMem(.rax, .rbp, vslot);
                            try a.movRegMem(.rdx, .rbp, vslot + 8);
                            try e.emitRowFieldStore(&sh.layout, f_idx);
                        }
                        continue;
                    }
                    if (obj.obj == .record_array) {
                        const a_idx: u8 = @intCast(@ctz(obj.sites));
                        const as = &e.ctx.sites[a_idx];
                        const sh = &e.ctx.shapes[e.ctx.findShape(as.shape)];
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                        const bad = try a.label();
                        try e.emitDecodeIndex(plan.reg(i.b), key, info.in_bounds, true, info.line, bad);
                        if (!info.in_bounds) {
                            try a.cmpRegImm32(.rsi, 0);
                            try a.jcc(.l, bad);
                            if (sh.layout.total_stride > 0) {
                                try a.push(.rdi);
                                try a.push(.rsi);
                                try a.addRegImm32(.rsi, 1);
                                try a.movRegImm32(.rdx, sh.layout.total_stride);
                                try rt.call(a, e.mem.grow);
                                try a.pop(.rsi);
                                try a.pop(.rdi);
                                try a.cmpRegImm32(.rax, 0);
                                try a.jcc(.ne, e.errors[4]);
                            }
                            const len_ok = try a.label();
                            try a.movRegReg(.rax, .rsi);
                            try a.addRegImm32(.rax, 1);
                            try a.cmpRegMem(.rax, .rdi, alloc.length);
                            try a.jcc(.be, len_ok);
                            try a.movMemReg(.rdi, alloc.length, .rax);
                            a.bind(len_ok);
                        } else if (as.fill_reads_self) {
                            const len_ok = try a.label();
                            try a.movRegReg(.rax, .rsi);
                            try a.addRegImm32(.rax, 1);
                            try a.cmpRegMem(.rax, .rdi, alloc.length);
                            try a.jcc(.be, len_ok);
                            try a.movMemReg(.rdi, alloc.length, .rax);
                            a.bind(len_ok);
                        }
                        if (info.store_record_site) |r_idx| {
                            try e.emitStoreRecordToRow(sh, r_idx);
                        } else {
                            try e.emitStoreMergedRecordToRow(sh, plan.reg(i.c));
                        }
                        if (!info.in_bounds or key.mask != q.int) {
                            const done = try a.label();
                            try a.jmp(done);
                            a.bind(bad);
                            try a.movRegImm32(.r11, info.line);
                            try a.jmp(e.errors[4]);
                            a.bind(done);
                        }
                        continue;
                    }
                    if (obj.obj == .prim_array) {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                        const s_idx: u8 = @intCast(@ctz(obj.sites));
                        try e.emitPrimArrayWrite(s_idx, plan.reg(i.b), key, plan.reg(i.c), info.in_bounds, info.line);
                        continue;
                    }
                    unreachable;
                },
                .get_index2 => {
                    // a = b[c][aux]
                    if (info.step1_is_array) {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                        const oob_fault = try e.indexFaultLabel(p, pc, null, "nil", info.line);
                        try e.emitDecodeIndex(plan.reg(i.c), plan.values[n.c], info.step1_in_bounds, false, info.line, oob_fault);
                        if (info.sub_prefix.len != 0) {
                            try a.movMemReg(.rbp, dst, .rdi);
                            try a.movMemReg(.rbp, dst + 8, .rsi);
                        } else if (info.field_idx) |f_idx| {
                            const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(info.step1_sites)].shape)];
                            try e.emitRowFieldLoad(&sh.layout, f_idx);
                            try save(a, dst);
                        } else {
                            try immediate(a, dst, 0, 0);
                        }
                    } else {
                        // rec.pos.x or row.pos.x
                        const obj = plan.values[n.b];
                        if (obj.obj == .none) {
                            try e.emitScalarIndexFault(p, pc, i.b, plan.reg(i.b), obj, info.line);
                            continue;
                        }
                        if (info.sub_prefix.len != 0) {
                            if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                                try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try copy(a, dst, plan.reg(i.b));
                            continue;
                        }
                        const f_idx = info.field_idx orelse {
                            if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                                try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try immediate(a, dst, 0, 0);
                            continue;
                        };
                        if (obj.obj == .record) {
                            if (@popCount(obj.sites) == 1) {
                                const rs = &e.ctx.sites[@ctz(obj.sites)];
                                try copy(a, dst, rs.field_offsets[f_idx]);
                            } else {
                                try a.movRegMem(.r8, .rbp, plan.reg(i.b));
                                try a.movRegMem(.rax, .r8, @as(i32, f_idx) * 16);
                                try a.movRegMem(.rdx, .r8, @as(i32, f_idx) * 16 + 8);
                                try save(a, dst);
                            }
                        } else {
                            try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
                            if ((obj.mask & q.nil) != 0) {
                                try a.cmpRegImm32(.rdi, 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.b, "nil", info.line));
                            }
                            try a.movRegMem(.rsi, .rbp, plan.reg(i.b) + 8);
                            const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                            try e.emitRowFieldLoad(&sh.layout, f_idx);
                            try save(a, dst);
                        }
                    }
                },
                .set_index2 => {
                    // a[b][c] = aux
                    const vslot = plan.reg(@intCast(i.aux));
                    if (info.step1_is_array) {
                        try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                        const oob_fault = try e.indexFaultLabel(p, pc, null, "nil", info.line);
                        try e.emitDecodeIndex(plan.reg(i.b), plan.values[n.b], info.step1_in_bounds, false, info.line, oob_fault);
                        const f_idx = info.field_idx orelse continue;
                        const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(info.step1_sites)].shape)];
                        try a.movRegMem(.rax, .rbp, vslot);
                        try a.movRegMem(.rdx, .rbp, vslot + 8);
                        try e.emitRowFieldStore(&sh.layout, f_idx);
                    } else {
                        const obj = plan.values[n.a];
                        if (obj.obj == .none) {
                            try e.emitScalarIndexFault(p, pc, i.a, plan.reg(i.a), obj, info.line);
                            continue;
                        }
                        if (info.attach_child_site != null) continue;
                        const f_idx = info.field_idx orelse continue;
                        if (obj.obj == .record) {
                            if (@popCount(obj.sites) == 1) {
                                const rs = &e.ctx.sites[@ctz(obj.sites)];
                                try copy(a, rs.field_offsets[f_idx], vslot);
                            } else {
                                try a.movRegMem(.r8, .rbp, plan.reg(i.a));
                                try a.movRegMem(.rax, .rbp, vslot);
                                try a.movRegMem(.rdx, .rbp, vslot + 8);
                                try a.movMemReg(.r8, @as(i32, f_idx) * 16, .rax);
                                try a.movMemReg(.r8, @as(i32, f_idx) * 16 + 8, .rdx);
                            }
                        } else {
                            try a.movRegMem(.rdi, .rbp, plan.reg(i.a));
                            if ((obj.mask & q.nil) != 0) {
                                try a.cmpRegImm32(.rdi, 0);
                                try a.jcc(.e, try e.indexFaultLabel(p, pc, i.a, "nil", info.line));
                            }
                            try a.movRegMem(.rsi, .rbp, plan.reg(i.a) + 8);
                            const sh = &e.ctx.shapes[e.ctx.findShape(e.ctx.sites[@ctz(obj.sites)].shape)];
                            try a.movRegMem(.rax, .rbp, vslot);
                            try a.movRegMem(.rdx, .rbp, vslot + 8);
                            try e.emitRowFieldStore(&sh.layout, f_idx);
                        }
                    }
                },
                .len => {
                    const obj = plan.values[n.b];
                    if (obj.obj == .record_array or obj.obj == .prim_array) {
                        try a.movRegMem(.rax, .rbp, plan.reg(i.b));
                        try a.movRegMem(.rax, .rax, alloc.length);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 1);
                    } else if (obj.obj == .record or obj.obj == .row_ref) {
                        if (obj.obj == .row_ref and (obj.mask & q.nil) != 0) {
                            try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                            try a.jcc(.e, try e.faults.add(a, "attempt to get length of a nil value at ", info.line));
                        }
                        try immediate(a, dst, 0, 1);
                    } else {
                        const nil_f = try e.faults.add(a, "attempt to get length of a nil value at ", info.line);
                        const num_f = try e.faults.add(a, "attempt to get length of a number value at ", info.line);
                        const bool_f = try e.faults.add(a, "attempt to get length of a boolean value at ", info.line);
                        try a.movRegMem(.rax, .rbp, plan.reg(i.b) + 8);
                        try a.cmpRegImm32(.rax, 0);
                        try a.jcc(.e, nil_f);
                        try a.cmpRegImm32(.rax, 3);
                        try a.jcc(.e, bool_f);
                        try a.jmp(num_f);
                    }
                },
                .not => {
                    const bf = plan.values[n.b];
                    if (bf.obj == .record or bf.obj == .record_array or bf.obj == .prim_array) {
                        try immediate(a, dst, 0, 3);
                    } else if (bf.obj == .row_ref) {
                        if ((bf.mask & q.nil) != 0) {
                            try a.cmpQwordMemImm8(.rbp, plan.reg(i.b), 0);
                            try a.setcc(.e, .rax);
                            try a.movzxRegReg8(.rax, .rax);
                            try a.movMemReg(.rbp, dst, .rax);
                            try a.movMemImm32(.rbp, dst + 8, 3);
                        } else {
                            try immediate(a, dst, 0, 3);
                        }
                    } else {
                        try cmp.truth(a, plan.reg(i.b), (bf.mask & q.boolean) == 0);
                        try a.setcc(.e, .rax);
                        try a.movzxRegReg8(.rax, .rax);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 3);
                    }
                },
                .neg => {
                    const bf = plan.values[n.b];
                    const src = plan.reg(i.b);
                    if (bf.mask == q.int) {
                        try a.movRegMem(.rax, .rbp, src);
                        try a.negReg(.rax);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 1);
                    } else if (bf.mask == q.float) {
                        try a.movRegMem(.rax, .rbp, src);
                        try a.movRegImm64(.rcx, @bitCast(@as(u64, 0x8000000000000000)));
                        try a.xorRegReg(.rax, .rcx);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 2);
                    } else {
                        try a.movRegMem(.rsi, .rbp, src);
                        try a.movRegMem(.rdx, .rbp, src + 8);
                        if ((bf.mask & q.boolean) != 0) {
                            try a.cmpRegImm32(.rdx, 3);
                            try a.jcc(.e, try e.faults.add(a, "attempt to perform arithmetic on a boolean value at ", info.line));
                        }
                        try a.movRegImm32(.r11, info.line);
                        try e.bodies.call(a, .{ .code = .neg, .left = .{ .kind = .dynamic }, .right = .{ .kind = .dynamic }, .line = info.line });
                        try save(a, dst);
                    }
                },
                .bnot => {
                    const bf = plan.values[n.b];
                    const src = plan.reg(i.b);
                    if (bf.mask == q.int) {
                        try a.movRegMem(.rax, .rbp, src);
                        try a.notReg(.rax);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 1);
                    } else {
                        const is_int = try a.label();
                        const done = try a.label();
                        try a.movRegMem(.rax, .rbp, src);
                        try a.movRegMem(.rdx, .rbp, src + 8);
                        try a.cmpRegImm32(.rdx, 1);
                        try a.jcc(.e, is_int);
                        try a.cmpRegImm32(.rdx, 0);
                        try a.jcc(.e, try e.faults.add(a, "attempt to perform bitwise operation on a nil value at ", info.line));
                        try a.cmpRegImm32(.rdx, 3);
                        try a.jcc(.e, try e.faults.add(a, "attempt to perform bitwise operation on a boolean value at ", info.line));
                        try a.movqXmmReg(x.xmm0, .rax);
                        try a.cvttsd2siRegReg(.rax, x.xmm0);
                        try a.cvtsi2sdRegReg(x.xmm1, .rax);
                        try a.ucomisdRegReg(x.xmm0, x.xmm1);
                        const bad_rep = try e.faults.add(a, "number has no integer representation at ", info.line);
                        try a.jcc(.p, bad_rep);
                        try a.jcc(.ne, bad_rep);
                        a.bind(is_int);
                        try a.notReg(.rax);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 1);
                        a.bind(done);
                    }
                },
                .call => try e.emitCall(plan, pc),
                .ret => {
                    if (ret_dst) |rd| {
                        for (0..plan.wanted) |k| {
                            const out_slot = rd + 16 * @as(i32, @intCast(k));
                            if (k < n.tail.len) {
                                try copy(a, out_slot, plan.reg(i.a + @as(u16, @intCast(k))));
                            } else {
                                try immediate(a, out_slot, 0, 0);
                            }
                        }
                    }
                    try a.jmp(ret_target);
                },
                .halt => try a.jmp(ret_target),
                .jmp => try a.jmp(labels[cfg.jumpTarget(i, pc)]),
                .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                    const target = labels[cfg.jumpTarget(i, pc)];
                    const af = plan.values[n.a];
                    const take_true = i.op == .jmp_if_true;
                    if (i.op == .jmp_if_not_nil) {
                        if (af.obj == .record or af.obj == .record_array or af.obj == .prim_array) {
                            try a.jmp(target);
                        } else if (af.obj == .row_ref) {
                            if ((af.mask & q.nil) != 0) {
                                try a.cmpQwordMemImm8(.rbp, dst, 0);
                                try a.jcc(.ne, target);
                            } else {
                                try a.jmp(target);
                            }
                        } else {
                            try a.cmpQwordMemImm8(.rbp, dst + 8, 0);
                            try a.jcc(.ne, target);
                        }
                    } else if (af.obj == .record or af.obj == .record_array or af.obj == .prim_array) {
                        if (take_true) try a.jmp(target);
                    } else if (af.obj == .row_ref) {
                        if ((af.mask & q.nil) != 0) {
                            try a.cmpQwordMemImm8(.rbp, dst, 0);
                            try a.jcc(if (take_true) .ne else .e, target);
                        } else if (take_true) {
                            try a.jmp(target);
                        }
                    } else if (af.mask == q.boolean) {
                        try a.cmpQwordMemImm8(.rbp, dst, 0);
                        try a.jcc(if (take_true) .ne else .e, target);
                    } else {
                        try cmp.truth(a, dst, (af.mask & q.boolean) == 0);
                        try a.jcc(if (take_true) .ne else .e, target);
                    }
                },

                .for_prep, .for_loop => {
                    const prep = i.op == .for_prep;
                    const h: u32 = if (prep) pc else @intCast(@as(i64, pc) + i.aux);
                    const head = g.nodes[h];
                    const exit = labels[if (prep) cfg.jumpTarget(i, pc) + 1 else pc + 1];
                    const all_int = plan.values[head.a].mask == q.int and plan.values[head.b].mask == q.int and plan.values[head.c].mask == q.int;
                    const fast_unit = all_int and plan.values[head.c].exact == 1;
                    if (prep) {
                        if (!all_int) {
                            try a.movRegImm32(.r11, info.line);
                            try alloc.address(a, .rdi, dst);
                            try rt.call(a, e.classify);
                            try a.cmpRegImm32(.rax, 0);
                            try a.jcc(.e, exit);
                        } else {
                            try a.movRegMem(.rax, .rbp, dst + 32);
                            try a.cmpRegImm32(.rax, 0);
                            try a.jcc(.e, e.errors[3]);
                            try a.xorRegReg(.rdx, .rdx);
                            try a.cmpRegImm32(.rax, 0);
                            try a.setcc(.g, .rdx);
                            try a.movMemReg(.rbp, dst + 40, .rdx);
                        }
                    }

                    if (fast_unit) {
                        if (prep) {
                            try a.movRegMem(.rax, .rbp, dst);
                            try a.cmpRegMem(.rax, .rbp, dst + 16);
                            try a.jcc(.g, exit);
                            // Reserve any pre-sized arrays filled by this loop!
                            try e.emitFillReserves(plan, pc, dst, info.line);
                            try a.movMemReg(.rbp, dst + 48, .rax);
                            try a.movMemImm32(.rbp, dst + 56, 1);
                        } else {
                            try a.movRegMem(.rax, .rbp, dst);
                            try a.addRegImm32(.rax, 1);
                            try a.jcc(.o, exit);
                            try a.cmpRegMem(.rax, .rbp, dst + 16);
                            try a.jcc(.g, exit);
                            try a.movMemReg(.rbp, dst, .rax);
                            try a.movMemReg(.rbp, dst + 48, .rax);
                            try a.jmp(labels[h + 1]);
                        }
                    } else {
                        try num.testIndex(a, dst, plan.values[head.out].mask, plan.values[head.c].exact, !prep, exit);
                        if (prep and info.fill_sites != 0) {
                            try e.emitFillReserves(plan, pc, dst, info.line);
                        }
                        if (!prep) try a.jmp(labels[h + 1]);
                    }
                },
                else => {
                    if (bc.cmpBranchOf(i.op) != null) {
                        try e.emitCompare(plan, pc);
                        try a.cmpRegImm32(.rax, 0);
                        try a.jcc(if ((i.a & bc.cmp_on_true) != 0) .ne else .e, labels[cfg.jumpTarget(i, pc)]);
                    } else if (bc.eqFormOf(i.op) != null or i.op == .lt or i.op == .gt or i.op == .le or i.op == .ge) {
                        try e.emitCompare(plan, pc);
                        try a.movMemReg(.rbp, dst, .rax);
                        try a.movMemImm32(.rbp, dst + 8, 3);
                    } else if (bc.arithFormOf(i.op) != null) {
                        try arith.emitBinary(a, &e.bodies, plan, pc);
                    } else {
                        unreachable;
                    }
                },
            }
        }
        a.bind(labels[p.code.len]);
    }

    fn emitFillReserves(e: *Emitter, plan: *Plan, prep_pc: u32, for_base: i32, line: u32) !void {
        const a = e.a;
        var bits = plan.info[prep_pc].fill_sites;
        if (bits == 0) return;
        // Preserve rax (loop init value) across reserve calls!
        try a.push(.rax);
        while (bits != 0) : (bits &= bits - 1) {
            const s_idx: u8 = @intCast(@ctz(bits));
            const s = &e.ctx.sites[s_idx];
            try alloc.address(a, .rdi, s.offset);
            try a.movRegMem(.rsi, .rbp, for_base + 16); // limit (>= 1 because prep checked init <= limit!)
            if (s.kind == .record_array) {
                const sh = &e.ctx.shapes[e.ctx.findShape(s.shape)];
                try a.movRegImm32(.rdx, sh.layout.ctrl_stride);
                try a.movRegImm32(.rcx, sh.layout.cold_stride);
                try a.movRegImm32(.r8, sh.layout.hot_stride);
            } else {
                try a.xorRegReg(.rdx, .rdx);
                try a.xorRegReg(.rcx, .rcx);
                try a.movRegImm32(.r8, primStride(s.elem_mask));
            }
            if (s.stack_off != 0) {
                try alloc.address(a, .r9, s.stack_off);
            } else {
                try a.xorRegReg(.r9, .r9);
            }
            try rt.call(a, e.mem.reserve);
            const ok = try a.label();
            try a.cmpRegImm32(.rax, 0);
            try a.jcc(.e, ok);
            try a.movRegImm32(.r11, line);
            try a.jmp(e.errors[4]);
            a.bind(ok);
            // If fill loop does not read `#arr` or `arr[k]`, publish final length upfront!
            if (!s.fill_reads_self) {
                try alloc.address(a, .rdi, s.offset);
                try a.movRegMem(.rcx, .rbp, for_base + 16);
                try a.movMemReg(.rdi, alloc.length, .rcx);
            }
        }
        try a.pop(.rax);
    }
};

fn emitDiagnostics(e: *Emitter) !void {
    const a = e.a;
    const where = try a.label();
    const newline = try a.label();
    for (e.errors, num.messages, 0..) |label, msg, j| {
        if (j >= 8 and !e.key_errors) continue;
        const text = try e.literal(msg);
        a.bind(label);
        try a.push(.r11);
        try rt.call(a, e.print.flush);
        try cli.span(a, e.l.error_path, cli.prefix.len);
        try rt.call(a, e.l.write);
        try cli.span(a, text, msg.len);
        try rt.call(a, e.l.write);
        try a.jmp(where);
    }
    try e.faults.emit(a, e.l, e.print, e.path.len, where);
    a.bind(where);
    try cli.span(a, e.l.path, e.path.len + 1);
    try rt.call(a, e.l.write);
    try a.pop(.rdi);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, e.print.unsigned);
    try a.movRegReg(.rdx, .rsi);
    try a.subRegReg(.rdx, .rbp);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, e.l.write);
    try cli.span(a, newline, 1);
    try rt.call(a, e.l.write);
    try a.movRegImm32(.rdi, 1);
    try a.jmp(e.print.exit);
    a.bind(newline);
    try rt.raw(a, "\n");
}

pub fn program(a: *A, ctx: *q.Context, plan: *Plan, path: []const u8, options: *Options) !void {
    try a.code.ensureTotalCapacityPrecise(a.gpa, 12288 + 64 * ctx.ops);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 512 + 3 * ctx.ops);
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 512 + 2 * ctx.ops);

    var e = Emitter{
        .a = a,
        .ctx = ctx,
        .path = path,
        .print = try rt.Labels.init(a),
        .l = try cli.Labels.init(a),
        .mem = try alloc.Labels.init(a),
        .errors = undefined,
        .classify = try a.label(),
        .compare = try a.label(),
        .show = try a.label(),
        .finish = try a.label(),
        .faults = fault.FaultTable.init(ctx.mem),
    };
    for (&e.errors) |*lbl| lbl.* = try a.label();

    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);
    try a.subRegImm32(.rsp, ctx.frame + 16);

    // Clear all ArrayDescs upfront so every exit safely releases only allocated sites.
    for (ctx.sites[0..ctx.site_count]) |s| {
        if (s.kind == .record_array or s.kind == .prim_array) {
            e.has_arrays = true;
            try alloc.clear(a, s.offset);
        }
    }

    try e.body(plan, e.finish, null);
    a.bind(e.finish);
    try rt.call(a, e.print.flush);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(e.print.exit);
    try options.map.end(.body, a.code.items.len);

    a.bind(e.classify);
    try num.classify(a, e.errors);
    if (e.compares) {
        a.bind(e.compare);
        try cmp.emit(a);
    }
    if (e.has_arrays) try e.mem.emit(a);
    try e.bodies.emit(a);
    try e.bodies.faults.emit(a, e.l, e.print, path, e.missing);
    try emitDiagnostics(&e);
    if (e.parses) {
        try cli.argv(a, e.l);
        a.bind(e.l.parse);
        try @import("cli_number_parse.zig").emit(a, true);
    }

    const no = try a.label();
    a.bind(e.show);
    try a.cmpRegImm32(.rdx, 3);
    try a.jcc(.ne, e.l.show);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, no);
    try cli.span(a, e.l.yes, 4);
    try a.jmp(e.print.span);
    a.bind(no);
    try cli.span(a, e.l.no, 5);
    try a.jmp(e.print.span);

    try cli.show(a, e.l, e.print, true);
    try rt.renderers(a, e.print, .{ .integer = true, .span = true, .direct_span = true, .floats = 1 });

    // Every exit releases every allocated array mapping cleanly before exiting.
    a.bind(e.print.exit);
    if (e.has_arrays) {
        try a.push(.rdi);
        for (ctx.sites[0..ctx.site_count]) |s| {
            if (s.kind == .record_array or s.kind == .prim_array) {
                try alloc.address(a, .rdi, s.offset);
                try rt.call(a, e.mem.release);
            }
        }
        try a.pop(.rdi);
    }
    var os = e.print;
    os.exit = try a.label();
    try a.jmp(os.exit);
    try rt.linux(a, os);
    try options.map.end(.shared, a.code.items.len);

    a.bind(e.l.nil);
    try rt.raw(a, "nil");
    a.bind(e.l.yes);
    try rt.raw(a, "true");
    a.bind(e.l.no);
    try rt.raw(a, "false");
    a.bind(e.l.error_path);
    try rt.raw(a, cli.prefix);
    a.bind(e.l.path);
    try rt.raw(a, path);
    try rt.raw(a, ":");
    if (e.missing) {
        a.bind(e.l.reason);
        try rt.raw(a, cli.suffix);
    }
    for (e.literals.items) |lit| {
        a.bind(lit.label);
        try rt.raw(a, lit.bytes);
    }
    try options.map.end(.data, a.code.items.len);
}
