//! Tests for the C-ABI embedding surface (`src/capi.zig`, doc 59).
//!
//! Everything goes through the exported `mh_*` functions exactly as a C/Rust
//! embedder would (the exports are plain Zig functions too), except VM
//! construction, which uses `capi.createVm(std.testing.allocator, …)` so the
//! leak-checking test allocator covers the whole VM + box.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const mh_value = capi.mh_value;
const mh_str = capi.mh_str;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn newVm() !*capi.VmBox {
    return capi.createVm(testing.allocator, .{});
}

fn newVmNoJit() !*capi.VmBox {
    return capi.createVm(testing.allocator, .{ .jit = 2 });
}

fn freeVm(box: *capi.VmBox) void {
    try_free(box) catch unreachable;
}

fn try_free(box: *capi.VmBox) !void {
    try testing.expectEqual(capi.mh_status.ok, capi.mh_vm_free(box));
}

fn evalOne(box: *capi.VmBox, src: []const u8) !mh_value {
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    const st = capi.mh_eval(box, s(src), s("test"), &results, 1, &n);
    if (st != .ok) {
        std.debug.print("eval failed: {s}\n", .{lastError(box)});
        return error.EvalFailed;
    }
    try testing.expectEqual(@as(usize, 1), n);
    return results[0];
}

fn lastError(box: *capi.VmBox) []const u8 {
    const e = capi.mh_last_error(box);
    if (e.ptr) |p| return p[0..e.len];
    return "";
}

fn expectInt(v: mh_value, want: i64) !void {
    var got: i64 = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_int(v, &got));
    try testing.expectEqual(want, got);
}

fn expectStrEql(box: *capi.VmBox, v: mh_value, want: []const u8) !void {
    var sv: mh_str = .{};
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_str(box, v, &sv));
    try testing.expectEqualStrings(want, sv.ptr.?[0..sv.len]);
}

test "lifecycle: create and free, no leaks" {
    const box = try newVm();
    try try_free(box);
}

test "eval: scalar arithmetic" {
    const box = try newVm();
    defer freeVm(box);
    const v = try evalOne(box, "return 1 + 2");
    try testing.expectEqual(capi.mh_type.int, capi.mh_value_type(v));
    try expectInt(v, 3);
}

test "eval: multiple results and truncation" {
    const box = try newVm();
    defer freeVm(box);
    var results: [4]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_eval(box, s("return 1, 'two', true"), s("t"), &results, 4, &n));
    try testing.expectEqual(@as(usize, 3), n);
    try expectInt(results[0], 1);
    try expectStrEql(box, results[1], "two");
    try testing.expectEqual(capi.mh_type.boolean, capi.mh_value_type(results[2]));
    // results[3] is deliberately NOT inspected: beyond *nresults the buffer is
    // undefined by contract (no O(max_results) nil-fill per call).

    // Truncation: more results than the buffer wants is fine.
    try testing.expectEqual(capi.mh_status.ok, capi.mh_eval(box, s("return 1, 2, 3"), s("t"), &results, 2, &n));
    try testing.expectEqual(@as(usize, 2), n);
}

test "eval: float accessor accepts int and float" {
    const box = try newVm();
    defer freeVm(box);
    var f: f64 = 0;
    const vi = try evalOne(box, "return 21");
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_float(vi, &f));
    try testing.expectEqual(@as(f64, 21), f);
    const vf = try evalOne(box, "return 1.5");
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_float(vf, &f));
    try testing.expectEqual(@as(f64, 1.5), f);
}

test "compile error: status + diagnostics, VM stays usable" {
    const box = try newVm();
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    const st = capi.mh_eval(box, s("return +"), s("bad"), &results, 1, &n);
    try testing.expectEqual(capi.mh_status.err_compile, st);
    try testing.expect(lastError(box).len > 0);
    // Still usable.
    const v = try evalOne(box, "return 7");
    try expectInt(v, 7);
}

test "runtime error: located message, boundary restored, VM reusable" {
    const box = try newVm();
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    const st = capi.mh_eval(box, s("error('boom')"), s("errchunk"), &results, 1, &n);
    try testing.expectEqual(capi.mh_status.err_runtime, st);
    try testing.expect(std.mem.indexOf(u8, lastError(box), "boom") != null);
    // The protected entry restored the boundary: depth 0, next eval works.
    try testing.expectEqual(@as(u32, 0), box.vm.depth);
    const v = try evalOne(box, "return 8");
    try expectInt(v, 8);
}

test "runtime error: non-error fault (indexing nil) also restores" {
    const box = try newVm();
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    const st = capi.mh_eval(box, s("local t = nil\nreturn t.x"), s("f"), &results, 1, &n);
    try testing.expectEqual(capi.mh_status.err_runtime, st);
    try testing.expect(std.mem.indexOf(u8, lastError(box), "index") != null);
    const v = try evalOne(box, "return 9");
    try expectInt(v, 9);
}

