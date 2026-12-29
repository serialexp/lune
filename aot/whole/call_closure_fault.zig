//! Exact VM runtime diagnostics and zero-hot-cost stack traceback unwinder
//! for Phase 2B call-closure-v1 AOT images.
//!
//! Global ABI invariant on fault entry:
//! - `r12` = `main_rbp` (the print buffer base and root frame pointer)
//! - `rbp` = faulting function's frame pointer (`rbp == r12` in main chunk)
//! - `r13, r14, r15` = live `cli_print_rt` stdout stream state
//!
//! Every fault drains buffered stdout, writes
//!   `mahina: runtime error: <msg> at <path>:<line>\n`
//! to stderr, and when `rbp != r12` walks the native frame chain `[rbx]` /
//! return address `[rbx + 8]` against a static call-site table to emit the
//! exact Lua `stack traceback:` before releasing all mappings via `print.exit`.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const A = x.Assembler;
const L = x.Label;

pub const InlineFrame = struct {
    line: u32,
    /// Null means `in main chunk`; non-null means `in function '<name>'`.
    fn_name: ?[]const u8,
};

pub const CustomFault = struct {
    label: L,
    msg: []const u8,
    line: u32,
    /// Non-null when fault occurred inside a nested function (not main chunk).
    fn_name: ?[]const u8,
    /// Static enclosing inline caller frames (innermost caller first, ending at native host frame).
    inline_chain: []const InlineFrame = &.{},
    /// Bitmask of `cli_print_rt` stdout registers saved by an active `LoopRegCache`
    /// (`bit 0 = r13, bit 1 = r14, bit 2 = r15`), restored from `[r12 + loop_io_save_off]` before flush.
    restore_io_mask: u8 = 0,
};

