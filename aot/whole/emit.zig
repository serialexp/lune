//! Native CFG emission. The process stack is the argument base, with a
//! bounded private spill frame and scratch for leaf outputs below it.
const std = @import("std");
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
const V = @import("machine.zig").ValueCode;
const Label = x.Label;
const Asm = x.Assembler;
const Part = @import("code_map.zig").Part;
const Literal = struct { label: Label, bytes: []const u8, part: Part = .data };
const Heap = @import("heap.zig").Heap;
const abi = @import("abi.zig");
const Code = struct {
    library: @import("library.zig").Code = .{},
    entries: []Label = &.{},
    direct: []Label = &.{},
    heap: ?Heap = null,
    tables: ?@import("tables.zig").Code = null,
    a: *Asm,
    v: V,
    labels: []Label,
    graph: *const ir.Graph,
    typed: bool = false,
    fp: []const ir.Id,
    stream: @import("stream.zig").Stream,
    host_error: ?Label = null,
    infallible: bool = false,
    fail: Label,
    path: []const u8,
    arena: std.mem.Allocator,
    line: u32 = 1,
    diagnostic: bool = false,
    frame: ?*const ir.Frame = null,
    traceback: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    faults: @import("faults.zig").Faults = .{},

    parse: Label,
    decimal: Label,
    shortest: Label,
    significant: Label,
    has_shortest: bool = false,
    has_significant: bool = false,
    has_parse: bool = false,
    argv: ?@import("startup.zig").Pool = null,
    has_decimal: bool = false,
    pool: std.ArrayList(Literal) = .empty,
    interned: std.StringHashMapUnmanaged(Label) = .empty,
    pub fn mark(self: *Code, part: Part) !void {
        try self.graph.options.map.end(part, self.a.code.items.len);
    }
    pub fn location(self: *Code) ![]const u8 {
        if (self.graph.body == 0) return std.fmt.allocPrint(self.arena, "    {s}:{d}: in main chunk\n", .{ self.path, self.line });
        const name = self.graph.bodies[self.graph.body].name;
        // Anonymous frames get their name from the actual incoming edge.
        if (std.mem.eql(u8, name, @import("../../src/bytecode.zig").anonymous_name)) return std.fmt.allocPrint(self.arena, "    {s}:{d}: in function '", .{ self.path, self.line });
        return std.fmt.allocPrint(self.arena, "    {s}:{d}: in function '{s}'\n", .{ self.path, self.line, name });
    }
    pub fn trace(self: *Code) ![]const u8 {
        if (self.frame == null and self.graph.body == 0) return "";
        if (self.traceback) |s| return s;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(self.arena, "stack traceback:\n");
        var frame = self.frame;
        var line = self.line;
        while (frame) |f| {
            try text.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, "    {s}:{d}: in function '{s}'\n", .{ self.path, line, f.name }));
            frame = f.parent;
            line = f.caller_line;
        }
        if (self.frame == null) try text.appendSlice(self.arena, try self.location()) else try text.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, "    {s}:{d}: in main chunk\n", .{ self.path, line }));
        self.traceback = text.items;
        return text.items;
    }
    pub fn fault(self: *Code, comptime fmt: []const u8, args: anytype) !Label {
        const suffix = " at {s}:{d}";
        if (comptime std.mem.endsWith(u8, fmt, suffix)) {
            if (self.suffix == null) self.suffix = try std.fmt.allocPrint(self.arena, suffix ++ "\n", .{ self.path, self.line });
            const prefix = "mahina: runtime error: " ++ fmt[0 .. fmt.len - suffix.len];
            const bytes = switch (args.len) {
                2 => prefix,
                3 => try std.fmt.allocPrint(self.arena, prefix, .{args[0]}),
                4 => try std.fmt.allocPrint(self.arena, prefix, .{ args[0], args[1] }),
                else => @compileError("unsupported diagnostic arity"),
            };
            return self.faults.add(self, bytes, self.suffix.?, try self.trace());
        }
        const bytes = try std.fmt.allocPrint(self.arena, "mahina: runtime error: " ++ fmt ++ "\n", args);
        return self.faults.add(self, bytes, "", try self.trace());
    }
    fn call(self: *Code, l: Label) !void {
        const leaf = l.id == self.parse.id or l.id == self.decimal.id or l.id == self.shortest.id or l.id == self.significant.id;
        if (leaf) for (self.fp) |id| try self.a.movsdMemReg(.rbp, V.offset(id), self.v.xmm[id].?);
        try @import("stream.zig").call(self.a, l);
        if (leaf) for (self.fp) |id| try self.a.movsdRegMem(self.v.xmm[id].?, .rbp, V.offset(id));
    }
    pub fn write(self: *Code) !void {
        if (self.diagnostic) {
            try self.a.movRegImm32(.rdi, 2);
            return self.call(self.stream.raw);
        }
        try self.call(self.stream.append);
        if (self.infallible) return;
        if (self.host_error == null) self.host_error = try self.fault("HostError at {s}:{d}", .{ self.path, self.line });
        try self.a.cmpRegImm32(.rax, 0);
        try self.a.jcc(.l, self.host_error.?);
    }
    pub fn literal(self: *Code, s: []const u8) !void {
        if (s.len == 0) return;
        const a = self.a;
        const l = try a.label();
        try self.pool.append(a.gpa, .{ .label = l, .bytes = s });
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 });
        try a.recordFixup(l);
        try a.movRegImm32(.rdx, @intCast(s.len));
        try self.write();
    }
    fn argument(self: *Code, i: u16, parse: ?ir.Id) !void {
        const a = self.a;
        const none = try a.label();
        const done = try a.label();
        try a.cmpQwordMemImm32(.r15, 0, i);
        try a.jcc(.be, none);
        try a.movRegMem(.rdi, .r15, 8 + 8 * @as(i32, i));
        if (self.argv != null) try a.addRegImm32(.rdi, 24);
        if (parse) |dst| {
            self.has_parse = true;
            try self.call(self.parse);
            try a.jmp(done);
            a.bind(none);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            a.bind(done);
            try self.v.save(dst, .rax, .rdx);
        } else {
            try a.movRegReg(.rsi, .rdi);
            try a.movRegReg(.rdx, .rdi);
            const loop = try a.label();
            try a.subRegImm32(.rdx, 1);
            a.bind(loop);
            try a.addRegImm32(.rdx, 1);
            try a.cmpByteMemImm(.rdx, 0, 0);
            try a.jcc(.ne, loop);
            try a.subRegReg(.rdx, .rsi);
            try self.write();
            try a.jmp(done);
            a.bind(none);
            try self.literal("nil");
            a.bind(done);
        }
    }
    pub fn print(self: *Code, id: ir.Id, kind: ir.Kind) anyerror!void {
        const a = self.a;
        if (kind == .boolean) {
            const no = try a.label();
            const done = try a.label();
            try self.v.truth(id, false);
            try a.jcc(.e, no);
            try self.literal("true");
            try a.jmp(done);
            a.bind(no);
            try self.literal("false");
            a.bind(done);
            return;
        }
        const done = try a.label();
        if (kind != .int) {
            const integer = try a.label();
            try self.v.load(.{ .reg = id }, .rdi, .r8);
            if (kind == .optional or kind == .numeric or kind == .mixed) {
                const valid = try a.label();
                try a.cmpRegImm32(.r8, 0);
                try a.jcc(.ne, valid);
                try self.literal("nil");
                try a.jmp(done);
                a.bind(valid);
                const numeric = try a.label();
                try a.cmpRegImm32(.r8, 3);
                try a.jcc(.ne, numeric);
                try self.print(id, .boolean);
                try a.jmp(done);
                a.bind(numeric);
                const number = try a.label();
                try a.cmpRegImm32(.r8, 5);
                try a.jcc(.ne, number);
                try a.movRegMem(.rdx, .rdi, 0);
                try a.movRegReg(.rsi, .rdi);
                try a.addRegImm32(.rsi, 24);
                try self.write();
                try a.jmp(done);
                a.bind(number);
                if (self.graph.general) {
                    const scalar = try a.label();
                    try a.cmpRegImm32(.r8, 6);
                    try a.jcc(.b, scalar);
                    try @import("identity.zig").display(self, id, done);
                    a.bind(scalar);
                }
            }
            try a.cmpRegImm32(.r8, 1);
            try a.jcc(.e, integer);
            self.has_shortest = true;
            try a.movRegReg(.rsi, .rsp);
            try self.call(self.shortest);
            try a.movRegReg(.rdx, .rax);
            try a.movRegReg(.rsi, .rsp);
            try self.write();
            try a.jmp(done);
            a.bind(integer);
        }
        self.has_decimal = true;
        try self.v.read(id, .rdi);
        try a.movRegReg(.rsi, .rsp);
        try a.addRegImm32(.rsi, 256);
        try a.xorRegReg(.rdx, .rdx);
        try self.call(self.decimal);
        try a.movRegReg(.rsi, .rax);
        try a.movRegReg(.rdx, .rsp);
        try a.addRegImm32(.rdx, 256);
        try a.subRegReg(.rdx, .rax);
        try self.write();
        a.bind(done);
    }
    // Decimal writes backwards. Stage literals on either side in the same
    // scratch, then append once. Keep the generic path for floats and nil.
    fn effects(self: *Code, ops: []const ir.Inst) !void {
        var i: usize = 0;
        while (i < ops.len) {
            const start = i;
            var prefix: usize = 0;
            while (i < ops.len and ops[i] == .text and ops[i].text.len <= 32 - prefix) : (i += 1) prefix += ops[i].text.len;
            if (!self.graph.options.enabled(.pack) or self.diagnostic or i == ops.len or ops[i] != .print or ops[i].print.kind == .boolean) {
                i = start + 1;
                try self.op(ops[start]);
                continue;
            }
            const p = ops[i].print;
            var end = i + 1;
            var suffix: usize = 0;
            while (end < ops.len and ops[end] == .text and ops[end].text.len <= 32 - suffix) : (end += 1) suffix += ops[end].text.len;
            if (prefix + suffix == 0) {
                try self.op(ops[i]);
                i += 1;
                continue;
            }
            self.graph.options.note(.pack);
            const a = self.a;
            const slow = try a.label();
            const done = try a.label();
            try self.v.load(.{ .reg = p.src }, .rdi, .r8);
            try a.cmpRegImm32(.r8, 1);
            try a.jcc(.ne, slow);
            self.has_decimal = true;
            try a.movRegReg(.rsi, .rsp);
            try a.addRegImm32(.rsi, 256);
            try a.xorRegReg(.rdx, .rdx);
            try self.call(self.decimal);
            try a.movRegReg(.rsi, .rax);
            if (prefix != 0) try a.subRegImm32(.rsi, @intCast(prefix));
            var offset: i32 = 0;
            for (ops[start..i]) |part| for (part.text) |b| {
                try a.movByteMemImm(.rsi, offset, b);
                offset += 1;
            };
            offset = 256;
            for (ops[i + 1 .. end]) |part| for (part.text) |b| {
                try a.movByteMemImm(.rsp, offset, b);
                offset += 1;
            };
            try a.movRegReg(.rdx, .rsp);
            try a.addRegImm32(.rdx, offset);
            try a.subRegReg(.rdx, .rsi);
            try self.write();
            try a.jmp(done);
            a.bind(slow);
            for (ops[start..end]) |ins| try self.op(ins);
            a.bind(done);
            i = end;
        }
    }
    fn flags(self: *Code, owner: ir.Id) bool {
        return self.graph.ops.items[self.graph.blocks.items[owner].first].array.flags;
    }
    fn byteArray(self: *Code, owner: ir.Id) bool {
        return self.graph.ops.items[self.graph.blocks.items[owner].first].array.bytes;
    }
    pub fn intern(self: *Code, bytes: []const u8) !Label {
        const entry = try self.interned.getOrPut(self.arena, bytes);
        if (!entry.found_existing) {
            const data = try self.arena.alloc(u8, 25 + bytes.len);
            const len: u64 = bytes.len;
            const hash = @import("text_hash.zig").hash(bytes);
            @memcpy(data[0..8], std.mem.asBytes(&len));
            @memcpy(data[8..16], std.mem.asBytes(&hash));
            var points: u64 = 0;
            for (bytes) |b| points += @intFromBool((b & 0xc0) != 0x80);
            @memcpy(data[16..24], std.mem.asBytes(&points));
            @memcpy(data[24..][0..bytes.len], bytes);
            data[24 + bytes.len] = 0;
            entry.value_ptr.* = try self.a.label();
            try self.pool.append(self.a.gpa, .{ .label = entry.value_ptr.*, .bytes = data });
        }
        return entry.value_ptr.*;
    }
    fn op(self: *Code, ins: ir.Inst) !void {
        if (self.tables) |tables| if (try tables.emit(self, ins)) return;
        const a = self.a;
        const v = self.v;
        if (self.typed and ((ins == .check_number and ins.check_number.proven) or try @import("typed.zig").emit(v, ins))) {
            self.graph.options.note(.typed);
            return;
        }
        switch (ins) {
            .nop => {},
            .library => |f| {
                try self.library.address(a, f.function, .rax);
                try v.write(f.dst, .rax);
                try v.tag(f.dst, 7);
            },
            .check_close => |src| {
                try v.truth(src, false);
                try a.jcc(.ne, try self.fault("{s}:{d}: variable '(for state)' got a non-closable value", .{ self.path, self.line }));
            },
            .invoke, .give, .spread, .vararg, .global_read, .global_write, .print_tail, .store_tail => try abi.emit(self, ins),
            .environment, .get_slot, .put_slot => try @import("environment.zig").emit(self, ins),
            .check_global => |cell| {
                try a.cmpQwordMemImm32(.r15, V.offset(cell.id) + 8, 0);
                try a.jcc(.ne, try self.fault("global '{s}' already defined at {s}:{d}", .{ cell.name, self.path, self.line }));
            },
            .read_arg => |p| {
                const missing = try a.label();
                const done = try a.label();
                try a.cmpQwordMemImm32(.r15, 0, p.index);
                try a.jcc(.be, missing);
                try a.movRegMem(.rax, .r15, 8 + 8 * @as(i32, p.index));
                try a.movRegImm32(.rdx, 5);
                try a.jmp(done);
                a.bind(missing);
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.rdx, .rdx);
                a.bind(done);
                try v.save(p.dst, .rax, .rdx);
            },
            .literal_string => |s| {
                const label = try self.intern(s.bytes);
                try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x05 });
                try a.recordFixup(label);
                try v.write(s.dst, .rax);
                try v.tag(s.dst, 5);
            },
            .copy => |c| {
                try v.load(c.src, .rax, .r8);
                try v.save(c.dst, .rax, .r8);
            },
            .binary => |b| {
                const fail = if (ir.bitwise(b.op)) try self.fault("number has no integer representation at {s}:{d}", .{ self.path, self.line }) else if (b.op == .mod or b.op == .idiv) try self.fault("attempt to perform integer division or modulo by zero at {s}:{d}", .{ self.path, self.line }) else null;
                try v.binary(b.op, b.x, b.y, fail);
                try v.save(b.dst, .rax, .r8);
            },
            .assertion => |src| {
                try v.truth(src, false);
                try a.jcc(.e, try self.fault("{s}:{d}: assertion failed!", .{ self.path, self.line }));
            },
            .error_start => {
                try self.call(self.stream.flush);
                self.diagnostic = true;
                try self.literal(try std.fmt.allocPrint(self.arena, "mahina: runtime error: {s}:{d}: ", .{ self.path, self.line }));
            },
            .error_end => {
                try self.literal("\n");
                try self.literal(try self.trace());
                self.diagnostic = false;
                try a.jmp(self.fail);
            },
            .floor => |f| {
                try v.load(.{ .reg = f.src }, .rax, .r8);
                const ready = try a.label();
                const large = try a.label();
                try a.cmpRegImm32(.r8, 1);
                try a.jcc(.e, ready);
                try a.movqXmmReg(x.xmm0, .rax);
                try a.code.appendSlice(a.gpa, &.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 1 }); // roundsd floor
                try a.cvttsd2siRegReg(.rax, x.xmm0);
                try a.cvtsi2sdRegReg(x.xmm1, .rax);
                try a.ucomisdRegReg(x.xmm0, x.xmm1);
                try a.jcc(.ne, large);
                try a.jcc(.p, large);
                try a.movRegImm32(.r8, 1);
                try a.jmp(ready);
                a.bind(large);
                try a.movqRegXmm(.rax, x.xmm0);
                a.bind(ready);
                try v.save(f.dst, .rax, .r8);
            },
            .parse => |p| try self.argument(p.index, p.dst),
            .clear_tail => try a.movMemImm32(.rbp, abi.tail_count, 0),
            .format => |f| {
                if (f.tail) |i| {
                    try a.cmpQwordMemImm32(.rbp, abi.tail_count, @intCast(i));
                    try a.jcc(.be, try self.fault("{s}:{d}: bad argument #{d} to 'format' (no value)", .{ self.path, self.line, f.arg }));
                    try a.movRegMem(.rsi, .rbp, abi.tail_ptr);
                    try a.movRegMem(.rdi, .rsi, V.offset(i));
                    try a.movRegMem(.r8, .rsi, V.offset(i) + 8);
                } else try v.load(.{ .reg = f.src }, .rdi, .r8);
                if (f.guard) {
                    inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 5, "string" }, .{ 6, "table" }, .{ 7, "function" } }) |bad| {
                        try a.cmpRegImm32(.r8, bad[0]);
                        try a.jcc(.e, try self.fault("{s}:{d}: bad argument #{d} to 'format' (number expected, got {s})", .{ self.path, self.line, f.arg, bad[1] }));
                    }
                }
                if (f.precision != 0) {
                    self.has_significant = true;
                    try v.number(.rdi, .r8, x.xmm0);
                    try a.movqRegXmm(.rdi, x.xmm0);
                    try a.movRegImm32(.rsi, f.precision);
                    try a.movRegReg(.rdx, .rbp);
                    try a.addRegImm32(.rdx, V.offset(f.dst + 3));
                    try self.call(self.significant);
                    try a.movRegReg(.rsi, .rbp);
                    try a.addRegImm32(.rsi, V.offset(f.dst + 3));
                    try v.write(f.dst, .rsi);
                    try v.write(f.dst + 1, .rax);
                } else {
                    self.has_decimal = true;
                    const integer = try a.label();
                    try a.cmpRegImm32(.r8, 1);
                    try a.jcc(.e, integer);
                    try a.movqXmmReg(x.xmm0, .rdi);
                    try a.cvttsd2siRegReg(.rdi, x.xmm0);
                    try a.cvtsi2sdRegReg(x.xmm1, .rdi);
                    try a.ucomisdRegReg(x.xmm0, x.xmm1);
                    const bad = try self.fault("{s}:{d}: bad argument #{d} to 'format' (number has no integer representation)", .{ self.path, self.line, f.arg });
                    try a.jcc(.ne, bad);
                    try a.jcc(.p, bad);
                    a.bind(integer);
                    try a.movRegReg(.rsi, .rbp);
                    try a.addRegImm32(.rsi, V.offset(f.dst + 1));
                    try a.movRegImm32(.rdx, f.width);
                    try self.call(self.decimal);
                    try a.movRegReg(.rdx, .rbp);
                    try a.addRegImm32(.rdx, V.offset(f.dst + 1));
                    try a.subRegReg(.rdx, .rax);
                    try v.write(f.dst, .rax);
                    try v.write(f.dst + 1, .rdx);
                }
            },
            .buffer => |id| {
                try v.read(id, .rsi);
                try v.read(id + 1, .rdx);
                try self.write();
            },
            .text => |t| try self.literal(t),
            .argument => |i| try self.argument(i, null),
            .print => |p| try self.print(p.src, p.kind),
            .check_table => |n| {
                const pass = try a.label();
                try a.movRegMem(.rax, .rbp, V.offset(n.src) + 8);
                try a.cmpRegImm32(.rax, @import("heap.zig").tag);
                try a.jcc(.e, pass);
                if (n.read) {
                    try a.cmpRegImm32(.rax, 5);
                    try a.jcc(.e, pass);
                }
                inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 5, "string" }, .{ 7, "function" } }) |kind| {
                    try a.cmpRegImm32(.rax, kind[0]);
                    try a.jcc(.e, try self.fault("attempt to index a {s} value{s} at {s}:{d}", .{ kind[1], n.info, self.path, self.line }));
                }
                try a.jmp(try self.fault("attempt to index a number value{s} at {s}:{d}", .{ n.info, self.path, self.line }));
                a.bind(pass);
            },
            .check_number => |n| {
                const nil = if (n.comparison) try self.fault("attempt to compare {s} at {s}:{d}", .{ if (n.right) @as([]const u8, "number with nil") else "nil with number", self.path, self.line }) else try self.fault("attempt to perform arithmetic on a nil value at {s}:{d}", .{ self.path, self.line });
                const boolean = if (n.comparison) try self.fault("attempt to compare {s} at {s}:{d}", .{ if (n.right) @as([]const u8, "number with boolean") else "boolean with number", self.path, self.line }) else try self.fault("attempt to perform arithmetic on a boolean value at {s}:{d}", .{ self.path, self.line });
                try a.cmpQwordMemImm32(.rbp, V.offset(n.src) + 8, 0);
                try a.jcc(.e, nil);
                try a.cmpQwordMemImm32(.rbp, V.offset(n.src) + 8, 3);
                try a.jcc(.e, boolean);
                try a.cmpQwordMemImm32(.rbp, V.offset(n.src) + 8, 5);
                const string = if (n.comparison) try self.fault("attempt to compare {s} at {s}:{d}", .{ if (n.right) @as([]const u8, "number with string") else "string with number", self.path, self.line }) else try self.fault("attempt to perform arithmetic on a string value at {s}:{d}", .{ self.path, self.line });
                try a.jcc(.e, string);
                if (self.graph.general) {
                    try a.cmpQwordMemImm32(.rbp, V.offset(n.src) + 8, @import("heap.zig").tag);
                    const table = if (n.comparison) try self.fault("attempt to compare {s} at {s}:{d}", .{ if (n.right) @as([]const u8, "number with table") else "table with number", self.path, self.line }) else try self.fault("attempt to perform arithmetic on a table value at {s}:{d}", .{ self.path, self.line });
                    try a.jcc(.e, table);
                    try a.cmpQwordMemImm32(.rbp, V.offset(n.src) + 8, 7);
                    const function = if (n.comparison) try self.fault("attempt to compare {s} at {s}:{d}", .{ if (n.right) @as([]const u8, "number with function") else "function with number", self.path, self.line }) else try self.fault("attempt to perform arithmetic on a function value at {s}:{d}", .{ self.path, self.line });
                    try a.jcc(.e, function);
                }
            },
            .logical_not => |n| {
                try v.truth(n.src, false);
                try v.boolean(.e);
                try v.write(n.dst, .rax);
                try v.tag(n.dst, 3);
            },
            inline .get_field, .set_field => |f, op_tag| {
                const arr = self.graph.ops.items[self.graph.blocks.items[f.owner].first].array;
                const offset: i32 = @intCast(@import("heap.zig").header + 16 * (arr.size + 1 + self.graph.fields[f.field].slot));
                try v.read(f.table, .rdx);
                if (op_tag == .get_field) {
                    try a.movRegMem(.rax, .rdx, offset);
                    try a.movRegMem(.r8, .rdx, offset + 8);
                    try v.save(f.dst, .rax, .r8);
                } else {
                    try v.load(.{ .reg = f.src }, .rax, .r8);
                    try a.movMemReg(.rdx, offset, .rax);
                    try a.movMemReg(.rdx, offset + 8, .r8);
                }
            },
            .array => |t| {
                if (t.managed) return self.heap.?.create(v, t.dst, t.size, t.fields, try self.fault("out of memory at {s}:{d}", .{ self.path, self.line }));
                try a.movRegReg(.rax, .rbp);
                try a.addRegImm32(.rax, V.offset(t.header + 1));
                try a.movMemImm32(.rax, 0, 0);
                try a.movMemImm32(.rax, 8, 0);
                try a.movMemImm32(.rax, 16, 0);
                try v.write(t.dst, .rax);
                try v.tag(t.dst, 4);
                if (t.size != 0) {
                    try a.movRegImm32(.rsi, t.size);
                    try @import("storage.zig").reserve(v, t.dst, t.flags or t.bytes, try self.fault("out of memory at {s}:{d}", .{ self.path, self.line }));
                }
            },
            .reserve => |r| {
                try v.load(.{ .reg = r.limit }, .rsi, .r8);
                const ready = try a.label();
                try a.cmpRegImm32(.r8, 2);
                try a.jcc(.ne, ready);
                try a.movqXmmReg(x.xmm0, .rsi);
                try a.cvttsd2siRegReg(.rsi, x.xmm0);
                a.bind(ready);
                // Include the possible successor of a fractional limit. A
                // modulo-derived index may append it after the initial fill.
                try a.xorRegReg(.rax, .rax);
                try a.cmpRegImm32(.rsi, 0);
                try a.cmovccRegReg(.l, .rsi, .rax);
                if (r.successor) try a.addRegImm32(.rsi, 1);
                const oom = try self.fault("out of memory at {s}:{d}", .{ self.path, self.line });
                if (r.successor) try a.jcc(.o, oom);
                try @import("storage.zig").reserve(v, r.table, self.flags(r.owner) or self.byteArray(r.owner), oom);
            },
            .len => |l| {
                try v.read(l.table, .rcx);
                try a.movRegMem(.rax, .rcx, 0);
                try v.write(l.dst, .rax);
                try v.tag(l.dst, 1);
            },
            .store => |s| {
                try v.read(s.table, .r10);
                try v.load(s.index, .rcx, .r9);
                const skip = try a.label();
                if (!s.integer_key) {
                    try a.cmpRegImm32(.r9, 0);
                    try a.jcc(.e, try self.fault("table index is nil at {s}:{d}", .{ self.path, self.line }));
                    const integral = try a.label();
                    try a.cmpRegImm32(.r9, 1);
                    try a.jcc(.e, integral);
                    try a.movqXmmReg(x.xmm0, .rcx);
                    try a.cvttsd2siRegReg(.rcx, x.xmm0);
                    try a.cvtsi2sdRegReg(x.xmm1, .rcx);
                    try a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try a.jcc(.p, try self.fault("table index is NaN at {s}:{d}", .{ self.path, self.line }));
                    try a.jcc(.ne, skip);
                    a.bind(integral);
                    try a.cmpRegImm32(.rcx, 1);
                    try a.jcc(.l, skip);
                }
                try v.load(s.value, .rax, .r8);
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.l, skip);
                // The extent pass proves every remaining positive integral key.
                try a.cmpRegMem(.rcx, .r10, 8);
                try a.jcc(.g, try self.fault("out of memory at {s}:{d}", .{ self.path, self.line }));
                const old = try a.label();
                try a.cmpRegMem(.rcx, .r10, 0);
                try a.jcc(.le, old);
                try a.movMemReg(.r10, 0, .rcx);
                a.bind(old);
                try a.movRegMem(.r10, .r10, 16);
                if (self.flags(s.owner) or self.byteArray(s.owner)) {
                    try a.addRegImm32(.rax, 1);
                    try a.storeMemSibReg(.r10, .rcx, 1, 0, .rax);
                } else {
                    try a.shlRegImm8(.rcx, 4);
                    try a.addRegReg(.r10, .rcx);
                    try a.movMemReg(.r10, 0, .rax);
                    try a.movMemReg(.r10, 8, .r8);
                }
                a.bind(skip);
            },
            .load => |l| {
                try v.read(l.table, .r10);
                try v.load(l.index, .rcx, .r9);
                const missing = try a.label();
                const ready = try a.label();
                if (!l.integer_key) {
                    const integral = try a.label();
                    try a.cmpRegImm32(.r9, 1);
                    try a.jcc(.e, integral);
                    try a.cmpRegImm32(.r9, 2);
                    try a.jcc(.ne, missing);
                    try a.movqXmmReg(x.xmm0, .rcx);
                    try a.cvttsd2siRegReg(.rcx, x.xmm0);
                    try a.cvtsi2sdRegReg(x.xmm1, .rcx);
                    try a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try a.jcc(.p, missing);
                    try a.jcc(.ne, missing);
                    a.bind(integral);
                }
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.l, missing);
                try a.cmpRegMem(.rcx, .r10, 0);
                try a.jcc(.g, missing);
                try a.movRegMem(.r10, .r10, 16);
                if (self.flags(l.owner) or self.byteArray(l.owner)) {
                    try a.loadRegMemSib(.rax, .r10, .rcx, 1, false, 0);
                    try a.subRegImm32(.rax, 1);
                    try a.jcc(.s, missing);
                    try a.movRegImm32(.r8, if (self.flags(l.owner)) 3 else 1);
                } else {
                    try a.shlRegImm8(.rcx, 4);
                    try a.addRegReg(.r10, .rcx);
                    try a.movRegMem(.rax, .r10, 0);
                    try a.movRegMem(.r8, .r10, 8);
                }
                try a.jmp(ready);
                a.bind(missing);
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.r8, .r8);
                a.bind(ready);
                try v.save(l.dst, .rax, .r8);
            },
        }
    }
    fn term(self: *Code, t: ir.Term, next: usize) !void {
        const a = self.a;
        const v = self.v;
        switch (t) {
            .exit => {
                try self.call(self.stream.flush);
                try exit(a, 0);
            },
            .unreachable_block => {},
            .jump => |j| if (j != next) try a.jmp(self.labels[j]),
            .branch => |b| {
                switch (b.condition) {
                    .compare => |c| {
                        if (self.typed and try @import("typed.zig").branch(v, c, self.labels[b.yes], self.labels[b.no], b.yes == next)) {
                            self.graph.options.note(.typed);
                            return;
                        }
                        try v.binary(c.op, c.x, c.y, null);
                        try a.cmpRegImm32(.rax, 0);
                    },
                    .truth => |id| try v.truth(id, false),
                    .present => |id| try v.truth(id, true),
                }
                if (b.yes == next) try a.jcc(.e, self.labels[b.no]) else {
                    try a.jcc(.ne, self.labels[b.yes]);
                    if (b.no != next) try a.jmp(self.labels[b.no]);
                }
            },
            .counted => |c| {
                const r = c.base;
                const done = self.labels[c.done];
                const zero = try self.fault("'for' step is zero at {s}:{d}", .{ self.path, self.line });
                if (c.integral and self.graph.options.enabled(.induction)) {
                    self.graph.options.note(.induction);
                    return @import("counted.zig").emit(v, t, self.labels, next, zero);
                }
                const descend = try a.label();
                const within = try a.label();
                const integer = try a.label();
                const check = try a.label();
                try v.load(.{ .reg = r }, .rax, .r8);
                try v.load(.{ .reg = r + 2 }, .rcx, .r9);
                try a.cmpRegImm32(.r8, 2);
                try a.jcc(.e, check);
                try a.cmpRegImm32(.r9, 2);
                try a.jcc(.ne, integer);
                a.bind(check);
                try v.number(.rax, .r8, x.xmm0);
                try v.number(.rcx, .r9, x.xmm1);
                try a.xorpdRegReg(x.xmm2, x.xmm2);
                try a.ucomisdRegReg(x.xmm1, x.xmm2);
                try a.jcc(.e, zero);
                if (c.advance) try a.addsdRegReg(x.xmm0, x.xmm1);
                try a.movqRegXmm(.rax, x.xmm0);
                try a.movRegImm32(.r8, 2);
                const compare = try a.label();
                try a.jmp(compare);
                a.bind(integer);
                try a.cmpRegImm32(.rcx, 0);
                try a.jcc(.e, zero);
                if (c.advance) {
                    try a.addRegReg(.rax, .rcx);
                    try a.jcc(.o, done);
                }
                a.bind(compare);
                try v.save(r, .rax, .r8);
                try a.cmpRegImm32(.rcx, 0);
                try a.jcc(.l, descend);
                try v.binary(.le, .{ .reg = r }, .{ .reg = r + 1 }, null);
                try a.jmp(within);
                a.bind(descend);
                try v.binary(.ge, .{ .reg = r }, .{ .reg = r + 1 }, null);
                a.bind(within);
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, done);
                try v.load(.{ .reg = r }, .rax, .r8);
                try v.save(r + 3, .rax, .r8);
                if (c.body != next) try a.jmp(self.labels[c.body]);
            },
        }
    }
};
fn exit(a: *Asm, status: u32) !void {
    try a.movRegImm32(.rdi, status);
    try a.movRegImm32(.rax, 60);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
}
pub fn emit(gpa: std.mem.Allocator, g: *ir.Graph, path: []const u8) ![]u8 {
    var a = Asm.init(gpa);
    defer a.deinit();
    try @import("startup.zig").emit(&a);
    const homes = try @import("allocation.zig").Homes.init(g);
    const library_size = @import("library.zig").space(g.libraries);
    const size: i32 = @as(i32, @intCast(g.globals * 16 + @import("stream.zig").space)) + library_size;
    const heap_space: i32 = if (g.general) Heap.space else for (g.ops.items) |op| {
        if (op == .environment or (op == .array and op.array.managed)) break Heap.space;
    } else 0;
    try abi.start(&a, g, size + heap_space);
    var c = Code{ .graph = g, .path = path, .arena = g.arena, .stream = try @import("stream.zig").Stream.init(&a, -size), .a = &a, .v = .{ .a = &a, .homes = homes.physical, .xmm = homes.xmm }, .fp = homes.live[0..homes.count], .labels = try g.arena.alloc(Label, g.blocks.items.len), .fail = try a.label(), .parse = try a.label(), .decimal = try a.label(), .shortest = try a.label(), .significant = try a.label() };
    defer c.pool.deinit(gpa);
    c.argv = try @import("startup.zig").arguments(&a, g);
    if (g.general and heap_space == 0) return error.UnsupportedOperation;
    if (g.general) c.tables = try @import("tables.zig").Code.init(&a, g);
    if (heap_space != 0) c.heap = try Heap.init(&a, g, -size - heap_space);
    try c.library.start(&a, g, -size + @import("stream.zig").space);
    c.entries = try g.arena.alloc(Label, g.bodies.len);
    c.direct = try g.arena.alloc(Label, g.bodies.len);
    for (c.entries) |*entry| entry.* = try a.label();
    for (c.direct) |*entry| entry.* = try a.label();
    if (c.direct.len != 0) a.bind(c.direct[0]);
    try c.mark(.startup);
    for (0..@max(1, g.bodies.len)) |k| {
        const body = if (g.bodies.len == 0) g else g.bodies[k].graph;
        if (g.bodies.len != 0) a.bind(c.entries[k]);
        if (k != 0) {
            c.graph = body;
            const local = try @import("allocation.zig").Homes.init(body);
            c.v = .{ .a = &a, .homes = local.physical, .xmm = local.xmm };
            c.fp = &.{};
            c.labels = try g.arena.alloc(Label, body.blocks.items.len);
            try c.mark(.body);
            try abi.enter(&c, g.bodies[k]);
        }
        for (c.labels) |*l| l.* = try a.label();
        c.infallible = g.blocks.items.len == 2 and g.ops.items.len == 1 and g.ops.items[0] == .text and g.ops.items[0].text.len <= 4096;
        for (body.blocks.items, 0..) |block, i| {
            c.frame = block.frame;
            c.traceback = null;
            c.suffix = null;
            c.line = block.line;
            c.typed = block.typed;
            a.bind(c.labels[i]);
            c.host_error = null;
            const ops = body.ops.items[block.first..block.end];
            var newline = false;
            for (ops) |ins| if (ins == .text and std.mem.findScalar(u8, ins.text, '\n') != null) {
                newline = true;
            };
            try c.effects(ops);
            if (newline) try c.stream.newline(&a);
            if (!g.general and g.options.enabled(.fill)) {
                const before = a.code.items.len;
                try @import("fill.zig").emit(g, c.v, i, c.labels);
                if (a.code.items.len != before) g.options.note(.fill);
            }
            if (!g.general and g.options.enabled(.reduce)) {
                const before = a.code.items.len;
                try @import("reduce.zig").emit(g, c.v, i, c.labels);
                if (a.code.items.len != before) g.options.note(.reduce);
            }
            try c.term(block.term, i + 1);
        }
    }
    try c.mark(.body);
    try c.library.finish(&c);
    try c.faults.emit(&c);
    a.bind(c.fail);
    if (g.bodies.len != 0) try abi.unwind(&c);
    try exit(&a, 1);
    try c.stream.emit(&a);
    if (c.tables) |t| try t.finish(&a, c.heap.?);
    if (c.heap) |h| try h.emit(&a, &g.options.map);
    try c.mark(.shared);
    for (c.pool.items) |t| {
        if (c.argv != null and t.part == .data) while (a.code.items.len % 8 != 0) {
            try a.code.append(gpa, 0);
        };
        a.bind(t.label);
        try a.code.appendSlice(gpa, t.bytes);
        try c.mark(t.part);
    }
    if (c.argv) |label| try @import("startup.zig").finish(&a, label, c.interned);
    if (c.has_parse) {
        try @import("elf.zig").alignLeaf(&a);
        a.bind(c.parse);
        try a.code.appendSlice(gpa, @embedFile("number-leaf"));
    }
    if (c.has_decimal) {
        try @import("elf.zig").alignLeaf(&a);
        a.bind(c.decimal);
        try a.code.appendSlice(gpa, @embedFile("decimal-leaf"));
    }
    if (c.has_shortest) {
        try @import("elf.zig").alignLeaf(&a);
        a.bind(c.shortest);
        try a.code.appendSlice(gpa, @embedFile("shortest-leaf"));
    }
    if (c.has_significant) {
        try @import("elf.zig").alignLeaf(&a);
        a.bind(c.significant);
        try a.code.appendSlice(gpa, @embedFile("significant-leaf"));
    }
    try a.resolve();
    try c.mark(.leaves);
    return a.code.toOwnedSlice(gpa);
}