test "runtime error: last_error is the fault inside a coroutine.wrap function or a callback" {
    const box = try newVm();
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{
            .src = "local w = coroutine.wrap(function() local x = 1 + {} end)\nw()",
            .want = "t:2: t:1: attempt to perform arithmetic on a table value",
        },
        .{
            .src = "table.sort({3, 2, 1}, coroutine.wrap(function() return 1 + {} end))",
            .want = "t:1: attempt to perform arithmetic on a table value",
        },
        .{
            .src = "\ntable.sort({3, 2, 1}, function(a) return a + {} end)",
            .want = "t:2: attempt to perform arithmetic on a table value",
        },
    };
    for (cases) |c| {
        try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_eval(box, s(c.src), s("t"), &results, 1, &n));
        try testing.expectEqualStrings(c.want, lastError(box));
    }
    // And through `mh_call` of the wrap function itself, which no guest code
    // calls, so its call has no place.
    const w = try evalOne(box, "return coroutine.wrap(function() return 1 + {} end)");
    try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_call(box, w, null, 0, &results, 1, &n));
    try testing.expectEqualStrings("test:1: attempt to perform arithmetic on a table value", lastError(box));
}

test "compile once, run twice" {
    const box = try newVm();
    defer freeVm(box);
    var script: *capi.ScriptBox = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_compile(box, s("n = (n or 0) + 1\nreturn n"), s("inc"), &script));
    defer capi.mh_script_free(script);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_run(box, script, &results, 1, &n));
    try expectInt(results[0], 1);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_run(box, script, &results, 1, &n));
    try expectInt(results[0], 2);
}

test "globals: set from host, read from guest, and back" {
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_set(box, s("answer"), capi.mh_int(42)));
    const v = try evalOne(box, "return answer");
    try expectInt(v, 42);

    _ = try evalOne(box, "greeting = 'hello'\nreturn 0");
    var g: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_get(box, s("greeting"), &g));
    try expectStrEql(box, g, "hello");
}

test "strings: intern from host, round trip through guest" {
    const box = try newVm();
    defer freeVm(box);
    var sv: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("from host"), &sv));
    try testing.expectEqual(capi.mh_type.string, capi.mh_value_type(sv));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_set(box, s("hs"), sv));
    const v = try evalOne(box, "return hs .. '!'");
    try expectStrEql(box, v, "from host!");
}

test "output capture: print goes to the sink, not stdout" {
    const box = try newVm();
    defer freeVm(box);
    _ = try evalOne(box, "print('captured')\nreturn 0");
    const out = capi.mh_output(box);
    try testing.expect(std.mem.indexOf(u8, out.ptr.?[0..out.len], "captured") != null);
    capi.mh_output_clear(box);
    try testing.expectEqual(@as(usize, 0), capi.mh_output(box).len);
}

test "refs: root a guest table across an explicit collect" {
    const box = try newVm();
    defer freeVm(box);
    const tv = try evalOne(box, "return { x = 42 }");
    var ref: u64 = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_ref_create(box, tv, &ref));

    // A fresh eval clears the park; only the ref keeps the table alive now.
    _ = try evalOne(box, "return 0");
    try testing.expectEqual(capi.mh_status.ok, capi.mh_collect(box));

    var got: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_ref_get(box, ref, &got));
    var key: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("x"), &key));
    var x: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_get(box, got, key, &x));
    try expectInt(x, 42);

    try testing.expectEqual(capi.mh_status.ok, capi.mh_ref_free(box, ref));
    // Stale ref (freed slot, bumped generation) is a checked error.
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_ref_get(box, ref, &got));
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_ref_free(box, ref));
}

test "parked results survive a collect (the park is a root)" {
    const box = try newVm();
    defer freeVm(box);
    const tv = try evalOne(box, "return { y = 7 }");
    // No ref taken: only the park roots the table. mh_collect is
    // deliberately non-clearing.
    try testing.expectEqual(capi.mh_status.ok, capi.mh_collect(box));
    var key: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("y"), &key));
    var y: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_get(box, tv, key, &y));
    try expectInt(y, 7);
}