pub const CallSite = struct {
    ret_label: L,
    line: u32,
    /// Null means `in main chunk`; non-null means `in function '<name>'`.
    fn_name: ?[]const u8,
    /// Caller-side callee origin name (e.g. local/field/upval/global name at the call site),
    /// used per Doc 86 §4 when the called function's own proto name is `"anonymous"`.
    callee_name: ?[]const u8 = null,
    /// Enclosing static inline caller frames if this call site occurred inside an inlined body.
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
        restore_io_mask: u8,
    ) !L {
        for (self.items.items) |it| {
            if (it.line == line and
                it.restore_io_mask == restore_io_mask and
                optNameEql(it.fn_name, fn_name) and
                std.mem.eql(u8, it.msg, msg) and
                chainEql(it.inline_chain, inline_chain))
            {
                return it.label;
            }
        }
        const owned_chain: []const InlineFrame = if (inline_chain.len > 0)
            try self.mem.dupe(InlineFrame, inline_chain)
        else
            &.{};
        const label = try a.label();
        try self.items.append(self.mem, .{
            .label = label,
            .msg = msg,
            .line = line,
            .fn_name = fn_name,
            .inline_chain = owned_chain,
            .restore_io_mask = restore_io_mask,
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
        const owned_chain: []const InlineFrame = if (inline_chain.len > 0)
            try self.mem.dupe(InlineFrame, inline_chain)
        else
            &.{};
        try self.sites.append(self.mem, .{
            .ret_label = ret_label,
            .line = line,
            .fn_name = fn_name,
            .callee_name = callee_name,
            .inline_chain = owned_chain,
        });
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

    pub fn formatOriginMsg(
        mem: std.mem.Allocator,
        proto: *const bc.Proto,
        pc: u32,
        reg: ?u16,
        base_msg: []const u8,
    ) ![]const u8 {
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

    pub fn emit(self: *FaultTable, a: *A, l: cli.Labels, print: rt.Labels, path_len: usize, loop_io_save_off: i32) !void {
        if (self.items.items.len == 0) return;

        const finish_fault = try a.label();
        const write_header = try a.label();
        const write_tb_top = try a.label();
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

        const resolve_anon = try a.label();
        const anon_span = try self.internName(a, bc.anonymous_name);

        // Emit each deduplicated fault stub:
        //   rbx = faulting rbp (saved before switching rbp = r12)
        //   r8  = line
        //   r9  = fn_name ptr (0 if main OR anonymous; r10 == 1 with r9 == 0 signals anonymous)
        //   r10 = fn_name len (or 1 when anonymous)
        //   rsi/rdx = msg span (interned to avoid duplicate rodata across call sites!)
        for (self.items.items) |it| {
            const msg_sp = try self.internName(a, it.msg);
            a.bind(it.label);
            try a.movRegReg(.rbx, .rbp);
            try a.movRegReg(.rbp, .r12);
            if ((it.restore_io_mask & 1) != 0) try a.movRegMem(.r13, .r12, loop_io_save_off + 0);
            if ((it.restore_io_mask & 2) != 0) try a.movRegMem(.r14, .r12, loop_io_save_off + 8);
            if ((it.restore_io_mask & 4) != 0) try a.movRegMem(.r15, .r12, loop_io_save_off + 16);
            try a.movRegImm32(.r8, it.line);
            if (it.fn_name) |nm| {
                if (it.inline_chain.len == 0 and std.mem.eql(u8, nm, bc.anonymous_name)) {
                    try a.xorRegReg(.r9, .r9);
                    try a.movRegImm32(.r10, 1);
                } else {
                    const sp = try self.internName(a, nm);
                    try rt.address(a, .r9, sp.label);
                    try a.movRegImm32(.r10, @intCast(sp.bytes.len));
                }
            } else {
                try a.xorRegReg(.r9, .r9);
                try a.xorRegReg(.r10, .r10);
            }
            try cli.span(a, msg_sp.label, msg_sp.bytes.len);
            if (it.inline_chain.len == 0) {
                try a.jmp(finish_fault);
            } else {
                try rt.call(a, write_header);
                try rt.call(a, write_tb_top);
                for (it.inline_chain, 0..) |fr, fi| {
                    try a.movRegImm32(.rdi, fr.line);
                    if (fr.fn_name) |fnm| {
                        if (fi + 1 == it.inline_chain.len and std.mem.eql(u8, fnm, bc.anonymous_name)) {
                            const use_def = try a.label();
                            const have_nm = try a.label();
                            try a.cmpRegReg(.rbx, .r12);
                            try a.jcc(.e, use_def);
                            try a.push(.rdi);
                            try a.movRegMem(.rax, .rbx, 8);
                            try rt.call(a, resolve_anon);
                            try a.pop(.rdi);
                            try a.jmp(have_nm);
                            a.bind(use_def);
                            try cli.span(a, anon_span.label, anon_span.bytes.len);
                            a.bind(have_nm);
                        } else {
                            const sp = try self.internName(a, fnm);
                            try cli.span(a, sp.label, sp.bytes.len);
                        }
                    } else {
                        try a.xorRegReg(.rsi, .rsi);
                        try a.xorRegReg(.rdx, .rdx);
                    }
                    try rt.call(a, write_tb_frame);
                }
                try a.jmp(walk_loop);
            }
        }

        // Common non-inlined fault handler:
        //   rbx = faulting rbp, rbp = r12 (main_rbp), r8 = line, r9/r10 = fn_name, rsi/rdx = msg
        a.bind(finish_fault);
        try rt.call(a, write_header);
        // Emit stack traceback only when faulting inside a non-main function (rbx != r12)
        // AND we have a fn_name (or anonymous sentinel r9 == 0, r10 != 0).
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(.e, walk_done);
        const have_name = try a.label();
        try a.cmpRegImm32(.r9, 0);
        try a.jcc(.ne, have_name);
        try a.cmpRegImm32(.r10, 0);
        try a.jcc(.e, walk_done);
        // Anonymous top frame: resolve display name from caller's call site `[rbx + 8]`.
        try a.movRegMem(.rax, .rbx, 8);
        try rt.call(a, resolve_anon);
        try a.movRegReg(.r9, .rsi);
        try a.movRegReg(.r10, .rdx);
        a.bind(have_name);
        try rt.call(a, write_tb_top);
        try a.jmp(walk_loop);

        // Helper: flush stdout and write `mahina: runtime error: <msg><path>:<line>\n`.
        // Preserves `rbx, r8, r9, r10`.
        a.bind(write_header);
        try a.push(.rbx);
        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try a.push(.rsi);
        try a.push(.rdx);
        try rt.call(a, print.flush);
        try cli.span(a, l.error_path, cli.prefix.len);
        try rt.call(a, l.write);
        try a.pop(.rdx);
        try a.pop(.rsi);
        try rt.call(a, l.write);
        try cli.span(a, l.path, path_len + 1);
        try rt.call(a, l.write);
        try a.movRegMem(.rdi, .rsp, 16); // line
        try rt.call(a, write_line);
        try cli.span(a, newline, 1);
        try rt.call(a, l.write);
        try a.pop(.r10);
        try a.pop(.r9);
        try a.pop(.r8);
        try a.pop(.rbx);
        try a.ret();

        // Helper: write `stack traceback:\n` and faulting top frame (`r8 = line, r9/r10 = fn_name`).
        // Preserves `rbx`.
        a.bind(write_tb_top);
        try a.push(.rbx);
        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try cli.span(a, tb_header, "stack traceback:\n".len);
        try rt.call(a, l.write);
        try a.pop(.rdx); // r10
        try a.pop(.rsi); // r9
        try a.pop(.rdi); // r8
        try a.pop(.rbx);
        try a.jmp(write_tb_frame);

        // Helper: write one traceback line: `rdi = line`, `rsi/rdx = name` (`rsi == 0` => `in main chunk`).
        // Preserves `rbx`.
        a.bind(write_tb_frame);
        try a.push(.rbx);
        try a.push(.rdi);
        try a.push(.rsi);
        try a.push(.rdx);
        try cli.span(a, tb_indent, 4);
        try rt.call(a, l.write);
        try cli.span(a, l.path, path_len + 1);
        try rt.call(a, l.write);
        try a.movRegMem(.rdi, .rsp, 16);
        try rt.call(a, write_line);
        const is_main_fr = try a.label();
        const done_fr = try a.label();
        try a.cmpQwordMemImm32(.rsp, 8, 0);
        try a.jcc(.e, is_main_fr);
        try cli.span(a, tb_in_fn_pre, ": in function '".len);
        try rt.call(a, l.write);
        try a.movRegMem(.rsi, .rsp, 8);
        try a.movRegMem(.rdx, .rsp, 0);
        try rt.call(a, l.write);
        try cli.span(a, tb_in_fn_suf, "'\n".len);
        try rt.call(a, l.write);
        try a.jmp(done_fr);
        a.bind(is_main_fr);
        try cli.span(a, tb_in_main, ": in main chunk\n".len);
        try rt.call(a, l.write);
        a.bind(done_fr);
        try a.addRegImm32(.rsp, 24);
        try a.pop(.rbx);
        try a.ret();

        // Walk caller frames up to r12 (main_rbp):
        //   [rbx + 8] = return address into caller
        //   [rbx + 0] = caller's rbp
        a.bind(walk_loop);
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(.e, walk_done);
        try a.movRegMem(.rax, .rbx, 8); // ret_addr
        try a.movRegMem(.rbx, .rbx, 0); // caller_rbp

        // Match rax against each recorded call site's return label.
        for (self.sites.items) |site| {
            const next_site = try a.label();
            try rt.address(a, .rcx, site.ret_label);
            try a.cmpRegReg(.rax, .rcx);
            try a.jcc(.ne, next_site);
            try a.push(.rbx);
            try cli.span(a, tb_indent, 4);
            try rt.call(a, l.write);
            try cli.span(a, l.path, path_len + 1);
            try rt.call(a, l.write);
            try a.movRegImm32(.rdi, site.line);
            try rt.call(a, write_line);
            if (site.fn_name) |nm| {
                try cli.span(a, tb_in_fn_pre, ": in function '".len);
                try rt.call(a, l.write);
                if (std.mem.eql(u8, nm, bc.anonymous_name)) {
                    // Resolve anonymous caller's name from ITS caller `[rbx + 8]` (note rbx is on stack at [rsp]).
                    const use_default = try a.label();
                    const emit_nm = try a.label();
                    try a.movRegMem(.rcx, .rsp, 0);
                    try a.cmpRegReg(.rcx, .r12);
                    try a.jcc(.e, use_default);
                    try a.movRegMem(.rax, .rcx, 8);
                    try rt.call(a, resolve_anon);
                    try a.jmp(emit_nm);
                    a.bind(use_default);
                    try cli.span(a, anon_span.label, anon_span.bytes.len);
                    a.bind(emit_nm);
                    try rt.call(a, l.write);
                } else {
                    const sp = try self.internName(a, nm);
                    try cli.span(a, sp.label, sp.bytes.len);
                    try rt.call(a, l.write);
                }
                try cli.span(a, tb_in_fn_suf, "'\n".len);
                try rt.call(a, l.write);
            } else {
                try cli.span(a, tb_in_main, ": in main chunk\n".len);
                try rt.call(a, l.write);
            }
            try a.pop(.rbx);
            for (site.inline_chain, 0..) |fr, fi| {
                try a.movRegImm32(.rdi, fr.line);
                if (fr.fn_name) |fnm| {
                    if (fi + 1 == site.inline_chain.len and std.mem.eql(u8, fnm, bc.anonymous_name)) {
                        const use_def = try a.label();
                        const have_nm = try a.label();
                        try a.cmpRegReg(.rbx, .r12);
                        try a.jcc(.e, use_def);
                        try a.push(.rdi);
                        try a.movRegMem(.rax, .rbx, 8);
                        try rt.call(a, resolve_anon);
                        try a.pop(.rdi);
                        try a.jmp(have_nm);
                        a.bind(use_def);
                        try cli.span(a, anon_span.label, anon_span.bytes.len);
                        a.bind(have_nm);
                    } else {
                        const sp = try self.internName(a, fnm);
                        try cli.span(a, sp.label, sp.bytes.len);
                    }
                } else {
                    try a.xorRegReg(.rsi, .rsi);
                    try a.xorRegReg(.rdx, .rdx);
                }
                try rt.call(a, write_tb_frame);
            }
            try a.jmp(walk_loop);
            a.bind(next_site);
        }
        // Unmatched frame (should not happen if every call recorded): stop safely.
        try a.jmp(walk_done);

        a.bind(walk_done);
        try a.movRegImm32(.rdi, 1);
        try a.jmp(print.exit);

        // Cold helper: given caller return address in `rax`, return `(rsi, rdx)` = `callee_name`
        // if that call site had a proven origin name, else `"anonymous"`.
        a.bind(resolve_anon);
        for (self.sites.items) |site| {
            if (site.callee_name) |cn| {
                const next_c = try a.label();
                try rt.address(a, .rcx, site.ret_label);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(.ne, next_c);
                const sp = try self.internName(a, cn);
                try cli.span(a, sp.label, sp.bytes.len);
                try a.ret();
                a.bind(next_c);
            }
        }
        try cli.span(a, anon_span.label, anon_span.bytes.len);
        try a.ret();

        // Helper: render unsigned rdi into [rbp..] and write to stderr.
        a.bind(write_line);
        try a.movRegReg(.rsi, .rbp);
        try rt.call(a, print.unsigned);
        try a.movRegReg(.rdx, .rsi);
        try a.subRegReg(.rdx, .rbp);
        try a.movRegReg(.rsi, .rbp);
        try a.jmp(l.write);

        // Static rodata strings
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
        for (self.names.items) |nm| {
            a.bind(nm.label);
            try rt.raw(a, nm.bytes);
        }
    }
};
