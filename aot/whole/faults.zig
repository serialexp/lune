//! Cold diagnostics are assembled from independent interned pieces. Branches
//! target a call followed by three rel32 references, not per-error write code.
//! The return PC points at those references. The shared handler never returns.
const std = @import("std");
const x = @import("../../src/x64.zig");
const call = @import("stream.zig").call;
const Label = x.Label;
const Key = struct { message: Label, location: Label, trace: Label };
const Site = struct { target: Label, key: Key };
const Piece = struct { label: Label, bytes: []const u8, trace: bool };
pub const Faults = struct {
    labels: std.StringHashMapUnmanaged(Label) = .empty,
    targets: std.AutoHashMapUnmanaged(Key, Label) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    sites: std.ArrayList(Site) = .empty,

    pub fn intern(f: *Faults, ctx: anytype, bytes: []const u8, trace: bool) !Label {
        const entry = try f.labels.getOrPut(ctx.arena, bytes);
        if (!entry.found_existing) {
            entry.value_ptr.* = try ctx.a.label();
            try f.pieces.append(ctx.arena, .{ .label = entry.value_ptr.*, .bytes = bytes, .trace = trace });
        }
        return entry.value_ptr.*;
    }
    pub fn add(f: *Faults, ctx: anytype, bytes: []const u8, location: []const u8, trace: []const u8) !Label {
        const key = Key{ .message = try f.intern(ctx, bytes, false), .location = try f.intern(ctx, location, false), .trace = try f.intern(ctx, trace, true) };
        const entry = try f.targets.getOrPut(ctx.arena, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = try ctx.a.label();
            try f.sites.append(ctx.arena, .{ .target = entry.value_ptr.*, .key = key });
        }
        return entry.value_ptr.*;
    }
    pub fn emit(f: Faults, ctx: anytype) !void {
        if (f.pieces.items.len == 0) return;
        const a = ctx.a;
        const handler = try a.label();
        for (f.sites.items) |s| {
            a.bind(s.target);
            try call(a, handler);
            try a.recordFixup(s.key.message);
            try a.recordFixup(s.key.location);
            try a.recordFixup(s.key.trace);
        }
        a.bind(handler);
        try a.pop(.rbx);
        try call(a, ctx.stream.flush);
        inline for (0..3) |_| try pieceAtCursor(ctx);
        try a.jmp(ctx.fail);
        try ctx.mark(.faults);
        for (f.pieces.items) |piece| {
            a.bind(piece.label);
            var size: [4]u8 = undefined;
            std.mem.writeInt(u32, &size, @intCast(piece.bytes.len), .little);
            try a.code.appendSlice(a.gpa, &size);
            try a.code.appendSlice(a.gpa, piece.bytes);
            try ctx.mark(if (piece.trace) .traces else .messages);
        }
    }
};

pub fn pieceAtCursor(ctx: anytype) !void {
    const a = ctx.a;
    try a.movRegMem32(.rsi, .rbx, 0);
    try a.movsxdRegReg(.rsi, .rsi);
    try a.addRegImm32(.rbx, 4);
    try a.addRegReg(.rsi, .rbx);
    try a.movRegMem32(.rdx, .rsi, 0);
    try a.addRegImm32(.rsi, 4);
    try a.movRegImm32(.rdi, 2);
    try call(a, ctx.stream.raw);
}
