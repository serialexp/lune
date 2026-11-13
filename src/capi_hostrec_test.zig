//! Doc 86 §9.6: while a debug session records (`capi.setRecording`, the VM
//! in record mode), every entry logs the host operations it runs as host
//! records in the effect log (`hostops.zig`, `hostrec.zig`), an
//! `MH_FN_EFFECT` function's call is logged around what the host does in
//! it, and an outermost call into a closure runs as a host entry a keyframe
//! can be taken inside. These tests record with no session attached: the
//! session's own wiring is slice 5's.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const hostrec = mahina.hostrec;
const Op = hostrec.Op;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn str(m: mh_str) []const u8 {
    return if (m.ptr) |p| p[0..m.len] else "";
}

/// A box whose VM records, with the session's record bit set.
fn recordingVm() !*capi.VmBox {
    const box = try capi.createVm(testing.allocator, .{});
    box.vm.effect_mode = .record;
    capi.setRecording(box, true);
    return box;
}

fn freeVm(box: *capi.VmBox) void {
    testing.expectEqual(Status.ok, capi.mh_vm_free(box)) catch unreachable;
}

fn eval(box: *capi.VmBox, src: []const u8, out: []mh_value) !usize {
    var n: usize = 0;
    const st = capi.mh_eval(box, s(src), s("test"), out.ptr, out.len, &n);
    if (st != .ok) {
        std.debug.print("eval failed: {s}\n", .{str(capi.mh_last_error(box))});
        return error.EvalFailed;
    }
    return n;
}

/// The host records in `box`'s log, decoded, from entry `from` on.
fn records(box: *capi.VmBox, from: usize, out: *std.ArrayList(hostrec.Record)) !void {
    const log = box.vm.effect_log;
    for (log.entries.items[from..]) |e| {
        if (e.kind != .host) continue;
        try out.append(testing.allocator, try hostrec.decode(log.bytesOf(e.result.bytes)));
    }
}

fn expectOps(box: *capi.VmBox, from: usize, want: []const Op) !void {
    var got: std.ArrayList(hostrec.Record) = .empty;
    defer got.deinit(testing.allocator);
    try records(box, from, &got);
    var ops: std.ArrayList(Op) = .empty;
    defer ops.deinit(testing.allocator);
    for (got.items) |r| try ops.append(testing.allocator, r);
    try testing.expectEqualSlices(Op, want, ops.items);
}

/// The `idx`th host record from entry `from` on.
fn recordAt(box: *capi.VmBox, from: usize, idx: usize) !hostrec.Record {
    var got: std.ArrayList(hostrec.Record) = .empty;
    defer got.deinit(testing.allocator);
    try records(box, from, &got);
    return got.items[idx];
}

/// The values of a decoded list.
fn listVals(l: hostrec.List, out: []hostrec.Val) !usize {
    var it = l.iterator();
    var n: usize = 0;
    while (try it.next()) |v| : (n += 1) out[n] = v;
    return n;
}

test "doc 86 §9.6: a recorded box logs each host operation an entry runs" {
    const box = try recordingVm();
    defer freeVm(box);

    var t: mh_value = .{};
    try testing.expectEqual(Status.ok, capi.mh_table_new(box, &t));
    var k: mh_value = .{};
    try testing.expectEqual(Status.ok, capi.mh_string_new(box, s("k"), &k));
    try testing.expectEqual(Status.ok, capi.mh_table_set(box, t, k, capi.mh_int(5)));
    try testing.expectEqual(Status.ok, capi.mh_global_set(box, s("g"), t));
    var out: [1]mh_value = undefined;
    try testing.expectEqual(@as(usize, 1), try eval(box, "return g.k + 1", &out));
    var got: i64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_value_int(out[0], &got));
    try testing.expectEqual(@as(i64, 6), got);
    var ref: u64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_ref_create(box, t, &ref));
    try testing.expectEqual(Status.ok, capi.mh_ref_free(box, ref));
    try testing.expectEqual(Status.ok, capi.mh_collect(box));

    try expectOps(box, 0, &.{
        .park_clear,      .table_new,
        .park_clear,      .intern,
        .park_clear,      .index_set_begin,
        .index_set_end,   .park_clear,
        .global_set,      .park_clear,
        .compile,         .closure,
        .call_begin,      .call_end,
        .ref_create,      .ref_free,
        .collect,
    });

    // The records carry what the operations did.
    const intern = (try recordAt(box, 0, 3)).intern;
    try testing.expectEqualStrings("k", intern.bytes);
    const kv: mahina.Value = .{ .tag = @enumFromInt(k.tag), .payload = .{ .bits = k.payload } };
    try testing.expectEqual(kv.asHeap().id, intern.id);
    const set = (try recordAt(box, 0, 8)).global_set;
    try testing.expectEqualStrings("g", set.name);
    const end = (try recordAt(box, 0, 13)).call_end;
    try testing.expectEqual(hostrec.Status.ok, end.status);
    var vals: [4]hostrec.Val = undefined;
    try testing.expectEqual(@as(usize, 1), try listVals(end.results, &vals));
    try testing.expect(vals[0].eql(.{ .tag = .int, .bits = 6 }));
}