test "tables: new/set/get/len/metatable from the host" {
    const box = try newVm();
    defer freeVm(box);
    var t: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_new(box, &t));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_set(box, t, capi.mh_int(1), capi.mh_int(10)));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_set(box, t, capi.mh_int(2), capi.mh_int(20)));
    var len: i64 = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_len(box, t, &len));
    try testing.expectEqual(@as(i64, 2), len);

    // Metatable with __index via a second table.
    var mt: mh_value = undefined;
    var idx: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_new(box, &mt));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_new(box, &idx));
    var k_index: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("__index"), &k_index));
    var k_fall: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("fallback"), &k_fall));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_set(box, idx, k_fall, capi.mh_int(99)));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_set(box, mt, k_index, idx));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_metatable_set(box, t, mt));

    var got_mt: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_metatable_get(box, t, &got_mt));
    try testing.expectEqual(capi.mh_type.table, capi.mh_value_type(got_mt));

    // __index-aware get through the C API.
    var fb: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_get(box, t, k_fall, &fb));
    try expectInt(fb, 99);
}

test "table iteration: deterministic order, O(1) steps" {
    const box = try newVm();
    defer freeVm(box);
    const tv = try evalOne(box, "return { 10, 20, 30, b = 2, a = 1 }");
    var it: *capi.IterBox = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_iter_new(box, tv, &it));
    defer _ = capi.mh_table_iter_free(box, it);

    // Array part first (ascending, exact), then the two hash keys in the
    // canonical (deterministic, but not humanly obvious) order.
    var vals: [5]i64 = undefined;
    var step: usize = 0;
    while (true) {
        var k: mh_value = undefined;
        var v: mh_value = undefined;
        var done: c_int = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_table_iter_next(box, it, &k, &v, &done));
        if (done != 0) break;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_value_int(v, &vals[step]));
        step += 1;
    }
    try testing.expectEqual(@as(usize, 5), step);
    try testing.expectEqualSlices(i64, &.{ 10, 20, 30 }, vals[0..3]);
    try testing.expect((vals[3] == 1 and vals[4] == 2) or (vals[3] == 2 and vals[4] == 1));

    // Determinism: a second pass yields the identical order.
    var it2: *capi.IterBox = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_table_iter_new(box, tv, &it2));
    defer _ = capi.mh_table_iter_free(box, it2);
    var step2: usize = 0;
    while (true) {
        var k: mh_value = undefined;
        var v: mh_value = undefined;
        var done: c_int = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_table_iter_next(box, it2, &k, &v, &done));
        if (done != 0) break;
        var got: i64 = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_value_int(v, &got));
        try testing.expectEqual(vals[step2], got);
        step2 += 1;
    }
    try testing.expectEqual(@as(usize, 5), step2);
}

test "mh_call: call a guest function from the host" {
    const box = try newVm();
    defer freeVm(box);
    const f = try evalOne(box, "return function(a, b) return a * b, a + b end");
    var results: [2]mh_value = undefined;
    var n: usize = 0;
    const args = [_]mh_value{ capi.mh_int(6), capi.mh_int(7) };
    try testing.expectEqual(capi.mh_status.ok, capi.mh_call(box, f, &args, 2, &results, 2, &n));
    try testing.expectEqual(@as(usize, 2), n);
    try expectInt(results[0], 42);
    try expectInt(results[1], 13);
}

test "mh_call: guest fault during call restores the boundary" {
    const box = try newVm();
    defer freeVm(box);
    const f = try evalOne(box, "return function() error('called-boom') end");
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_call(box, f, null, 0, &results, 1, &n));
    try testing.expect(std.mem.indexOf(u8, lastError(box), "called-boom") != null);
    try testing.expectEqual(@as(u32, 0), box.vm.depth);
    const v = try evalOne(box, "return 5");
    try expectInt(v, 5);
}

test "mh_call: a builtin the host calls directly reports the value it raised" {
    const box = try newVm();
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    var err_fn: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_get(box, s("error"), &err_fn));
    var msg: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("bare-boom"), &msg));
    // No frame is on the stack: the message is the value, with no location.
    try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_call(box, err_fn, (&msg)[0..1], 1, &results, 1, &n));
    try testing.expectEqualStrings("bare-boom", lastError(box));
    var assert_fn: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_get(box, s("assert"), &assert_fn));
    const args = [_]mh_value{ capi.mh_bool(0), msg };
    try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_call(box, assert_fn, &args, 2, &results, 1, &n));
    try testing.expectEqualStrings("bare-boom", lastError(box));
    try expectInt(try evalOne(box, "return 5"), 5);
}

// --- host functions --------------------------------------------------------

const AddCtx = struct {
    calls: usize = 0,
    destroyed: bool = false,
};

fn hostAdd(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = vm;
    const ctx: *AddCtx = @ptrCast(@alignCast(userdata.?));
    ctx.calls += 1;
    if (nargs < 2 or max_results < 1) return .err_api;
    var a: i64 = 0;
    var b: i64 = 0;
    if (capi.mh_value_int(args.?[0], &a) != .ok) return .err_api;
    if (capi.mh_value_int(args.?[1], &b) != .ok) return .err_api;
    results.?[0] = capi.mh_int(a + b);
    nresults.* = 1;
    return .ok;
}

