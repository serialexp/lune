//! JSON is a deterministic core library. Both natives capture the same two
//! frozen tables as ordinary native upvalues, not lookups through mutable
//! globals. GC and keyframes therefore preserve identity even for a saved
//! function after the program has discarded the module.
const std = @import("std");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const Value = @import("../value.zig").Value;
const Table = @import("../table.zig").Table;
const decoder = @import("json_decode.zig");
const encoder = @import("json_encode.zig");

const markers = [_][]const u8{ "null", "empty_array" };

pub fn install(vm: *interp.Vm) interp.Error!void {
    const module = try vm.getOrCreateModuleTable("json");
    var bound: [markers.len]Value = undefined;
    for (markers, &bound) |name, *slot| {
        const marker = try vm.heap.newTable();
        marker.header.flags.readonly = true;
        slot.* = Value.heap(&marker.header);
        try module.set(vm.gpa, try vm.heap.internValue(name), slot.*);
    }
    for (natives) |row| {
        const native = module.get(try vm.heap.internValue(row.field.?));
        @memcpy(function.Native.fromHeader(native.asHeap()).bound, &bound);
    }
}

fn markersOk(bound: []const Value) bool {
    for (bound) |v| {
        if (!v.isHeap() or v.heapType() != .table) return false;
        const t = Table.fromHeader(v.asHeap());
        if (!t.isReadonly() or t.array.asize != 0 or t.hash.count() != 0 or t.metatable != null) return false;
    }
    return bound[0].asHeap() != bound[1].asHeap();
}

fn decode(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *interp.Vm = @ptrCast(@alignCast(ctx));
    if (args.len == 0) return vm.badArg(1, "string", null);
    const text = interp.strBytes(args[0]) orelse return vm.badArg(1, "string", args[0]);
    const strict = args.len > 1 and !args[1].isNil();
    if (strict) {
        const mode = interp.strBytes(args[1]) orelse return vm.badArg(2, "string", args[1]);
        if (!std.mem.eql(u8, mode, "strict")) return vm.badArgReason(2, "expected 'strict'");
    }
    const bound = vm.calledNative().bound;
    return decoder.decode(vm, text, strict, bound[0], bound[1]);
}

fn encode(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *interp.Vm = @ptrCast(@alignCast(ctx));
    if (args.len == 0) return vm.badArgReason(1, "value expected");
    const bound = vm.calledNative().bound;
    return encoder.encode(vm, args[0], bound[0], bound[1]);
}

pub const natives = [_]function.BaseNative{
    .{ .name = "json.decode", .module = "json", .field = "decode", .func = &decode, .bound = markers.len, .bound_ok = &markersOk },
    .{ .name = "json.encode", .module = "json", .field = "encode", .func = &encode, .bound = markers.len, .bound_ok = &markersOk },
};
