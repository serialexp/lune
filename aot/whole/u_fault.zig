//! Stratum 6a: Unified Runtime Faults, Exact VM Diagnostics & Multi-Frame Traceback Unwinder.
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4 + `src/bc_names.zig`).
//! Guarantees on EVERY fault exit:
//!   1. `vzeroupper` before any syscall / legacy SSE code.
//!   2. Flushes any pending buffered stdout (`[r12 + 0..print_cur)`).
//!   3. Formats exact `src/repl.zig:writeFault` stderr output (`mahina: runtime error: ... at <path>:<line>\n`
//!      plus 4-space-indented `stack traceback:` whenever `frames.len > 1`, walking `[rbp + 0]` / `[rbp + 8]`).
//!   4. Calls `rtl.cleanup_all` to deterministically `munmap` arena chunks & dynamic buffers.
//!   5. Exits with status 1 via `sys_exit(1)`.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
const cfg = @import("u_cfg.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const cache = @import("u_cache.zig");

const CheckedAsm = cache.CheckedAsm;
const Reg = cache.Reg;
const Label = cache.Label;
const RtLabels = cache.RtLabels;

pub fn formatOriginMsg(
    mem: std.mem.Allocator,
    proto: *const bc.Proto,
    pc: u32,
    reg: ?u16,
    base_msg: []const u8,
) ![]const u8 {
    if (reg) |r| {
        if (bc_names.originOf(proto, pc, r)) |orig| {
            const kind_str = @tagName(orig.kind);
            return try std.fmt.allocPrint(mem, "{s} ({s} '{s}')", .{ base_msg, kind_str, orig.name });
        }
    }
    return base_msg;
}

const DataSpan = struct {
    label: Label,
    bytes: []const u8,
};

const FaultDataPool = struct {
    mem: std.mem.Allocator,
    items: std.ArrayList(DataSpan) = .empty,

    fn intern(self: *FaultDataPool, a: *CheckedAsm, bytes: []const u8) !DataSpan {
        for (self.items.items) |it| {
            if (std.mem.eql(u8, it.bytes, bytes)) return it;
        }
        const lbl = try a.label();
        const span = DataSpan{ .label = lbl, .bytes = bytes };
        try self.items.append(self.mem, span);
        return span;
    }

    fn emitData(self: *FaultDataPool, a: *CheckedAsm) !void {
        for (self.items.items) |it| {
            try a.bindRawLabel(it.label);
            try a.emitDataBytes(it.bytes);
        }
    }
};

/// Emit a tiny stderr write helper: `write_stderr(rsi=ptr, rdx=len)` (clobbers rax, rdi, rcx, r11).
fn emitWriteStderr(a: *CheckedAsm) !void {
    try a.movRegImm32(.rax, 1); // sys_write
    try a.movRegImm32(.rdi, 2); // fd = stderr
    try a.syscall();
}

/// Emit `write_u64_dec_stderr`: prints unsigned `rdi` in base 10 to stderr using a 32-byte stack buffer.
fn emitWriteU64DecHelper(a: *CheckedAsm, lbl: Label) !void {
    try a.bindRawLabel(lbl);
    try a.push(.rbx);
    try a.push(.rcx);
    try a.push(.rdx);
    try a.push(.rsi);
    try a.push(.r8);
    try a.subRegImm32(.rsp, 32);

    try a.leaRegMem(.rsi, .rsp, 32); // end of buf
    try a.movRegReg(.rax, .rdi);
    try a.movRegImm32(.r8, 10);

    const loop_lbl = try a.label();
    try a.bindRawLabel(loop_lbl);
    try a.xorRegReg(.rdx, .rdx);
    try a.divReg(.r8);
    try a.addRegImm32(.rdx, '0');
    try a.subRegImm32(.rsi, 1);
    try a.movByteMemReg(.rsi, 0, .rdx);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.ne, loop_lbl);

    try a.leaRegMem(.rdx, .rsp, 32);
    try a.subRegReg(.rdx, .rsi); // len = end - rsi
    try emitWriteStderr(a);

    try a.addRegImm32(.rsp, 32);
    try a.pop(.r8);
    try a.pop(.rsi);
    try a.pop(.rdx);
    try a.pop(.rcx);
    try a.pop(.rbx);
    try a.ret();
}