fn hostDestroy(userdata: ?*anyopaque) callconv(.c) void {
    const ctx: *AddCtx = @ptrCast(@alignCast(userdata.?));
    ctx.destroyed = true;
}

test "host fn: register, call from guest, destructor at vm free" {
    var ctx: AddCtx = .{};
    {
        const box = try newVm();
        defer freeVm(box);
        try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("add"), 0, &hostAdd, &ctx, &hostDestroy));
        const v = try evalOne(box, "return add(2, 3)");
        try expectInt(v, 5);
        try testing.expectEqual(@as(usize, 1), ctx.calls);
        try testing.expect(!ctx.destroyed);
    }
    try testing.expect(ctx.destroyed);
}

test "host fn: module.field registration" {
    var ctx: AddCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("mymod.add"), 0, &hostAdd, &ctx, null));
    const v = try evalOne(box, "return mymod.add(20, 22)");
    try expectInt(v, 42);
}

test "host fn: guest dropping the last reference runs the destructor at GC" {
    var ctx: AddCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("temp"), 0, &hostAdd, &ctx, &hostDestroy));
    _ = try evalOne(box, "temp = nil\nreturn 0");
    try testing.expect(!ctx.destroyed);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_collect(box));
    try testing.expect(ctx.destroyed);
}

test "host fn: name collisions with builtins are rejected" {
    var ctx: AddCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_register_fn(box, s("print"), 0, &hostAdd, &ctx, null));
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_register_fn(box, s("string.format"), 0, &hostAdd, &ctx, null));
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_register_fn(box, s("string"), 0, &hostAdd, &ctx, null));
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_register_fn(box, s("a.b.c"), 0, &hostAdd, &ctx, null));
}

test "host fn: flags are one of MH_FN_PURE, MH_FN_EFFECT or 0 (doc 86 §9.6)" {
    var ctx: AddCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    for ([_]u32{ capi.MH_FN_PURE | capi.MH_FN_EFFECT, 4, 0x8000_0000, capi.MH_FN_PURE | 8 }) |bad| {
        try testing.expectEqual(capi.mh_status.err_api, capi.mh_register_fn(box, s("f"), bad, &hostAdd, &ctx, &hostDestroy));
        // A refused registration takes no slot and keeps no userdata.
        try testing.expectEqual(@as(usize, 0), box.registrations.slots.items.len);
        try testing.expect(!ctx.destroyed);
    }
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("p"), capi.MH_FN_PURE, &hostAdd, &ctx, null));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("e"), capi.MH_FN_EFFECT, &hostAdd, &ctx, null));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("n"), 0, &hostAdd, &ctx, null));
    try testing.expectEqual(mahina.function.HostKind.pure, box.registrations.get(0).?.kind);
    try testing.expectEqual(mahina.function.HostKind.effect, box.registrations.get(1).?.kind);
    try testing.expectEqual(mahina.function.HostKind.plain, box.registrations.get(2).?.kind);
    try expectInt(try evalOne(box, "return p(1, 2) + e(3, 4) + n(5, 6)"), 21);
}

test "host fn: each registration has its own id, and a freed slot comes back under a new generation" {
    var first: AddCtx = .{};
    var second: AddCtx = .{};
    var third: AddCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("f"), 0, &hostAdd, &first, &hostDestroy));
    // Registering the name again replaces the global; until a collection
    // sweeps the old Native, both registrations are alive under one name.
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("f"), 0, &hostAdd, &second, &hostDestroy));
    try testing.expectEqual(@as(usize, 2), box.registrations.slots.items.len);
    const old = box.registrations.get(0).?;
    const new = box.registrations.get(1).?;
    try testing.expect(old.id != new.id);
    try testing.expectEqualStrings(old.name, new.name);

    try testing.expectEqual(capi.mh_status.ok, capi.mh_collect(box));
    try testing.expect(first.destroyed and !second.destroyed);
    try testing.expectEqual(@as(?*capi.Registration, null), box.registrations.get(0));

    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("g"), 0, &hostAdd, &third, &hostDestroy));
    try testing.expectEqual(@as(usize, 2), box.registrations.slots.items.len);
    const reused = box.registrations.get(@as(u64, 1) << 32).?;
    try testing.expectEqualStrings("g", reused.name);
    // The old id stays dead: it never names the slot's new registration.
    try testing.expectEqual(@as(?*capi.Registration, null), box.registrations.get(0));
    try expectInt(try evalOne(box, "return f(1, 2) + g(3, 4)"), 10);
}

fn hostFail(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = userdata;
    _ = args;
    _ = nargs;
    _ = results;
    _ = max_results;
    nresults.* = 0;
    capi.mh_error_set(vm.?, s("host says no"));
    return .err_runtime;
}

