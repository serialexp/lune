//! Exact VM runtime diagnostics, nested + inlined stack traceback unwinder,
//! `vzeroupper`, stdout flush, and GUARANTEED deterministic arena cleanup
//! (`arena_destroy`) on EVERY fault exit for Phase 3 `cross-call-loop-v1`.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const alloc = @import("table_fallback_alloc.zig");
const avx2 = @import("cross_call_loop_avx2.zig");
const A = x.Assembler;
const L = x.Label;

pub const InlineFrame = struct {
    line: u32,
    fn_name: ?[]const u8,
};

pub const CustomFault = struct {
    label: L,
    msg: []const u8,
    line: u32,
    fn_name: ?[]const u8,
    inline_chain: []const InlineFrame,
};

pub const CallSite = struct {
    ret_label: L,
    line: u32,
    fn_name: ?[]const u8,
    callee_name: ?[]const u8 = null,
    inline_chain: []const InlineFrame = &.{},
};

pub const NameSpan = struct {
    label: L,
    bytes: []const u8,
};

pub const FaultTable = struct {
    items: std.ArrayList(CustomFault) = .empty,
    sites: std.ArrayList(CallSite) = .empty,
    names: std.ArrayList(NameSpan) = .empty,
    mem: std.mem.Allocator,

    pub fn init(mem: std.mem.Allocator) FaultTable {
        return .{ .mem = mem };
    }

    fn optNameEql(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null and b == null) return true;
        if (a != null and b != null) return std.mem.eql(u8, a.?, b.?);
        return false;
    }

    fn chainEql(a: []const InlineFrame, b: []const InlineFrame) bool {
        if (a.len != b.len) return false;
        for (a, b) |fa, fb| {
            if (fa.line != fb.line or !optNameEql(fa.fn_name, fb.fn_name)) return false;
        }
        return true;
    }

    pub fn add(
        self: *FaultTable,
        a: *A,
        msg: []const u8,
        line: u32,
        fn_name: ?[]const u8,
        inline_chain: []const InlineFrame,
    ) !L {
        for (self.items.items) |it| {
            if (it.line == line and optNameEql(it.fn_name, fn_name) and std.mem.eql(u8, it.msg, msg) and chainEql(it.inline_chain, inline_chain)) {
                return it.label;
            }
        }
        const label = try a.label();
        const dup_chain = if (inline_chain.len > 0) try self.mem.dupe(InlineFrame, inline_chain) else &.{};
        try self.items.append(self.mem, .{
            .label = label,
            .msg = msg,
            .line = line,
            .fn_name = fn_name,
            .inline_chain = dup_chain,
        });
        return label;
    }

    pub fn recordCallSite(
        self: *FaultTable,
        ret_label: L,
        line: u32,
        fn_name: ?[]const u8,
        callee_name: ?[]const u8,
        inline_chain: []const InlineFrame,
    ) !void {
        const dup_chain = if (inline_chain.len > 0) try self.mem.dupe(InlineFrame, inline_chain) else &.{};
        try self.sites.append(self.mem, .{
            .ret_label = ret_label,
            .line = line,
            .fn_name = fn_name,
            .callee_name = callee_name,
            .inline_chain = dup_chain,
        });
    }

    pub fn formatOriginMsg(mem: std.mem.Allocator, proto: *const bc.Proto, pc: u32, reg: ?u16, base_msg: []const u8) ![]const u8 {
        if (reg) |r| {
            if (bc_names.originOf(proto, pc, r)) |orig| {
                const kind_str = switch (orig.kind) {
                    .local => "local",
                    .upvalue => "upvalue",
                    .field => "field",
                    .method => "method",
                    .global => "global",
                };
                return try std.fmt.allocPrint(mem, "{s} ({s} '{s}') at ", .{ base_msg, kind_str, orig.name });
            }
        }
        return try std.fmt.allocPrint(mem, "{s} at ", .{base_msg});
    }

    fn internName(self: *FaultTable, a: *A, bytes: []const u8) !NameSpan {
        for (self.names.items) |it| {
            if (std.mem.eql(u8, it.bytes, bytes)) return it;
        }
        const lbl = try a.label();
        const span = NameSpan{ .label = lbl, .bytes = bytes };
        try self.names.append(self.mem, span);
        return span;
    }

    fn emitFrameCall(self: *FaultTable, a: *A, write_tb_frame: L, line: u32, fn_name: ?[]const u8) !void {
        try a.movRegImm32(.r8, line);
        if (fn_name) |fname| {
            const sp = try self.internName(a, fname);
            try rt.address(a, .r9, sp.label);
            try a.movRegImm32(.r10, @intCast(sp.bytes.len));
        } else {
            try a.xorRegReg(.r9, .r9);
            try a.xorRegReg(.r10, .r10);
        }
        try rt.call(a, write_tb_frame);
    }

    pub fn emit(
        self: *FaultTable,
        a: *A,
        l: cli.Labels,
        print: rt.Labels,
        print_save_off: i32,
        path_len: usize,
    ) !void {
        if (self.items.items.len == 0) return;

        const emit_error_header = try a.label();
        const finish_non_inline = try a.label();
        const write_tb_frame = try a.label();
        const write_line = try a.label();
        const tb_header = try a.label();
        const tb_indent = try a.label();
        const tb_in_main = try a.label();
        const tb_in_fn_pre = try a.label();
        const tb_in_fn_suf = try a.label();
        const newline = try a.label();
        const walk_loop = try a.label();
        const walk_done = try a.label();
        const anon_span = try self.internName(a, bc.anonymous_name);

        for (self.items.items) |it| {
            const msg_sp = try self.internName(a, it.msg);
            a.bind(it.label);
            try avx2.vzeroupper(a);
            try a.movRegReg(.rbx, .rbp);
            try a.movRegReg(.rbp, .r12);
            try rt.address(a, .rsi, msg_sp.label);
            try a.movRegImm32(.rdx, @intCast(msg_sp.bytes.len));
            try a.movRegImm32(.r8, it.line);
            if (it.inline_chain.len == 0) {
                if (it.fn_name) |fname| {
                    if (std.mem.eql(u8, fname, bc.anonymous_name)) {
                        try a.xorRegReg(.r9, .r9);
                        try a.movRegImm32(.r10, 1);
                    } else {
                        const sp = try self.internName(a, fname);
                        try rt.address(a, .r9, sp.label);
                        try a.movRegImm32(.r10, @intCast(sp.bytes.len));
                    }
                } else {
                    try a.xorRegReg(.r9, .r9);
                    try a.xorRegReg(.r10, .r10);
                }
                try a.jmp(finish_non_inline);
            } else {
                try rt.call(a, emit_error_header);
                try rt.address(a, .rsi, tb_header);
                try a.movRegImm32(.rdx, 17);
                try rt.call(a, l.write);
                try self.emitFrameCall(a, write_tb_frame, it.line, it.fn_name);
                for (it.inline_chain) |fr| {
                    try self.emitFrameCall(a, write_tb_frame, fr.line, fr.fn_name);
                }
                try a.jmp(walk_loop);
            }
        }

        // Non-inlined fault path: emit header, and emit traceback only when inside a nested native frame.
        a.bind(finish_non_inline);
        try rt.call(a, emit_error_header);
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(.e, walk_done);

        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try rt.address(a, .rsi, tb_header);
        try a.movRegImm32(.rdx, 17);
        try rt.call(a, l.write);
        try a.pop(.r10);
        try a.pop(.r9);
        try a.pop(.r8);

        // Resolve anonymous fn_name via caller site if r9 == 0 and r10 == 1
        const top_named = try a.label();
        try alloc.testRegReg(a, .r9, .r9);
        try a.jcc(.ne, top_named);
        try a.cmpRegImm32(.r10, 1);
        try a.jcc(.ne, top_named);
        try rt.address(a, .r9, anon_span.label);
        try a.movRegImm32(.r10, @intCast(anon_span.bytes.len));
        try a.movRegMem(.rax, .rbx, 8);
        for (self.sites.items) |cs| {
            if (cs.callee_name) |cname| {
                const skip_s = try a.label();
                try rt.address(a, .rcx, cs.ret_label);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(.ne, skip_s);
                const sp = try self.internName(a, cname);
                try rt.address(a, .r9, sp.label);
                try a.movRegImm32(.r10, @intCast(sp.bytes.len));
                try a.jmp(top_named);
                a.bind(skip_s);
            }
        }
        a.bind(top_named);
        try rt.call(a, write_tb_frame);

        // Walk native caller frames [rbx] / [rbx + 8] until rbx == r12
        a.bind(walk_loop);
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(.e, walk_done);
        try a.movRegMem(.rax, .rbx, 8);
        try a.movRegMem(.rbx, .rbx, 0);
        for (self.sites.items) |cs| {
            const next_cs = try a.label();
            try rt.address(a, .rcx, cs.ret_label);
            try a.cmpRegReg(.rax, .rcx);
            try a.jcc(.ne, next_cs);
            try self.emitFrameCall(a, write_tb_frame, cs.line, cs.fn_name);
            for (cs.inline_chain) |fr| {
                try self.emitFrameCall(a, write_tb_frame, fr.line, fr.fn_name);
            }
            try a.jmp(walk_loop);
            a.bind(next_cs);
        }
        try a.jmp(walk_done);

        // Jump to print.exit, which deterministically runs rt_thp_destroy + arena_destroy before exit(1)!
        a.bind(walk_done);
        try a.movRegImm32(.rdi, 1);
        try a.jmp(print.exit);

        // Callable subroutine: restore print stream regs, flush stdout, write error header line.
        // Preserves `r8, r9, r10, rbx, rbp, r12`.
        const no_restore_print = try a.label();
        a.bind(emit_error_header);
        try a.cmpQwordMemImm8(.r12, print_save_off, 0);
        try a.jcc(.e, no_restore_print);
        try a.movRegMem(.r13, .r12, print_save_off + 8);
        try a.movRegMem(.r14, .r12, print_save_off + 16);
        try a.movRegMem(.r15, .r12, print_save_off + 24);
        try a.movMemImm32(.r12, print_save_off, 0);
        a.bind(no_restore_print);
        try a.push(.rsi);
        try a.push(.rdx);
        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try rt.call(a, print.flush);
        try rt.address(a, .rsi, l.error_path);
        try a.movRegImm32(.rdx, 23);
        try rt.call(a, l.write);
        try a.movRegMem(.rsi, .rsp, 32);
        try a.movRegMem(.rdx, .rsp, 24);
        try rt.call(a, l.write);
        try rt.address(a, .rsi, l.path);
        try a.movRegImm32(.rdx, @intCast(path_len));
        try rt.call(a, l.write);
        try a.movRegMem(.rdi, .rsp, 16);
        try rt.call(a, write_line);
        try rt.address(a, .rsi, newline);
        try a.movRegImm32(.rdx, 1);
        try rt.call(a, l.write);
        try a.pop(.r10);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rdx);
        try a.pop(.rsi);
        try a.ret();

        // Helper: write one traceback frame `    <path>:<r8>: in main chunk\n` or `in function '<r9:r10>'\n`
        const tb_is_fn = try a.label();
        a.bind(write_tb_frame);
        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try rt.address(a, .rsi, tb_indent);
        try a.movRegImm32(.rdx, 4);
        try rt.call(a, l.write);
        try rt.address(a, .rsi, l.path);
        try a.movRegImm32(.rdx, @intCast(path_len));
        try rt.call(a, l.write);
        try a.movRegMem(.rdi, .rsp, 16);
        try rt.call(a, write_line);
        try a.movRegMem(.r9, .rsp, 8);
        try alloc.testRegReg(a, .r9, .r9);
        try a.jcc(.ne, tb_is_fn);
        try rt.address(a, .rsi, tb_in_main);
        try a.movRegImm32(.rdx, 16);
        try rt.call(a, l.write);
        try a.addRegImm32(.rsp, 24);
        try a.ret();
        a.bind(tb_is_fn);
        try rt.address(a, .rsi, tb_in_fn_pre);
        try a.movRegImm32(.rdx, 15);
        try rt.call(a, l.write);
        try a.movRegMem(.rsi, .rsp, 8);
        try a.movRegMem(.rdx, .rsp, 0);
        try rt.call(a, l.write);
        try rt.address(a, .rsi, tb_in_fn_suf);
        try a.movRegImm32(.rdx, 2);
        try rt.call(a, l.write);
        try a.addRegImm32(.rsp, 24);
        try a.ret();

        // Helper: write `:<u32 in rdi>` to stderr using a 24-byte stack buffer.
        const wl_loop = try a.label();
        a.bind(write_line);
        try a.subRegImm32(.rsp, 24);
        try alloc.leaRegMem(a, .rsi, .rsp, 23);
        try a.movRegReg(.rax, .rdi);
        try a.movRegImm32(.rcx, 10);
        a.bind(wl_loop);
        try a.xorRegReg(.rdx, .rdx);
        try rt.raw(a, &.{ 0x48, 0xf7, 0xf1 });
        try a.addRegImm32(.rdx, '0');
        try a.movByteMemReg(.rsi, 0, .rdx);
        try a.subRegImm32(.rsi, 1);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, wl_loop);
        try a.movByteMemImm(.rsi, 0, ':');
        try alloc.leaRegMem(a, .rdx, .rsp, 24);
        try a.subRegReg(.rdx, .rsi);
        try rt.call(a, l.write);
        try a.addRegImm32(.rsp, 24);
        try a.ret();

        // Static rodata strings for traceback
        a.bind(tb_header);
        try rt.raw(a, "stack traceback:\n");
        a.bind(tb_indent);
        try rt.raw(a, "    ");
        a.bind(tb_in_main);
        try rt.raw(a, ": in main chunk\n");
        a.bind(tb_in_fn_pre);
        try rt.raw(a, ": in function '");
        a.bind(tb_in_fn_suf);
        try rt.raw(a, "'\n");
        a.bind(newline);
        try rt.raw(a, "\n");
        for (self.names.items) |sp| {
            a.bind(sp.label);
            try rt.raw(a, sp.bytes);
        }
    }
};