test "doc 86 §9.6: an unrecorded box logs nothing, though its VM records" {
    const box = try recordingVm();
    defer freeVm(box);
    capi.setRecording(box, false);
    var t: mh_value = .{};
    try testing.expectEqual(Status.ok, capi.mh_table_new(box, &t));
    var out: [1]mh_value = undefined;
    _ = try eval(box, "return 1", &out);
    try expectOps(box, 0, &.{});
}

const Effect = struct {
    /// What the call saw of the host entry it runs inside.
    entry_begin: ?usize = null,
    calls: usize = 0,

    fn call(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
        _ = .{ args, nargs };
        const self: *Effect = @ptrCast(@alignCast(userdata.?));
        const box = vm.?;
        self.calls += 1;
        if (box.vm.host_entry) |e| self.entry_begin = e.begin;
        var t: mh_value = .{};
        if (capi.mh_table_new(box, &t) != .ok) return .err_runtime;
        nresults.* = 0;
        if (max_results == 0) return .ok;
        results.?[0] = capi.mh_int(42);
        nresults.* = 1;
        return .ok;
    }
};

test "doc 86 §9.6: an effect function's call is logged around what the host does in it" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{};
    try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("fx"), capi.MH_FN_EFFECT, &Effect.call, &fx, null));
    const from = box.vm.effect_log.len();
    var out: [1]mh_value = undefined;
    try testing.expectEqual(@as(usize, 1), try eval(box, "return fx(1)", &out));
    try testing.expectEqual(@as(usize, 1), fx.calls);
    // The nested entry runs inside guest code: no park clear.
    try expectOps(box, from, &.{ .park_clear, .compile, .closure, .call_begin, .host_call, .table_new, .host_return, .call_end });

    const hc = (try recordAt(box, from, 4)).host_call;
    var vals: [4]hostrec.Val = undefined;
    try testing.expectEqual(@as(usize, 1), try listVals(hc.args, &vals));
    try testing.expect(vals[0].eql(.{ .tag = .int, .bits = 1 }));
    const hr = (try recordAt(box, from, 6)).host_return;
    try testing.expectEqual(hostrec.HostOutcome.ok, hr.outcome);
    try testing.expectEqual(@as(usize, 1), try listVals(hr.results, &vals));
    try testing.expect(vals[0].eql(.{ .tag = .int, .bits = 42 }));

    // The registration was logged too, before the eval.
    var regs: std.ArrayList(hostrec.Record) = .empty;
    defer regs.deinit(testing.allocator);
    try records(box, 0, &regs);
    try testing.expectEqual(Op.register, @as(Op, regs.items[1]));
    try testing.expectEqualStrings("fx", regs.items[1].register.name);
}

test "doc 86 §9.6: a recorded outermost call into a closure runs as a host entry" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{};
    try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("fx"), capi.MH_FN_EFFECT, &Effect.call, &fx, null));
    var f: [1]mh_value = undefined;
    try testing.expectEqual(@as(usize, 1), try eval(box, "return function(x) return fx(x) + 1 end", &f));
    const from = box.vm.effect_log.len();
    var out: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.ok, capi.mh_call(box, f[0], &[_]mh_value{capi.mh_int(3)}, 1, &out, 1, &n));
    try testing.expectEqual(@as(usize, 1), n);
    var got: i64 = 0;
    try testing.expectEqual(Status.ok, capi.mh_value_int(out[0], &got));
    try testing.expectEqual(@as(i64, 43), got);
    try testing.expect(box.vm.host_entry == null);
    // The entry's `begin` is its `call_begin`'s place in the log.
    const begin = fx.entry_begin.?;
    const e = box.vm.effect_log.entries.items[begin];
    try testing.expectEqual(mahina.function.EffectKind.host, e.kind);
    try testing.expectEqual(Op.call_begin, @as(Op, try hostrec.decode(box.vm.effect_log.bytesOf(e.result.bytes))));
    try expectOps(box, from, &.{ .park_clear, .call_begin, .host_call, .table_new, .host_return, .call_end });
}

test "doc 86 §9.6: a recorded call that raises logs its status, and the VM stays usable" {
    const box = try recordingVm();
    defer freeVm(box);
    var out: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(box, s("error('boom')"), s("test"), &out, 1, &n));
    try testing.expect(std.mem.indexOf(u8, str(capi.mh_last_error(box)), "boom") != null);
    const end = (try recordAt(box, 0, 4)).call_end;
    try testing.expectEqual(hostrec.Status.raised, end.status);
    try testing.expectEqual(@as(usize, 1), try eval(box, "return 2", &out));
}

test "doc 86 §9.6: a pure function's own entries are not logged" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{};
    try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("pf"), capi.MH_FN_PURE, &Effect.call, &fx, null));
    const from = box.vm.effect_log.len();
    var out: [1]mh_value = undefined;
    _ = try eval(box, "return pf()", &out);
    try testing.expectEqual(@as(usize, 1), fx.calls);
    try expectOps(box, from, &.{ .park_clear, .compile, .closure, .call_begin, .call_end });
}

test "doc 86 §9.6: an entry whose record does not fit the log runs nothing" {
    const box = try recordingVm();
    defer freeVm(box);
    box.vm.effect_log_limit = box.vm.effect_log.encoded + 1;
    var t: mh_value = .{};
    try testing.expectEqual(Status.err_runtime, capi.mh_table_new(box, &t));
    try testing.expectEqualStrings("the debug session's effect log is full", str(capi.mh_last_error(box)));
    try expectOps(box, 0, &.{});
}