test "host fn: failure surfaces as a catchable located guest error" {
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("fail"), 0, &hostFail, null, null));
    var results: [2]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_eval(box, s("local ok, e = pcall(fail)\nreturn ok, e"), s("p"), &results, 2, &n));
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(@as(c_int, 0), capi.mh_value_truthy(results[0]));
    var es: mh_str = .{};
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_str(box, results[1], &es));
    try testing.expect(std.mem.indexOf(u8, es.ptr.?[0..es.len], "host says no") != null);

    // Uncaught, the same failure exits the C entry as a runtime error.
    try testing.expectEqual(capi.mh_status.err_runtime, capi.mh_eval(box, s("fail()"), s("p2"), &results, 0, &n));
    try testing.expect(std.mem.indexOf(u8, lastError(box), "host says no") != null);
}

fn hostWideTrue(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = vm;
    _ = userdata;
    _ = args;
    _ = nargs;
    if (max_results < 1) return .err_api;
    results.?[0] = .{ .tag = 1, .payload = 11 }; // a boolean that isn't 0 or 1
    nresults.* = 1;
    return .ok;
}

test "host fn: returning a boolean that isn't 0 or 1 is a catchable error, and the VM stays usable" {
    // Doc 62 §3.5: host results pass `fromC`, so a hand-filled boolean never
    // becomes guest state (table keys hash and match by raw bits).
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("wide"), 0, &hostWideTrue, null, null));
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_eval(box, s("return (pcall(wide))"), s("p"), &results, 1, &n));
    try testing.expectEqual(@as(c_int, 0), capi.mh_value_truthy(results[0]));
    try testing.expect(capi.mh_eval(box, s("return wide()"), s("p2"), &results, 1, &n) != .ok);
    try expectInt(try evalOne(box, "local t = {[true] = 5} return t[true]"), 5);
}

const ReentryCtx = struct {
    vm_free_status: capi.mh_status = .ok,
};

fn hostReenter(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    const ctx: *ReentryCtx = @ptrCast(@alignCast(userdata.?));
    if (nargs < 1 or max_results < 1) return .err_api;
    // Freeing the VM mid-callback must be refused.
    ctx.vm_free_status = capi.mh_vm_free(vm);
    // Call the guest function we were handed, doubling its result.
    var inner: [1]mh_value = undefined;
    var n: usize = 0;
    const call_args = [_]mh_value{capi.mh_int(21)};
    if (capi.mh_call(vm, args.?[0], &call_args, 1, &inner, 1, &n) != .ok) return .err_runtime;
    var x: i64 = 0;
    if (capi.mh_value_int(inner[0], &x) != .ok) return .err_api;
    results.?[0] = capi.mh_int(x);
    nresults.* = 1;
    return .ok;
}

test "host fn: reentrant mh_call from inside a callback; vm_free refused" {
    var ctx: ReentryCtx = .{};
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("twice"), 0, &hostReenter, &ctx, null));
    const v = try evalOne(box, "return twice(function(x) return x * 2 end)");
    try expectInt(v, 42);
    try testing.expectEqual(capi.mh_status.err_api, ctx.vm_free_status);
}

/// Writes its arguments back reversed, one result at a time, reading each
/// argument only when it is needed. A host is entitled to do that: `args`
/// and `results` never alias (mahina.h), so a write to `results[i]` must not
/// change any `args[j]`.
fn hostReverse(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = vm;
    _ = userdata;
    const n = @min(nargs, max_results);
    var i: usize = 0;
    while (i < n) : (i += 1) results.?[i] = args.?[nargs - 1 - i];
    nresults.* = n;
    return .ok;
}

test "host fn: args and results don't alias when called through pcall, xpcall or __call" {
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("rev"), 0, &hostReverse, null, null));
    try expectInt(try evalOne(box,
        \\local function same(a, b, c, d, e, f)
        \\  return a == b and c == d and e == f
        \\end
        \\local bad = 0
        \\local ok, x, y, z = pcall(rev, 1, 2, 3)
        \\if not (ok and same(x, 3, y, 2, z, 1)) then bad = bad + 1 end
        \\ok, x, y, z = xpcall(rev, print, 1, 2, 3)
        \\if not (ok and same(x, 3, y, 2, z, 1)) then bad = bad + 10 end
        \\local obj = setmetatable({}, {__call = rev})
        \\local p, q, r, o = obj(1, 2, 3)
        \\if not (same(p, 3, q, 2, r, 1) and o == obj) then bad = bad + 100 end
        \\-- Every result wanted: the results go on as call arguments.
        \\local function all4(a, b, c, d, n) return n == 4 and same(a, 3, b, 2, c, 1) and d end
        \\local function count(...) return select('#', ...), ... end
        \\local function chk(n, a, b, c, d) return all4(a, b, c, d, n) end
        \\if chk(count(obj(1, 2, 3))) ~= obj then bad = bad + 1000 end
        \\local function chkp(n, ok2, a, b, c) return n == 4 and ok2 and same(a, 3, b, 2, c, 1) end
        \\if not chkp(count(pcall(rev, 1, 2, 3))) then bad = bad + 10000 end
        \\return bad
    ), 0);
}