pub fn emitAll(
    mem: std.mem.Allocator,
    a: *CheckedAsm,
    prog: *const cfg.Program,
    pl: *const plan.Plan,
    rtl: *RtLabels,
) !void {
    _ = pl;
    try a.flushAll();

    var pool = FaultDataPool{ .mem = mem };
    const prefix_sp = try pool.intern(a, "mahina: runtime error: ");
    const at_sp = try pool.intern(a, " at ");
    const colon_sp = try pool.intern(a, ":");
    const nl_sp = try pool.intern(a, "\n");
    const tb_hdr_sp = try pool.intern(a, "stack traceback:\n");
    const tb_ind_sp = try pool.intern(a, "    ");
    const tb_main_sp = try pool.intern(a, ": in main chunk\n");
    const tb_fn_pre_sp = try pool.intern(a, ": in function '");
    const tb_fn_suf_sp = try pool.intern(a, "'\n");
    const stack_ovf_sp = try pool.intern(a, "stack overflow");
    const anon_sp = try pool.intern(a, bc.anonymous_name);

    // Pre-intern explicit bytecode `proto.name`s only; anonymous function expressions stay null
    // so VM-exact call-site naming (`funcnamefromcall`) applies at every frame depth!
    const fn_name_spans = try mem.alloc(?DataSpan, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const nm = f.proto.name;
        if (nm.len > 0 and !std.mem.eql(u8, nm, bc.anonymous_name)) {
            fn_name_spans[fid] = try pool.intern(a, nm);
        } else {
            fn_name_spans[fid] = null;
        }
    }

    const write_u64_lbl = try a.label();
    const write_frame_lbl = try a.label();
    const lookup_fn_name_lbl = try a.label();
    const lookup_callee_override_lbl = try a.label();

    // 1. Emit `write_u64_dec_stderr`
    try emitWriteU64DecHelper(a, write_u64_lbl);

    // 2. Emit `lookup_fn_name(rdi = func_id)` -> `rsi = name_ptr (0 if anonymous), rdx = name_len`
    try a.bindRawLabel(lookup_fn_name_lbl);
    for (prog.funcs, 0..) |_, fid| {
        const sp = fn_name_spans[fid] orelse continue;
        const next_f = try a.label();
        try a.cmpRegImm32(.rdi, @intCast(fid));
        try a.jcc(.ne, next_f);
        try a.leaRip(.rsi, sp.label);
        try a.movRegImm32(.rdx, @intCast(sp.bytes.len));
        try a.ret();
        try a.bindRawLabel(next_f);
    }
    try a.xorRegReg(.rsi, .rsi);
    try a.xorRegReg(.rdx, .rdx);
    try a.ret();

    // 2b. Emit `lookup_callee_override(rdi = ret_addr)` -> `rdx = name_ptr (0 if none), rcx = name_len`
    // Preserves `r8`, `r14`, `r15`, `rbx`, `rsi`.
    try a.bindRawLabel(lookup_callee_override_lbl);
    for (rtl.call_sites.items) |cs| {
        if (cs.callee_name) |cn| {
            const cn_sp = try pool.intern(a, cn);
            const nxt_ov = try a.label();
            try a.leaRip(.r9, cs.ret_label);
            try a.cmpRegReg(.rdi, .r9);
            try a.jcc(.ne, nxt_ov);
            try a.leaRip(.rdx, cn_sp.label);
            try a.movRegImm32(.rcx, @intCast(cn_sp.bytes.len));
            try a.ret();
            try a.bindRawLabel(nxt_ov);
        }
    }
    try a.xorRegReg(.rdx, .rdx);
    try a.xorRegReg(.rcx, .rcx);
    try a.ret();

    // 3. Emit `write_frame(rdi = line, rsi = func_id, rdx = override_name_ptr, rcx = override_name_len)`
    // Prints: `    <path>:<line>: in main chunk\n` (if func_id == 0)
    //     or: `    <path>:<line>: in function '<name>'\n`
    try a.bindRawLabel(write_frame_lbl);
    try a.push(.rbx);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.movRegReg(.rbx, .rdi); // line
    try a.movRegReg(.r13, .rsi); // func_id
    try a.movRegReg(.r14, .rdx); // override ptr
    try a.movRegReg(.r15, .rcx); // override len

    // "    "
    try a.leaRip(.rsi, tb_ind_sp.label);
    try a.movRegImm32(.rdx, @intCast(tb_ind_sp.bytes.len));
    try emitWriteStderr(a);
    // "<path>"
    try a.leaRip(.rsi, rtl.path_label);
    try a.movRegImm32(.rdx, @intCast(prog.path.len));
    try emitWriteStderr(a);
    // ":"
    try a.leaRip(.rsi, colon_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);
    // "<line>"
    try a.movRegReg(.rdi, .rbx);
    try a.callLabel(write_u64_lbl);

    const is_fn_lbl = try a.label();
    const frame_done_lbl = try a.label();
    try a.testRegReg(.r13, .r13);
    try a.jcc(.ne, is_fn_lbl);
    // ": in main chunk\n"
    try a.leaRip(.rsi, tb_main_sp.label);
    try a.movRegImm32(.rdx, @intCast(tb_main_sp.bytes.len));
    try emitWriteStderr(a);
    try a.jmp(frame_done_lbl);

    try a.bindRawLabel(is_fn_lbl);
    // ": in function '"
    try a.leaRip(.rsi, tb_fn_pre_sp.label);
    try a.movRegImm32(.rdx, @intCast(tb_fn_pre_sp.bytes.len));
    try emitWriteStderr(a);

    // VM rule (`proto.name orelse call_site_callee_name orelse "anonymous"`):
    // Explicit `fn_name` wins; anonymous falls back to caller call-site override, then "anonymous".
    const use_override = try a.label();
    const use_anon = try a.label();
    const print_name = try a.label();
    try a.movRegReg(.rdi, .r13);
    try a.callLabel(lookup_fn_name_lbl);
    try a.testRegReg(.rsi, .rsi);
    try a.jcc(.ne, print_name);
    try a.testRegReg(.r14, .r14);
    try a.jcc(.e, use_anon);
    try a.bindRawLabel(use_override);
    try a.movRegReg(.rsi, .r14);
    try a.movRegReg(.rdx, .r15);
    try a.jmp(print_name);
    try a.bindRawLabel(use_anon);
    try a.leaRip(.rsi, anon_sp.label);
    try a.movRegImm32(.rdx, @intCast(anon_sp.bytes.len));

    try a.bindRawLabel(print_name);
    try emitWriteStderr(a);
    // "'\n"
    try a.leaRip(.rsi, tb_fn_suf_sp.label);
    try a.movRegImm32(.rdx, @intCast(tb_fn_suf_sp.bytes.len));
    try emitWriteStderr(a);

    try a.bindRawLabel(frame_done_lbl);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.rbx);
    try a.ret();

    // 4. Emit `fault_stack_overflow`
    // Caller pushed overflowing rbp before checking limits; unwind one frame to the caller!
    try a.bindRawLabel(rtl.fault_stack_overflow);
    try a.movRegMem(.rbp, .rbp, layout.FrameHdr.PREV_RBP);
    try a.leaRip(.rdi, stack_ovf_sp.label);
    try a.movRegImm32(.rsi, @intCast(stack_ovf_sp.bytes.len));
    try a.movRegMem(.rdx, .r12, layout.Ctx.FAULT_LINE);
    try a.movRegMem32(.rcx, .rbp, layout.FrameHdr.FUNC_AND_LINE); // low u32 = func_id
    try a.jmp(rtl.fault_common);

    // 5. Emit all static `FaultStub`s, `DynTypeFaultStub`s, `BadArgFaultStub`s, and `CmpFaultStub`s
    for (rtl.fault_stubs.items) |stub| {
        const sp = try pool.intern(a, stub.msg);
        try a.bindRawLabel(stub.label);
        for (stub.inline_ret.labels[0..stub.inline_ret.len]) |irl| {
            try a.leaRip(.rax, irl);
            try a.push(.rax);
            try a.push(.rbp);
            try a.movRegReg(.rbp, .rsp);
        }
        try a.leaRip(.rdi, sp.label);
        try a.movRegImm32(.rsi, @intCast(sp.bytes.len));
        try a.movRegImm32(.rdx, stub.line);
        try a.movRegImm32(.rcx, stub.func_id);
        try a.jmp(rtl.fault_common);
    }

    for (rtl.dyn_type_fault_stubs.items) |stub| {
        const pre = try pool.intern(a, stub.prefix);
        const suf = try pool.intern(a, stub.suffix);
        try a.bindRawLabel(stub.label);
        for (stub.inline_ret.labels[0..stub.inline_ret.len]) |irl| {
            try a.leaRip(.rax, irl);
            try a.push(.rax);
            try a.push(.rbp);
            try a.movRegReg(.rbp, .rsp);
        }
        // Entry: rdx = bad ValTag
        try a.leaRip(.rdi, pre.label);
        try a.movRegImm32(.rsi, @intCast(pre.bytes.len));
        try a.movRegImm32(.rcx, stub.line);
        try a.movRegImm32(.r8, stub.func_id);
        try a.leaRip(.r9, suf.label);
        try a.movRegImm32(.r10, @intCast(suf.bytes.len));
        try a.jmp(rtl.fault_dyn_type);
    }

    for (rtl.bad_arg_fault_stubs.items) |stub| {
        const fn_sp = try pool.intern(a, stub.fn_name);
        const exp_sp = try pool.intern(a, stub.expected);
        try a.bindRawLabel(stub.label);
        for (stub.inline_ret.labels[0..stub.inline_ret.len]) |irl| {
            try a.leaRip(.rax, irl);
            try a.push(.rax);
            try a.push(.rbp);
            try a.movRegReg(.rbp, .rsp);
        }
        // Entry: rdi = 1-based arg_num, rsi = bad ValTag (or 255 for "no value")
        try a.leaRip(.rdx, fn_sp.label);
        try a.movRegImm32(.rcx, @intCast(fn_sp.bytes.len));
        const line_flags: i64 = @intCast(@as(u64, stub.line) | (if (stub.is_method) (@as(u64, 1) << 32) else 0));
        try a.movRegImm64(.r8, line_flags);
        try a.movRegImm32(.r9, stub.func_id);
        try a.leaRip(.r10, exp_sp.label);
        try a.movRegImm32(.r11, @intCast(exp_sp.bytes.len));
        try a.jmp(rtl.fault_bad_arg);
    }

    const tn_nil = try pool.intern(a, "nil");
    const tn_num = try pool.intern(a, "number");
    const tn_bool = try pool.intern(a, "boolean");
    const tn_str = try pool.intern(a, "string");
    const tn_tbl = try pool.intern(a, "table");
    const tn_fn = try pool.intern(a, "function");

    // 5c. Emit per-site compare fault stubs (`rdi = lhs_tag, rsi = rhs_tag`)
    for (rtl.cmp_fault_stubs.items) |stub| {
        try a.bindRawLabel(stub.label);
        for (stub.inline_ret.labels[0..stub.inline_ret.len]) |irl| {
            try a.leaRip(.rax, irl);
            try a.push(.rax);
            try a.push(.rbp);
            try a.movRegReg(.rbp, .rsp);
        }
        try a.movRegImm32(.rdx, stub.line);
        try a.movRegImm32(.rcx, stub.func_id);
        try a.jmp(rtl.fault_bad_cmp);
    }

    // 5d. Emit `fault_bad_cmp(rdi = lhs_tag, rsi = rhs_tag, rdx = line, rcx = func_id)`
    {
        const cmp_pfx = try pool.intern(a, "attempt to compare ");
        const cmp_two = try pool.intern(a, "two ");
        const cmp_vals = try pool.intern(a, " values");
        const cmp_with = try pool.intern(a, " with ");
        const tag_cases = [_]struct { t: u8, sp: DataSpan }{
            .{ .t = @backingInt(cfg.ValTag.nil), .sp = tn_nil },
            .{ .t = @backingInt(cfg.ValTag.int), .sp = tn_num },
            .{ .t = @backingInt(cfg.ValTag.float), .sp = tn_num },
            .{ .t = @backingInt(cfg.ValTag.boolean), .sp = tn_bool },
            .{ .t = @backingInt(cfg.ValTag.string), .sp = tn_str },
            .{ .t = @backingInt(cfg.ValTag.table), .sp = tn_tbl },
            .{ .t = @backingInt(cfg.ValTag.closure), .sp = tn_fn },
            .{ .t = @backingInt(cfg.ValTag.builtin), .sp = tn_fn },
        };
        try a.bindRawLabel(rtl.fault_bad_cmp);
        try a.vzeroupper();
        const c1_nf = try a.label();
        try a.cmpRegImm32(.rdi, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, c1_nf);
        try a.movRegImm32(.rdi, @backingInt(cfg.ValTag.int));
        try a.bindRawLabel(c1_nf);
        const c1_nb = try a.label();
        try a.cmpRegImm32(.rdi, @backingInt(cfg.ValTag.builtin));
        try a.jcc(.ne, c1_nb);
        try a.movRegImm32(.rdi, @backingInt(cfg.ValTag.closure));
        try a.bindRawLabel(c1_nb);

        const c2_nf = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, c2_nf);
        try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.int));
        try a.bindRawLabel(c2_nf);
        const c2_nb = try a.label();
        try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.builtin));
        try a.jcc(.ne, c2_nb);
        try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.closure));
        try a.bindRawLabel(c2_nb);

        try a.subRegImm32(.rsp, 160);
        try a.movMemReg(.rsp, 128, .rdi);
        try a.movMemReg(.rsp, 136, .rsi);
        try a.movMemReg(.rsp, 144, .rdx);
        try a.movMemReg(.rsp, 152, .rcx);

        try a.leaRegMem(.rdi, .rsp, 0);
        try a.leaRip(.rsi, cmp_pfx.label);
        try a.movRegImm32(.rcx, @intCast(cmp_pfx.bytes.len));
        try a.repMovsb();

        const c_diff = try a.label();
        const c_done = try a.label();
        try a.movRegMem(.rax, .rsp, 128);
        try a.cmpRegMem(.rax, .rsp, 136);
        try a.jcc(.ne, c_diff);

        try a.leaRip(.rsi, cmp_two.label);
        try a.movRegImm32(.rcx, @intCast(cmp_two.bytes.len));
        try a.repMovsb();
        const t_same_dn = try a.label();
        for (tag_cases) |tc| {
            const nxt = try a.label();
            try a.cmpRegImm32(.rax, tc.t);
            try a.jcc(.ne, nxt);
            try a.leaRip(.rsi, tc.sp.label);
            try a.movRegImm32(.rcx, @intCast(tc.sp.bytes.len));
            try a.jmp(t_same_dn);
            try a.bindRawLabel(nxt);
        }
        try a.leaRip(.rsi, tn_nil.label);
        try a.movRegImm32(.rcx, 3);
        try a.bindRawLabel(t_same_dn);
        try a.repMovsb();
        try a.leaRip(.rsi, cmp_vals.label);
        try a.movRegImm32(.rcx, @intCast(cmp_vals.bytes.len));
        try a.repMovsb();
        try a.jmp(c_done);

        try a.bindRawLabel(c_diff);
        const t1_dn = try a.label();
        for (tag_cases) |tc| {
            const nxt = try a.label();
            try a.cmpRegImm32(.rax, tc.t);
            try a.jcc(.ne, nxt);
            try a.leaRip(.rsi, tc.sp.label);
            try a.movRegImm32(.rcx, @intCast(tc.sp.bytes.len));
            try a.jmp(t1_dn);
            try a.bindRawLabel(nxt);
        }
        try a.leaRip(.rsi, tn_nil.label);
        try a.movRegImm32(.rcx, 3);
        try a.bindRawLabel(t1_dn);
        try a.repMovsb();
        try a.leaRip(.rsi, cmp_with.label);
        try a.movRegImm32(.rcx, @intCast(cmp_with.bytes.len));
        try a.repMovsb();
        try a.movRegMem(.rax, .rsp, 136);
        const t2_dn = try a.label();
        for (tag_cases) |tc| {
            const nxt = try a.label();
            try a.cmpRegImm32(.rax, tc.t);
            try a.jcc(.ne, nxt);
            try a.leaRip(.rsi, tc.sp.label);
            try a.movRegImm32(.rcx, @intCast(tc.sp.bytes.len));
            try a.jmp(t2_dn);
            try a.bindRawLabel(nxt);
        }
        try a.leaRip(.rsi, tn_nil.label);
        try a.movRegImm32(.rcx, 3);
        try a.bindRawLabel(t2_dn);
        try a.repMovsb();

        try a.bindRawLabel(c_done);
        try a.movRegReg(.rsi, .rdi);
        try a.subRegReg(.rsi, .rsp);
        try a.leaRegMem(.rdi, .rsp, 0);
        try a.movRegMem(.rdx, .rsp, 144);
        try a.movRegMem(.rcx, .rsp, 152);
        try a.jmp(rtl.fault_common);
    }

    // 6. Emit `fault_dyn_type`:
    // Entry: rdi = prefix_ptr, rsi = prefix_len, rdx = bad_tag (ValTag), rcx = line, r8 = func_id, r9 = suffix_ptr (or 0), r10 = suffix_len
    // Formats `<prefix><type_name><suffix>` into a 256B stack buffer and jumps to `fault_common`!
    try a.bindRawLabel(rtl.fault_dyn_type);
    try a.vzeroupper();
    // Save args on stack, build message in `[rsp .. rsp + 256)`
    try a.subRegImm32(.rsp, 304);
    try a.movMemReg(.rsp, 256, .rdi); // prefix ptr
    try a.movMemReg(.rsp, 264, .rsi); // prefix len
    try a.movMemReg(.rsp, 272, .rdx); // tag
    try a.movMemReg(.rsp, 280, .rcx); // line
    try a.movMemReg(.rsp, 288, .r8); // func_id
    try a.movMemReg(.rsp, 296, .r9); // suffix ptr (r10 = suffix len in r11)
    try a.movRegReg(.r11, .r10);

    // Copy prefix
    try a.leaRegMem(.rdi, .rsp, 0);
    try a.movRegMem(.rsi, .rsp, 256);
    try a.movRegMem(.rcx, .rsp, 264);
    try a.repMovsb();

    // Pick type name from tag
    try a.movRegMem(.rax, .rsp, 272);
    const t_done = try a.label();
    const tag_cases = [_]struct { t: u8, sp: DataSpan }{
        .{ .t = @backingInt(cfg.ValTag.nil), .sp = tn_nil },
        .{ .t = @backingInt(cfg.ValTag.int), .sp = tn_num },
        .{ .t = @backingInt(cfg.ValTag.float), .sp = tn_num },
        .{ .t = @backingInt(cfg.ValTag.boolean), .sp = tn_bool },
        .{ .t = @backingInt(cfg.ValTag.string), .sp = tn_str },
        .{ .t = @backingInt(cfg.ValTag.table), .sp = tn_tbl },
        .{ .t = @backingInt(cfg.ValTag.closure), .sp = tn_fn },
        .{ .t = @backingInt(cfg.ValTag.builtin), .sp = tn_fn },
    };
    for (tag_cases) |tc| {
        const nxt = try a.label();
        try a.cmpRegImm32(.rax, tc.t);
        try a.jcc(.ne, nxt);
        try a.leaRip(.rsi, tc.sp.label);
        try a.movRegImm32(.rcx, @intCast(tc.sp.bytes.len));
        try a.jmp(t_done);
        try a.bindRawLabel(nxt);
    }
    try a.leaRip(.rsi, tn_nil.label);
    try a.movRegImm32(.rcx, 3);
    try a.bindRawLabel(t_done);
    try a.repMovsb();

    // Copy suffix if non-null
    const no_suf = try a.label();
    try a.movRegMem(.rsi, .rsp, 296);
    try a.testRegReg(.rsi, .rsi);
    try a.jcc(.e, no_suf);
    try a.movRegReg(.rcx, .r11);
    try a.repMovsb();
    try a.bindRawLabel(no_suf);

    // Compute total len = rdi - rsp
    try a.movRegReg(.rsi, .rdi);
    try a.subRegReg(.rsi, .rsp);
    try a.leaRegMem(.rdi, .rsp, 0);
    try a.movRegMem(.rdx, .rsp, 280); // line
    try a.movRegMem(.rcx, .rsp, 288); // func_id
    try a.jmp(rtl.fault_common);

    // 6b. Emit `fault_bad_arg`:
    // Self-located format: "mahina: runtime error: <path>:<line>: bad argument #<arg> to '<fn>' (<exp> expected, got <got>)\n"
    // Entry: rdi = arg_num, rsi = bad_tag (or 255="no value"), rdx/rcx = fn_name, r8 = line, r9 = func_id, r10/r11 = expected
    const tn_noval = try pool.intern(a, "no value");
    const ba_mid1 = try pool.intern(a, ": bad argument #");
    const ba_mid2 = try pool.intern(a, " to '");
    const ba_mid3 = try pool.intern(a, "' (");
    const ba_mid4 = try pool.intern(a, " expected, got ");
    const ba_self1 = try pool.intern(a, ": calling '");
    const ba_self2 = try pool.intern(a, "' on bad self (");
    const ba_end = try pool.intern(a, ")\n");
    const tb_start_lbl = try a.label();

    try a.bindRawLabel(rtl.fault_bad_arg);
    try a.vzeroupper();
    try a.movRegReg(.rbx, .rbp); // faulting rbp
    try a.movRegReg32(.r15, .r8); // line (low 32 bits)
    try a.shrRegImm8(.r8, 32); // r8 = is_method (0 or 1)
    try a.push(.r9); // [rsp+56] = func_id (popped at tb_start_lbl!)
    try a.push(.r11); // [rsp+48] = exp_len
    try a.push(.r10); // [rsp+40] = exp_ptr
    try a.push(.rcx); // [rsp+32] = fn_len
    try a.push(.rdx); // [rsp+24] = fn_ptr
    try a.push(.rsi); // [rsp+16] = bad_tag (254 = raw reason in exp_ptr/exp_len, 255 = no value)
    try a.push(.r8); // [rsp+8]  = is_method
    try a.push(.rdi); // [rsp+0]  = arg_num

    // Flush buffered stdout first
    const ba_no_flush = try a.label();
    try a.movRegMem(.rax, .r12, layout.Ctx.PRINT_CUR);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, ba_no_flush);
    try a.cmpRegReg(.rax, .r12);
    try a.jcc(.be, ba_no_flush);
    try a.movRegReg(.rdx, .rax);
    try a.subRegReg(.rdx, .r12);
    try a.movRegReg(.rsi, .r12);
    try a.movRegImm32(.rax, 1);
    try a.movRegImm32(.rdi, 1);
    try a.syscall();
    try a.movMemReg(.r12, layout.Ctx.PRINT_CUR, .r12);
    try a.bindRawLabel(ba_no_flush);

    // "mahina: runtime error: " + <path> + ":" + <line>
    try a.leaRip(.rsi, prefix_sp.label);
    try a.movRegImm32(.rdx, @intCast(prefix_sp.bytes.len));
    try emitWriteStderr(a);
    try a.leaRip(.rsi, rtl.path_label);
    try a.movRegImm32(.rdx, @intCast(prog.path.len));
    try emitWriteStderr(a);
    try a.leaRip(.rsi, colon_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);
    try a.movRegReg(.rdi, .r15);
    try a.callLabel(write_u64_lbl);
    try a.pop(.rdi); // arg_num
    try a.pop(.rax); // is_method
    try a.pop(.r13); // bad_tag
    const ba_not_self = try a.label();
    const ba_hdr_done = try a.label();
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, ba_not_self);
    try a.cmpRegImm32(.rdi, 1);
    try a.jcc(.ne, ba_not_self);
    try a.leaRip(.rsi, ba_self1.label);
    try a.movRegImm32(.rdx, @intCast(ba_self1.bytes.len));
    try emitWriteStderr(a);
    try a.pop(.rsi); // fn_ptr
    try a.pop(.rdx); // fn_len
    try emitWriteStderr(a);
    try a.leaRip(.rsi, ba_self2.label);
    try a.movRegImm32(.rdx, @intCast(ba_self2.bytes.len));
    try emitWriteStderr(a);
    try a.jmp(ba_hdr_done);

    try a.bindRawLabel(ba_not_self);
    try a.subRegReg(.rdi, .rax); // arg_num -= is_method
    try a.push(.rdi);
    try a.leaRip(.rsi, ba_mid1.label);
    try a.movRegImm32(.rdx, @intCast(ba_mid1.bytes.len));
    try emitWriteStderr(a);
    try a.pop(.rdi);
    try a.callLabel(write_u64_lbl);
    try a.leaRip(.rsi, ba_mid2.label);
    try a.movRegImm32(.rdx, @intCast(ba_mid2.bytes.len));
    try emitWriteStderr(a);
    try a.pop(.rsi); // fn_ptr
    try a.pop(.rdx); // fn_len
    try emitWriteStderr(a);
    try a.leaRip(.rsi, ba_mid3.label);
    try a.movRegImm32(.rdx, @intCast(ba_mid3.bytes.len));
    try emitWriteStderr(a);

    try a.bindRawLabel(ba_hdr_done);
    try a.pop(.rsi); // exp_ptr
    try a.pop(.rdx); // exp_len
    try emitWriteStderr(a);
    const ba_raw_done = try a.label();
    try a.cmpRegImm32(.r13, 254); // raw reason only (e.g. "value expected" or "zero")
    try a.jcc(.e, ba_raw_done);
    try a.leaRip(.rsi, ba_mid4.label);
    try a.movRegImm32(.rdx, @intCast(ba_mid4.bytes.len));
    try emitWriteStderr(a);
    // Write got type name from r13
    const ba_got_done = try a.label();
    const ba_got_cases = [_]struct { t: u8, sp: DataSpan }{
        .{ .t = @backingInt(cfg.ValTag.nil), .sp = tn_nil },
        .{ .t = @backingInt(cfg.ValTag.int), .sp = tn_num },
        .{ .t = @backingInt(cfg.ValTag.float), .sp = tn_num },
        .{ .t = @backingInt(cfg.ValTag.boolean), .sp = tn_bool },
        .{ .t = @backingInt(cfg.ValTag.string), .sp = tn_str },
        .{ .t = @backingInt(cfg.ValTag.table), .sp = tn_tbl },
        .{ .t = @backingInt(cfg.ValTag.closure), .sp = tn_fn },
        .{ .t = @backingInt(cfg.ValTag.builtin), .sp = tn_fn },
        .{ .t = 255, .sp = tn_noval },
    };
    for (ba_got_cases) |tc| {
        const nxt = try a.label();
        try a.cmpRegImm32(.r13, tc.t);
        try a.jcc(.ne, nxt);
        try a.leaRip(.rsi, tc.sp.label);
        try a.movRegImm32(.rdx, @intCast(tc.sp.bytes.len));
        try a.jmp(ba_got_done);
        try a.bindRawLabel(nxt);
    }
    try a.leaRip(.rsi, tn_nil.label);
    try a.movRegImm32(.rdx, 3);
    try a.bindRawLabel(ba_got_done);
    try emitWriteStderr(a);
    try a.bindRawLabel(ba_raw_done);
    try a.leaRip(.rsi, ba_end.label);
    try a.movRegImm32(.rdx, @intCast(ba_end.bytes.len));
    try emitWriteStderr(a);
    try a.jmp(tb_start_lbl);

    // 7a. Emit `fault_located` (for Lua `error(str)` / `assert`):
    // Entry: rdi = msg_ptr, rsi = msg_len, rdx = line (0 = unlocated raw msg), rcx = func_id, rbp = faulting rbp
    const colon_sp_sp = try pool.intern(a, ": ");
    try a.bindRawLabel(rtl.fault_located);
    try a.vzeroupper();
    try a.movRegReg(.rbx, .rbp);
    try a.movRegReg(.r13, .rdi);
    try a.movRegReg(.r14, .rsi);
    try a.movRegReg(.r15, .rdx);
    try a.push(.rcx);
    const fl_no_flush = try a.label();
    try a.movRegMem(.rax, .r12, layout.Ctx.PRINT_CUR);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, fl_no_flush);
    try a.cmpRegReg(.rax, .r12);
    try a.jcc(.be, fl_no_flush);
    try a.movRegReg(.rdx, .rax);
    try a.subRegReg(.rdx, .r12);
    try a.movRegReg(.rsi, .r12);
    try a.movRegImm32(.rax, 1);
    try a.movRegImm32(.rdi, 1);
    try a.syscall();
    try a.movMemReg(.r12, layout.Ctx.PRINT_CUR, .r12);
    try a.bindRawLabel(fl_no_flush);

    // Print: "mahina: runtime error: [<path>:<line>: ]<msg>\n"
    try a.leaRip(.rsi, prefix_sp.label);
    try a.movRegImm32(.rdx, @intCast(prefix_sp.bytes.len));
    try emitWriteStderr(a);
    const fl_no_loc = try a.label();
    try a.testRegReg(.r15, .r15);
    try a.jcc(.e, fl_no_loc);
    try a.leaRip(.rsi, rtl.path_label);
    try a.movRegImm32(.rdx, @intCast(prog.path.len));
    try emitWriteStderr(a);
    try a.leaRip(.rsi, colon_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);
    try a.movRegReg(.rdi, .r15);
    try a.callLabel(write_u64_lbl);
    try a.leaRip(.rsi, colon_sp_sp.label);
    try a.movRegImm32(.rdx, 2);
    try emitWriteStderr(a);
    try a.bindRawLabel(fl_no_loc);
    try a.movRegReg(.rsi, .r13);
    try a.movRegReg(.rdx, .r14);
    try emitWriteStderr(a);
    try a.leaRip(.rsi, nl_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);
    try a.jmp(tb_start_lbl);

    // 7b. Emit `fault_common`:
    // Entry: rdi = msg_ptr, rsi = msg_len, rdx = line, rcx = func_id, rbp = faulting frame rbp
    try a.bindRawLabel(rtl.fault_common);
    try a.vzeroupper();
    // Save faulting info in callee-saved regs (we never return!)
    try a.movRegReg(.rbx, .rbp); // faulting rbp
    try a.movRegReg(.r13, .rdi); // msg_ptr
    try a.movRegReg(.r14, .rsi); // msg_len
    try a.movRegReg(.r15, .rdx); // line
    try a.push(.rcx); // [rsp] = func_id

    // Flush buffered stdout first so pre-fault prints appear before stderr!
    const no_flush = try a.label();
    try a.movRegMem(.rax, .r12, layout.Ctx.PRINT_CUR);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, no_flush);
    try a.cmpRegReg(.rax, .r12);
    try a.jcc(.be, no_flush);
    try a.movRegReg(.rdx, .rax);
    try a.subRegReg(.rdx, .r12);
    try a.movRegReg(.rsi, .r12);
    try a.movRegImm32(.rax, 1); // sys_write
    try a.movRegImm32(.rdi, 1); // fd = stdout
    try a.syscall();
    try a.movMemReg(.r12, layout.Ctx.PRINT_CUR, .r12);
    try a.bindRawLabel(no_flush);

    // Print: "mahina: runtime error: <msg> at <path>:<line>\n"
    try a.leaRip(.rsi, prefix_sp.label);
    try a.movRegImm32(.rdx, @intCast(prefix_sp.bytes.len));
    try emitWriteStderr(a);

    try a.movRegReg(.rsi, .r13);
    try a.movRegReg(.rdx, .r14);
    try emitWriteStderr(a);

    try a.leaRip(.rsi, at_sp.label);
    try a.movRegImm32(.rdx, @intCast(at_sp.bytes.len));
    try emitWriteStderr(a);

    try a.leaRip(.rsi, rtl.path_label);
    try a.movRegImm32(.rdx, @intCast(prog.path.len));
    try emitWriteStderr(a);

    try a.leaRip(.rsi, colon_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);

    try a.movRegReg(.rdi, .r15);
    try a.callLabel(write_u64_lbl);

    try a.leaRip(.rsi, nl_sp.label);
    try a.movRegImm32(.rdx, 1);
    try emitWriteStderr(a);

    // Check if caller_rbp != 0 (i.e. frames.len > 1 -> print stack traceback!)
    try a.bindRawLabel(tb_start_lbl);
    const skip_tb = try a.label();
    try a.pop(.rsi); // faulting func_id
    try a.testRegReg(.rbx, .rbx);
    try a.jcc(.e, skip_tb);
    try a.movRegMem(.rax, .rbx, layout.FrameHdr.PREV_RBP);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, skip_tb);

    // Print "stack traceback:\n"
    try a.push(.rsi); // save faulting func_id
    try a.leaRip(.rsi, tb_hdr_sp.label);
    try a.movRegImm32(.rdx, @intCast(tb_hdr_sp.bytes.len));
    try emitWriteStderr(a);
    try a.pop(.rsi); // faulting func_id

    // First frame: faulting frame itself (`rsi` already holds faulting func_id)
    try a.movRegMem(.rdi, .rbx, layout.FrameHdr.RET_ADDR);
    try a.callLabel(lookup_callee_override_lbl);
    try a.movRegReg(.rdi, .r15); // line
    try a.callLabel(write_frame_lbl);

    // Walk caller frames: `r14 = cur_rbp`
    try a.movRegReg(.r14, .rbx);
    const walk_loop = try a.label();
    const walk_done = try a.label();
    try a.bindRawLabel(walk_loop);
    try a.movRegMem(.r8, .r14, layout.FrameHdr.RET_ADDR); // return address in caller
    try a.movRegMem(.r14, .r14, layout.FrameHdr.PREV_RBP); // caller's rbp
    try a.testRegReg(.r14, .r14);
    try a.jcc(.e, walk_done);

    // Match r8 against recorded CallSites (and resolve anonymous caller's call-site callee_name via [r14 + RET_ADDR])
    const cs_matched = try a.label();
    for (rtl.call_sites.items) |cs| {
        const nxt_cs = try a.label();
        try a.leaRip(.r9, cs.ret_label);
        try a.cmpRegReg(.r8, .r9);
        try a.jcc(.ne, nxt_cs);
        if (cs.caller_func_id != 0 and fn_name_spans[cs.caller_func_id] == null) {
            try a.movRegMem(.rdi, .r14, layout.FrameHdr.RET_ADDR);
            try a.callLabel(lookup_callee_override_lbl);
        } else {
            try a.xorRegReg(.rdx, .rdx);
            try a.xorRegReg(.rcx, .rcx);
        }
        try a.movRegImm32(.rdi, cs.line);
        try a.movRegImm32(.rsi, cs.caller_func_id);
        try a.callLabel(write_frame_lbl);
        try a.jmp(cs_matched);
        try a.bindRawLabel(nxt_cs);
    }
    // Fallback if return address wasn't in call_sites: read [r14 + FUNC_AND_LINE]
    try a.movRegMem(.rdi, .r14, layout.FrameHdr.RET_ADDR);
    try a.callLabel(lookup_callee_override_lbl);
    try a.movRegMem(.rax, .r14, layout.FrameHdr.FUNC_AND_LINE);
    try a.movRegReg32(.rsi, .rax); // low u32 = func_id
    try a.shrRegImm8(.rax, 32);
    try a.movRegReg(.rdi, .rax); // high u32 = line
    try a.callLabel(write_frame_lbl);

    try a.bindRawLabel(cs_matched);
    try a.jmp(walk_loop);
    try a.bindRawLabel(walk_done);

    // Guaranteed cleanup & exit(1)
    try a.bindRawLabel(skip_tb);
    try a.callLabel(rtl.cleanup_all);
    try a.movRegImm32(.rax, 60); // sys_exit
    try a.movRegImm32(.rdi, 1);
    try a.syscall();

    // Emit fault string pool & unique 1-byte cold synthetic inline return tokens
    try pool.emitData(a);
    for (rtl.syn_ret_tokens.items) |tok| {
        try a.bindRawLabel(tok);
        try a.emitDataBytes(&.{0});
    }
}
