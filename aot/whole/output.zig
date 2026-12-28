//! Ordered output effects. Local copies of immutable values never materialize.
//! Adjacent known bytes share one write; argv remains a run-time input.
const std = @import("std");
const x64 = @import("../../src/x64.zig");
const Asm = x64.Assembler;
const Piece = union(enum) { bytes: struct { start: usize, len: usize }, argument: u16 };
const limit = 1024 * 1024;

pub const Output = struct {
    gpa: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,

    pub fn deinit(self: *Output) void {
        self.data.deinit(self.gpa);
        self.pieces.deinit(self.gpa);
    }

    pub fn literal(self: *Output, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const start = self.data.items.len;
        if (bytes.len > limit - start) return error.OutputBudget;
        try self.data.appendSlice(self.gpa, bytes);
        if (self.pieces.items.len != 0) {
            const last = &self.pieces.items[self.pieces.items.len - 1];
            if (last.* == .bytes) {
                last.bytes.len += bytes.len;
                return;
            }
        }
        try self.pieces.append(self.gpa, .{ .bytes = .{ .start = start, .len = bytes.len } });
    }

    pub fn argument(self: *Output, index: u16) !void {
        if (self.pieces.items.len >= 4096) return error.OutputBudget;
        try self.pieces.append(self.gpa, .{ .argument = index });
    }

    pub fn emit(self: *const Output) ![]u8 {
        var a = Asm.init(self.gpa);
        defer a.deinit();
        try @import("startup.zig").emit(&a);
        const write = try a.label();
        const fail = try a.label();
        const literals = try self.gpa.alloc(x64.Label, self.pieces.items.len);
        defer self.gpa.free(literals);
        const missing = try a.label();
        var has_arg = false;
        for (self.pieces.items, literals) |piece, *label| {
            switch (piece) {
                .bytes => |b| {
                    label.* = try a.label();
                    try address(&a, label.*);
                    try a.movRegImm32(.rdx, @intCast(b.len));
                },
                .argument => |i| {
                    has_arg = true;
                    const absent = try a.label();
                    const scan = try a.label();
                    const ready = try a.label();
                    try a.cmpQwordMemImm32(.rsp, 0, i);
                    try a.jcc(.be, absent);
                    try a.movRegMem(.rsi, .rsp, 8 + 8 * @as(i32, i));
                    try a.movRegReg(.rdx, .rsi);
                    try a.subRegImm32(.rdx, 1);
                    a.bind(scan);
                    try a.addRegImm32(.rdx, 1);
                    try a.cmpByteMemImm(.rdx, 0, 0);
                    try a.jcc(.ne, scan);
                    try a.subRegReg(.rdx, .rsi);
                    try a.jmp(ready);
                    a.bind(absent);
                    try address(&a, missing);
                    try a.movRegImm32(.rdx, 3);
                    a.bind(ready);
                },
            }
            try a.code.append(a.gpa, 0xe8);
            try a.recordFixup(write);
        }
        try exit(&a, 0);
        if (self.pieces.items.len != 0) {
            a.bind(write);
            try a.cmpRegImm32(.rdx, 0);
            const done = try a.label();
            try a.jcc(.e, done);
            const retry = try a.label();
            a.bind(retry);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rax, 1);
            try syscall(&a);
            try a.cmpRegImm32(.rax, -4); // EINTR
            try a.jcc(.e, retry);
            try a.cmpRegImm32(.rax, 0);
            try a.jcc(.le, fail);
            try a.addRegReg(.rsi, .rax);
            try a.subRegReg(.rdx, .rax);
            try a.jcc(.ne, retry);
            a.bind(done);
            try a.ret();
            a.bind(fail);
            try exit(&a, 1);
        }
        if (has_arg) {
            a.bind(missing);
            try a.code.appendSlice(a.gpa, "nil");
        }
        for (self.pieces.items, literals) |piece, *label| {
            if (piece == .bytes) {
                a.bind(label.*);
                const b = piece.bytes;
                try a.code.appendSlice(a.gpa, self.data.items[b.start..][0..b.len]);
            }
        }
        try a.resolve();
        return a.code.toOwnedSlice(a.gpa);
    }
};

fn address(a: *Asm, label: x64.Label) !void {
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 }); // lea rsi,[rip+disp32]
    try a.recordFixup(label);
}
fn syscall(a: *Asm) !void {
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
}
fn exit(a: *Asm, status: u32) !void {
    try a.movRegImm32(.rdi, status);
    try a.movRegImm32(.rax, 60);
    try syscall(a);
}