const fill_count = 64;

/// Writes `fill_count` results, then calls back into the guest (`args[0]`),
/// and only then reports them. Nothing the nested call does may change a
/// result the host already wrote.
fn hostFillThenCall(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = userdata;
    if (nargs < 1 or max_results < fill_count) {
        capi.mh_error_set(vm, s("fillcall: too few results allowed"));
        return .err_api;
    }
    var i: usize = 0;
    while (i < fill_count) : (i += 1) results.?[i] = capi.mh_int(@intCast(1000 + i));
    var inner: [1]mh_value = undefined;
    var n: usize = 0;
    if (capi.mh_call(vm, args.?[0], null, 0, &inner, 1, &n) != .ok) {
        capi.mh_error_set(vm, s("fillcall: nested mh_call failed"));
        return .err_runtime;
    }
    nresults.* = fill_count;
    return .ok;
}

test "host fn: results already written survive a nested mh_call" {
    const box = try newVm();
    defer freeVm(box);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("fillcall"), 0, &hostFillThenCall, null, null));
    // `check(fillcall(g))` wants every result, so the host's buffer reaches
    // past the caller's window, where `g`'s frame and its native calls land.
    try expectInt(try evalOne(box,
        \\local function g()
        \\  local s = 0
        \\  for i = 1, 20 do
        \\    s = s + select('#', i, i, i, i, i, i, i, i) + #tostring(i)
        \\    s = s + #string.format("%d %d %d %d", i, i, i, i)
        \\  end
        \\  return s
        \\end
        \\local function check(...)
        \\  local bad = 0
        \\  if select('#', ...) ~= 64 then bad = 1000 end
        \\  for i = 1, 64 do
        \\    if select(i, ...) ~= 999 + i then bad = bad + 1 end
        \\  end
        \\  return bad
        \\end
        \\return check(fillcall(g))
    ), 0);
}

test "bad values from C are rejected, not trusted" {
    const box = try newVm();
    defer freeVm(box);
    // Garbage tag byte.
    const garbage: mh_value = .{ .tag = 200, .payload = 0xdeadbeef };
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_global_set(box, s("g"), garbage));
    // heap_ref with a null pointer.
    const nullref: mh_value = .{ .tag = 4, .payload = 0 };
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_global_set(box, s("g"), nullref));
    // A boolean whose payload isn't 0 or 1: the VM hashes table keys by raw
    // bits, so it would be a different key from `mh_bool(1)` (doc 62 §3.3).
    const wide_true: mh_value = .{ .tag = 1, .payload = 11 };
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_global_set(box, s("g"), wide_true));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_set(box, s("g"), capi.mh_bool(7)));
    var b: c_int = 0;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_bool(try evalOne(box, "return g"), &b));
    try testing.expectEqual(@as(c_int, 1), b);
    // Wrong-type accessors.
    var i: i64 = 0;
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_value_int(capi.mh_float(1.5), &i));
}

test "scripts are VM-checked" {
    const box_a = try newVm();
    defer freeVm(box_a);
    const box_b = try newVm();
    defer freeVm(box_b);
    var script: *capi.ScriptBox = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_compile(box_a, s("return 1"), s("x"), &script));
    defer capi.mh_script_free(script);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_run(box_b, script, &results, 1, &n));
}

test "jit on: a hot guest loop runs correctly through the embedding API" {
    const box = try newVm(); // default config = JIT on
    defer freeVm(box);
    const v = try evalOne(box,
        \\local sum = 0
        \\for i = 1, 200000 do sum = sum + i end
        \\return sum
    );
    try expectInt(v, 20000100000);
}

test "mem stats reflect VM allocation" {
    const box = try newVm();
    defer freeVm(box);
    var stats: capi.mh_mem_stats = .{};
    try testing.expectEqual(capi.mh_status.ok, capi.mh_mem_stats_get(box, &stats));
    try testing.expect(stats.live_bytes > 0);
    try testing.expect(stats.live_allocations > 0);
}

/// Calls the guest function it is handed, which exits, and returns `ok`
/// regardless: the exit must still end the call that called it.
fn hostCallExiting(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    _ = results;
    _ = max_results;
    const inner_status: *capi.mh_status = @ptrCast(@alignCast(userdata.?));
    if (nargs < 1) return .err_api;
    var n: usize = 0;
    inner_status.* = capi.mh_call(vm, args.?[0], null, 0, null, 0, &n);
    nresults.* = 0;
    return .ok;
}

