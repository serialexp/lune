//! Exact VM runtime diagnostics for record-shape AOT images.
//! Every fault drains buffered stdout, writes `mahina: runtime error: <msg> at <path>:<line>\n`
//! to stderr, releases all mappings via print.exit, and exits with status 1.
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const A = x.Assembler;
const L = x.Label;

pub const CustomFault = struct {
    label: L,
    msg: []const u8,
    line: u32,
};

pub const FaultTable = struct {
    items: std.ArrayList(CustomFault) = .empty,
    mem: std.mem.Allocator,

    pub fn init(mem: std.mem.Allocator) FaultTable {
        return .{ .mem = mem };
    }

    /// Intern a cold fault edge with exact `msg` (e.g. `"attempt to index a nil value (local 'r') at "`)
    /// and source `line`. Deduplicates identical (msg, line) pairs.
    pub fn add(self: *FaultTable, a: *A, msg: []const u8, line: u32) !L {
        for (self.items.items) |it| {
            if (it.line == line and std.mem.eql(u8, it.msg, msg)) return it.label;
        }
        const label = try a.label();
        try self.items.append(self.mem, .{ .label = label, .msg = msg, .line = line });
        return label;
    }

    pub fn emit(self: *const FaultTable, a: *A, l: cli.Labels, print: rt.Labels, path_len: usize, where: L) !void {
        for (self.items.items) |it| {
            const text = try a.label();
            a.bind(it.label);
            try a.movRegImm32(.r11, it.line);
            try a.push(.r11);
            try rt.call(a, print.flush);
            try cli.span(a, l.error_path, cli.prefix.len);
            try rt.call(a, l.write);
            try cli.span(a, text, it.msg.len);
            try rt.call(a, l.write);
            try a.jmp(where);
            a.bind(text);
            try rt.raw(a, it.msg);
        }
        _ = path_len;
    }
};
