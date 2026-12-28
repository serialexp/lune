//! One frame-independent cell per script global. Discover all stores first
//! so a read before a conditional assignment sees nil, never a future type.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const String = @import("../../src/string.zig").String;
const ir = @import("ir.zig");
// Checked against the CLI's _G by test.mah. Importing the VM's native
// registry here would drag host functions and the JIT into the compiler.
pub const reserved = [_][]const u8{
    "print", "warn", "math", "table", "next", "pairs", "ipairs", "type", "tostring", "tonumber", "select", "rawequal", "rawget", "rawset", "rawlen", "setmetatable", "getmetatable", "os", "string", "pcall", "xpcall", "error", "assert", "debug", "load", "loadfile", "dofile", "require", "package", "io", "coroutine", "arg", "_VERSION", "_G", "proc", "aio",
};
const Binding = struct { id: ir.Id, writes: usize = 0, direct: ?ir.Type = null, scalar: bool = false };
pub const Globals = struct {
    names: std.StringHashMapUnmanaged(Binding) = .empty,
    pub fn collect(self: *Globals, g: *ir.Graph, p: *const bc.Proto, depth: usize) !void {
        if (depth > 200) return error.ProofBudget;
        for (p.code) |ins| if (ins.op == .set_global or ins.op == .def_global) {
            const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
            for (reserved) |known| if (std.mem.eql(u8, name, known)) return error.UnsupportedBuiltinAssignment;
            const entry = try self.names.getOrPut(g.arena, name);
            if (!entry.found_existing) entry.value_ptr.* = .{ .id = try g.regs(1) };
            entry.value_ptr.writes += 1;
        };
        for (p.protos) |child| try self.collect(g, child, depth + 1);
    }
    pub fn initialize(_: Globals, g: *ir.Graph) !void {
        if (g.count == 0) return;
        _ = try g.reserve(1);
        for (0..g.count) |i| try g.add(.{ .copy = .{ .dst = @intCast(i), .src = .nil } });
        g.blocks.items[0] = .{ .end = g.ops.items.len, .term = .{ .jump = 1 } };
    }
    pub fn read(self: Globals, g: *ir.Graph, name: []const u8, dst: ir.Id) !?ir.Type {
        const cell = self.names.getPtr(name) orelse return null;
        if (cell.direct) |t| return t;
        cell.scalar = true;
        try g.add(.{ .copy = .{ .src = .{ .reg = cell.id }, .dst = dst } });
        return .{ .kind = .mixed };
    }
    pub fn write(self: Globals, g: *ir.Graph, name: []const u8, src: ir.Id, t: ir.Type, define: bool, unconditional: bool, strings: []const []const u8) !void {
        const cell = self.names.getPtr(name).?;
        if (define) try g.add(.{ .check_global = .{ .id = cell.id, .name = name } });
        if (t.kind == .closure) {
            if (cell.writes != 1 or cell.scalar or !unconditional) return error.UnsupportedIndirectCall;
            // A declaration may execute again via a backwards edge.
            // Keep its presence separate from the compile-time callee.
            if (define) try g.add(.{ .copy = .{ .dst = cell.id, .src = .{ .boolean = true } } });
            cell.direct = t;
            return;
        }
        if (t.kind == .table) g.general = true;
        switch (t.kind) {
            .string => try g.add(.{ .literal_string = .{ .dst = cell.id, .bytes = strings[t.info] } }),
            .table, .int, .float, .numeric, .optional, .boolean, .mixed, .nil => try g.add(.{ .copy = .{ .dst = cell.id, .src = .{ .reg = src } } }),
            else => return error.UnsupportedGlobalValue,
        }
    }
};