test "[REQ-83.7] [REQ-83.8] [REQ-57.3] os.exit: MH_EXIT with the status, the VM restored and reusable, and an exit inside a callback ends its caller" {
    const env: c_uint = @as(u8, @bitCast(mahina.system.Groups{ .env = true }));
    const box = try capi.createVm(testing.allocator, .{ .system = env });
    defer freeVm(box);
    var results: [1]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(capi.mh_status.exit, capi.mh_eval(box, s("local t = {} pcall(os.exit, 5) return 1"), s("x"), &results, 1, &n));
    try testing.expectEqual(@as(c_int, 5), capi.mh_exit_status(box));
    try expectInt(try evalOne(box, "return 7"), 7);

    var inner: capi.mh_status = .ok;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("callit"), 0, &hostCallExiting, &inner, null));
    try testing.expectEqual(capi.mh_status.exit, capi.mh_eval(box, s(
        \\print(pcall(callit, function() os.exit(false) end))
        \\print("not reached")
    ), s("y"), &results, 1, &n));
    try testing.expectEqual(capi.mh_status.exit, inner);
    try testing.expectEqual(@as(c_int, 1), capi.mh_exit_status(box));
    const out = capi.mh_output(box);
    try testing.expectEqual(@as(usize, 0), out.len);
    try expectInt(try evalOne(box, "return 8"), 8);

    // The host calls the registered native itself: its callback's guest
    // call is at depth 0, yet still nested in the host's own entry, so the
    // exit must end that entry too.
    var callit: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_get(box, s("callit"), &callit));
    var exiting: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_eval(box, s("return function() os.exit(9) end"), s("z"), (&exiting)[0..1], 1, &n));
    inner = .ok;
    try testing.expectEqual(capi.mh_status.exit, capi.mh_call(box, callit, (&exiting)[0..1], 1, &results, 1, &n));
    try testing.expectEqual(capi.mh_status.exit, inner);
    try testing.expectEqual(@as(c_int, 9), capi.mh_exit_status(box));
    try expectInt(try evalOne(box, "return 10"), 10);

    // Without the environment group there is no `os.exit` at all.
    const plain = try newVm();
    defer freeVm(plain);
    try expectInt(try evalOne(plain, "return os.exit == nil and 1 or 0"), 1);
}

const CapiPkgCtx = struct {
    box: *capi.VmBox,
    fail_on: ?[]const u8 = null,
};

fn capiTestPkgRead(userdata: ?*anyopaque, shown_name: capi.mh_str, out: *capi.mh_str) callconv(.c) c_int {
    const ctx: *CapiPkgCtx = @ptrCast(@alignCast(userdata.?));
    const name = if (shown_name.ptr) |p| p[0..shown_name.len] else "";
    if (ctx.fail_on) |target| {
        if (std.mem.eql(u8, name, target)) {
            capi.mh_error_set(ctx.box, s("host reader boom"));
            return -1;
        }
    }
    if (std.mem.eql(u8, name, "acme/lib@1.0.0/init.mah")) {
        out.* = s("return { h = require('helper'), fn_req = function() return require('helper') end }");
        return 1;
    }
    if (std.mem.eql(u8, name, "acme/lib@1.0.0/helper.mah")) {
        out.* = s("return 'FROM_PKG_HELPER'");
        return 1;
    }
    if (std.mem.eql(u8, name, "proj.mah")) {
        out.* = s("return 'FROM_PROJ_ROOT'");
        return 1;
    }
    return 0;
}

fn hostInvokeCallback(vm: ?*capi.VmBox, _: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) capi.mh_status {
    if (nargs < 1) return .err_api;
    return capi.mh_call(vm, args.?[0], null, 0, results, max_results, nresults);
}

