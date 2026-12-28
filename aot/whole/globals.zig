//! One frame-independent cell per script global. Discover all stores first
//! so a read before a conditional assignment sees nil, never a future type.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const String = @import("../../src/string.zig").String;
const ir = @import("ir.zig");
// Checked against the CLI's _G by test.mah. Importing the VM's native
// registry here would drag host functions and the JIT into the compiler.
pub const reserved = [_][]const u8{
    "print", "warn", "math", "table", "next", "pairs", "ipairs", "type", "tostring", "tonumber", "select", "rawequal", "rawget", "rawset", "rawlen", "setmetatable", "getmetatable", "os", "string", "pcall", "xpcall", "error", "assert", "debug", "load", "loadfile", "dofile", "require", "package", "io", "coroutine", "json", "arg", "_VERSION", "_G", "proc", "aio",
};
pub fn library(name: []const u8) ?ir.Library {
    inline for ([_]ir.Library{ .ipairs, .next, .pairs }) |f| if (std.mem.eql(u8, name, f.name())) return f;
    return null;
}
const Binding = struct { id: ir.Id, writes: usize = 0, direct: ?ir.Type = null, scalar: bool = false };
pub const Globals = struct {
    names: std.StringHashMapUnmanaged(Binding) = .empty,
    pub fn collect(self: *Globals, g: *ir.Graph, p: *const bc.Proto, depth: usize) !void {
        for (p.code) |ins| if (ins.op == .set_global or ins.op == .def_global) {
            const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
            const native = library(name);
            if (native == null) for (reserved) |known| {
                if (std.mem.eql(u8, name, known)) return error.UnsupportedBuiltinAssignment;
            };
            const entry = try self.names.getOrPut(g.arena, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .id = g.globals };
                if (native) |f| {
                    g.initial[@backingInt(f)] = g.globals;
                    g.libraries |= @as(u64, 1) << @backingInt(f);
                    g.functions = true;
                }
                g.globals += 1;
            }
            entry.value_ptr.writes += 1;
        };
        for (p.protos) |child| try self.collect(g, child, depth + 1);
    }
    pub fn read(self: Globals, g: *ir.Graph, name: []const u8, dst: ir.Id) !?ir.Type {
        const cell = self.names.getPtr(name) orelse return null;
        cell.scalar = true;
        try g.add(.{ .global_read = .{ .id = cell.id, .dst = dst } });
        if (g.body == 0) if (cell.direct) |t| return t;
        return .{ .kind = .mixed };
    }
    pub fn write(self: Globals, g: *ir.Graph, name: []const u8, src: ir.Id, t: ir.Type, define: bool, unconditional: bool) !void {
        const cell = self.names.getPtr(name).?;
        if (define) try g.add(.{ .check_global = .{ .id = cell.id, .name = name } });
        if (t.kind == .closure) {
            if (cell.writes == 1 and !cell.scalar and unconditional) cell.direct = t else g.functions = true;
        }
        if (t.kind == .table) g.general = true;
        switch (t.kind) {
            .string, .argument, .closure, .library, .table, .int, .float, .numeric, .optional, .boolean, .mixed, .nil => try g.add(.{ .global_write = .{ .id = cell.id, .src = src } }),
            else => return error.UnsupportedGlobalValue,
        }
    }
};
