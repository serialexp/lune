//! Prove an entire straight-line script before committing to any output.
//! No folded text for numbers: only operand bits cross into the runtime.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const Options = @import("passes.zig").Options;

fn string(v: Value) ?[]const u8 {
    if (!v.isHeap() or v.heapType() != .string) return null;
    return String.fromHeader(v.asHeap()).bytes();
}

// The source cap bounds literal bytes and the bytecode indexes the pool
// with u16. Keep each operand payload to one word, including span aliases.
const Span = struct {
    pool: u32,
    offset: u32,

    fn bytes(s: Span, p: *const bc.Proto) []const u8 {
        if (s.pool < p.constants.len) return string(p.constants[s.pool]).?;
        return switch (s.pool - p.constants.len) {
            0 => "nil",
            1 => "false",
            2 => "true",
            else => unreachable,
        };
    }
};
const Arg = union(enum) { integer: i64, float: f64, first_span: Span, span: Span, line };
const Slot = struct { value: Value, pool: usize };
const Plan = struct {
    args: std.ArrayList(Arg) = .empty,
    kinds: rt.Kinds = .{},
    bytes: usize = 0,

    fn prove(plan: *Plan, gpa: std.mem.Allocator, p: *const bc.Proto) !bool {
        if (p.protos.len != 0 or p.code.len < 3 or p.upvalues.len != 0) return false;
        const regs = try gpa.alloc(?Slot, p.num_registers);
        defer gpa.free(regs);
        @memset(regs, null);
        // Store each constant span once, including across local aliases. A
        // megabyte literal reused N times must not grow the image by N MiB.
        const offsets = try gpa.alloc(?u32, p.constants.len + 3);
        defer gpa.free(offsets);
        @memset(offsets, null);
        // Each accepted argument has a producer and each line has a call.
        // Reserve once; no per-call lists, no copying growing arena slices.
        try plan.args.ensureTotalCapacityPrecise(gpa, p.code.len - 1);
        var callee: ?u16 = null;
        for (p.code, 0..) |i, pc| {
            const a = i.a;
            const b = i.b;
            switch (i.op) {
                .ret, .halt => return callee == null and b == 0 and pc + 1 == p.code.len and plan.args.items.len > 0,
                .get_global => {
                    if (callee != null or a >= regs.len or !std.mem.eql(u8, string(p.constants[b]) orelse return false, "print")) return false;
                    callee = a;
                    regs[a] = null;
                },
                .call => {
                    if (callee != a or i.c != 0 or b == bc.all_results or @as(usize, a) + b >= regs.len) return false;
                    callee = null;
                    for (regs[a + 1 ..][0..b]) |slot| {
                        const r = slot orelse return false;
                        const v = r.value;
                        if (v.isInt()) {
                            plan.kinds.integer = true;
                            try plan.args.append(gpa, .{ .integer = v.asInt() });
                        } else if (v.isFloat()) {
                            plan.kinds.floats += 1;
                            try plan.args.append(gpa, .{ .float = v.asFloat() });
                        } else {
                            const s: []const u8 = if (v.isNil()) "nil" else if (v.isBool()) (if (v.asBool()) "true" else "false") else string(v) orelse return false;
                            const first = offsets[r.pool] == null;
                            if (first) {
                                offsets[r.pool] = @intCast(plan.bytes);
                                plan.bytes += s.len;
                            }
                            plan.kinds.span = true;
                            plan.kinds.direct_span = plan.kinds.direct_span or s.len >= rt.block;
                            const span = Span{ .pool = @intCast(r.pool), .offset = offsets[r.pool].? };
                            try plan.args.append(gpa, if (first) .{ .first_span = span } else .{ .span = span });
                        }
                    }
                    try plan.args.append(gpa, .line);
                },
                else => {
                    if (callee == a or a >= regs.len) return false;
                    if (i.op == .move) {
                        if (b >= regs.len) return false;
                        regs[a] = regs[b] orelse return false;
                        continue;
                    }
                    const v = switch (i.op) {
                        .load_nil => Value.nil(),
                        .load_bool => Value.boolean(b != 0),
                        .load_int => Value.int(i.aux),
                        .load_const => p.constants[b],
                        .neg => if (b < regs.len) @import("../../src/arith.zig").neg((regs[b] orelse return false).value) catch return false else return false,
                        else => return false,
                    };
                    const pool = if (v.isNil()) p.constants.len else if (v.isBool()) p.constants.len + 1 + @as(usize, @intFromBool(v.asBool())) else b;
                    regs[a] = .{ .pool = pool, .value = v };
                },
            }
        }
        return false;
    }
};

pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, options: *Options) !?[]u8 {
    var plan = Plan{};
    defer plan.args.deinit(gpa);
    if (!try plan.prove(gpa, p)) return null;
    var a = x.Assembler.init(gpa);
    defer a.deinit();
    // Worst case per operand: tab + RIP-relative span + offset + size + call.
    // All images fit rel32 under the CLI's one MiB source cap.
    const shared: usize = if (plan.kinds.floats >= @import("cli_print_powers.zig").split) 12288 else if (plan.kinds.floats > 0) 3072 else 1024;
    try a.code.ensureTotalCapacityPrecise(gpa, plan.args.items.len * 29 + plan.bytes + shared);
    try a.fixups.ensureTotalCapacityPrecise(gpa, plan.args.items.len * 3 + 96);
    const labels = try rt.Labels.init(&a);
    const data = try a.label();
    try rt.start(&a);
    try options.map.end(.startup, a.code.items.len);
    var first = true;
    for (plan.args.items) |arg| {
        if (arg == .line) {
            try rt.call(&a, labels.line);
            first = true;
            continue;
        }
        if (!first) try rt.call(&a, labels.tab);
        first = false;
        switch (arg) {
            .integer => |n| {
                try a.movRegImm64(.rdi, n);
                try rt.call(&a, labels.integer);
            },
            .float => |f| {
                try a.movRegImm64(.rdi, @bitCast(f));
                try rt.call(&a, labels.float);
            },
            .first_span, .span => |s| {
                try rt.address(&a, .rsi, data);
                if (s.offset != 0) try a.addRegImm32(.rsi, @intCast(s.offset));
                try a.movRegImm32(.rdx, @intCast(s.bytes(p).len));
                try rt.call(&a, labels.span);
            },
            .line => unreachable,
        }
    }
    try rt.call(&a, labels.flush);
    try a.movRegImm32(.rdi, 0);
    try a.jmp(labels.exit);
    try options.map.end(.body, a.code.items.len);
    try rt.emit(&a, labels, plan.kinds);
    try options.map.end(.shared, a.code.items.len);
    a.bind(data);
    for (plan.args.items) |arg| if (arg == .first_span) try a.code.appendSlice(gpa, arg.first_span.bytes(p));
    try options.map.end(.data, a.code.items.len);
    try a.resolve();
    options.bodies = 1;
    options.ops = plan.args.items.len;
    options.note(.constants);
    return try a.code.toOwnedSlice(gpa);
}

test "aot.cli print compact plan retains first occurrences across synthetic and real spans" {
    try std.testing.expect(@sizeOf(Arg) <= 16);
    const gpa = std.testing.allocator;
    const source = "local s='a\\0b'; local t=s; print(nil,false,true,s,t); print(true,false,nil,t)";
    var diags = @import("../../src/diag.zig").Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try @import("../../src/parser.zig").parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = @import("../../src/gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var chunk = try @import("../../src/compiler.zig").compileWithOptions(gpa, &heap, source, tree.root, &diags, .{ .known_globals = &@import("globals.zig").reserved });
    defer chunk.deinit();
    var plan = Plan{};
    defer plan.args.deinit(gpa);
    try std.testing.expect(try plan.prove(gpa, chunk.proto));
    try std.testing.expectEqual(15, plan.bytes);
    const args = plan.args.items;
    for ([_][]const u8{ "nil", "false", "true", "a\x00b" }, 0..) |want, i| {
        try std.testing.expectEqualStrings(want, args[i].first_span.bytes(chunk.proto));
        try std.testing.expectEqual(args[i].first_span.offset, args[if (i == 3) 9 else 8 - i].span.offset);
    }
    try std.testing.expectEqual(args[3].first_span.offset, args[4].span.offset);
}