test "capi: mh_set_packages once-only lifecycle, reader error propagation, and C host callback callers" {
    const box = try newVm();
    defer freeVm(box);

    // NULL map is refused (no clearing).
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_set_packages(box, null, null, null));

    const proj_deps = [_]capi.mh_pkg_dep{.{ .key = s("lib"), .owner = 1 }};
    const owners = [_]capi.mh_pkg_owner{
        .{ .kind = .project, .key_prefix = s(""), .shown_prefix = s(""), .deps = &proj_deps, .ndeps = proj_deps.len },
        .{ .kind = .registry, .key_prefix = s("acme/lib"), .shown_prefix = s("acme/lib@1.0.0"), .deps = null, .ndeps = 0 },
    };
    const map: capi.mh_pkg_map = .{ .has_project_root = 1, .owners = &owners, .nowners = owners.len };
    var ctx: CapiPkgCtx = .{ .box = box };

    try testing.expectEqual(capi.mh_status.ok, capi.mh_set_packages(box, &map, &capiTestPkgRead, &ctx));

    // Second call (and NULL call) refused once set.
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_set_packages(box, &map, &capiTestPkgRead, &ctx));
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_set_packages(box, null, null, null));

    // Register a C host callback that invokes its guest argument via `mh_call`.
    try testing.expectEqual(capi.mh_status.ok, capi.mh_register_fn(box, s("c_invoke"), 0, &hostInvokeCallback, null, null));

    // Normal require + package calling require through a C host callback (preserves package owner!).
    var res: [2]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(
        capi.mh_status.ok,
        capi.mh_eval(
            box,
            s("local m = require('lib'); local r = c_invoke(m.fn_req); local p = require('proj.mah'); return r .. '|' .. p"),
            s("main.mah"),
            &res,
            res.len,
            &n,
        ),
    );
    try testing.expectEqual(@as(usize, 1), n);
    var out_str: capi.mh_str = .{};
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_str(box, res[0], &out_str));
    try testing.expectEqualStrings("FROM_PKG_HELPER|FROM_PROJ_ROOT", out_str.ptr.?[0..out_str.len]);

    // Direct C `mh_call` of `require("proj.mah")` (no mahina frame on stack) defaults to project owner 0.
    var req_fn: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_global_get(box, s("require"), &req_fn));
    var arg0: mh_value = undefined;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_string_new(box, s("proj.mah"), &arg0));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_call(box, req_fn, (&arg0)[0..1], 1, &res, res.len, &n));
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_str(box, res[0], &out_str));
    try testing.expectEqualStrings("FROM_PROJ_ROOT", out_str.ptr.?[0..out_str.len]);

    // Reader returning < 0 + mh_error_set raises a catchable runtime error (not "no file").
    ctx.fail_on = "acme/lib@1.0.0/boom.mah";
    try testing.expectEqual(
        capi.mh_status.ok,
        capi.mh_eval(box, s("local ok, err = pcall(require, 'lib.boom'); return ok, err"), s("err.mah"), &res, res.len, &n),
    );
    try testing.expectEqual(@as(usize, 2), n);
    var ok_b: c_int = 1;
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_bool(res[0], &ok_b));
    try testing.expectEqual(@as(c_int, 0), ok_b);
    try testing.expectEqual(capi.mh_status.ok, capi.mh_value_str(box, res[1], &out_str));
    try testing.expect(std.mem.indexOf(u8, out_str.ptr.?[0..out_str.len], "host reader boom") != null);

    // Setting a package map AFTER guest code has run on a fresh VM is refused with MH_ERR_API.
    const box2 = try newVm();
    defer freeVm(box2);
    _ = try evalOne(box2, "return 1");
    try testing.expectEqual(capi.mh_status.err_api, capi.mh_set_packages(box2, &map, &capiTestPkgRead, &ctx));
}

test "doc 93: C API system groups gate fs and os.cpu_count while math.rng is always installed" {
    // MH_SYSTEM_NONE: fs == nil, os.cpu_count == nil, math.rng is always present and deterministic.
    {
        const box = try capi.createVm(testing.allocator, .{ .system = 0 });
        defer freeVm(box);
        const v = try evalOne(box,
            \\local r1 = math.rng("seed")
            \\local r2 = math.rng("seed")
            \\return (fs == nil) and (os.cpu_count == nil) and (type(math.rng) == "function") and (type(r1) == "userdata") and (r1:next_u64() == r2:next_u64())
        );
        var b: c_int = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_value_bool(v, &b));
        try testing.expectEqual(@as(c_int, 1), b);
    }

    // MH_SYSTEM_FILES (bit 0 = 1): fs is installed and require("fs") == fs; os.cpu_count still nil.
    {
        const box = try capi.createVm(testing.allocator, .{ .system = 1 });
        defer freeVm(box);
        const v = try evalOne(box,
            \\return (type(fs) == "table") and (type(fs.stat) == "function") and (require("fs") == fs) and (os.cpu_count == nil)
        );
        var b: c_int = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_value_bool(v, &b));
        try testing.expectEqual(@as(c_int, 1), b);
    }

    // MH_SYSTEM_ENV (bit 2 = 4): os.cpu_count() >= 1; fs still nil.
    {
        const box = try capi.createVm(testing.allocator, .{ .system = 4 });
        defer freeVm(box);
        const v = try evalOne(box,
            \\return (fs == nil) and (type(os.cpu_count) == "function") and (os.cpu_count() >= 1)
        );
        var b: c_int = 0;
        try testing.expectEqual(capi.mh_status.ok, capi.mh_value_bool(v, &b));
        try testing.expectEqual(@as(c_int, 1), b);
    }
}
