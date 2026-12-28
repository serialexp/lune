//! Doc 86 §9.6: a scratch VM restored from a snapshot of a recording box
//! reaches the live box's state by performing the host records logged
//! since (`hostreplay.zig`). Each test records host work with no session
//! attached, replays it in a scratch box, and compares the two VMs'
//! snapshots byte for byte, with the park and the ref table. A record the
//! scratch VM cannot follow is a divergence, reported, never a crash.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const hostreplay = mahina.hostreplay;
const keyframeser = mahina.keyframeser;
const Vm = mahina.interp.Vm;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn ok(st: Status) !void {
    try testing.expectEqual(Status.ok, st);
}

/// A box whose VM records, with the session's record bit set.
fn recordingVm() !*capi.VmBox {
    return recordingVmWith(.{});
}

fn recordingVmWith(config: capi.mh_config) !*capi.VmBox {
    const box = try capi.createVm(testing.allocator, config);
    box.vm.effect_mode = .record;
    capi.setRecording(box, true);
    return box;
}

fn freeVm(box: *capi.VmBox) void {
    testing.expectEqual(Status.ok, capi.mh_vm_free(box)) catch unreachable;
}

fn eval(box: *capi.VmBox, src: []const u8, out: []mh_value) !usize {
    var n: usize = 0;
    try ok(capi.mh_eval(box, s(src), s("test"), out.ptr, out.len, &n));
    return n;
}

/// A scratch box restored from `snap`, replaying `box`'s log from there.
const Replay = struct {
    box: *capi.VmBox,
    sc: mahina.debug.history.Scratch,
    vm: *Vm,
    host: hostreplay.Host,

    fn init(box: *capi.VmBox, snap: []const u8) !Replay {
        const sc = capi.scratchFor(box);
        const vm = try sc.restore(sc.ctx, testing.allocator, snap, .none, keyframeser.NativeRegistry.base());
        vm.shareEffectLog(box.vm.effect_log);
        vm.effect_mode = .replay;
        return .{ .box = box, .sc = sc, .vm = vm, .host = sc.host.?(sc.ctx, vm) };
    }

    fn deinit(self: *Replay) void {
        self.sc.drop(self.sc.ctx, self.vm);
    }

    /// Perform every record left: how many, or the divergence.
    fn run(self: *Replay) !union(enum) { done: usize, diverged: []const u8 } {
        var n: usize = 0;
        while (true) switch (try hostreplay.next(self.vm, self.host)) {
            .performed => n += 1,
            .exhausted => return .{ .done = n },
            .diverged => |why| return .{ .diverged = why },
        };
    }

    /// The replay performed every record, and the scratch VM is where the
    /// live one is.
    fn expectSame(self: *Replay) !void {
        switch (try self.run()) {
            .done => |n| try testing.expect(n > 0),
            .diverged => |why| {
                std.debug.print("diverged at log entry {d}: {s}\n", .{ self.vm.effect_cursor, why });
                return error.Diverged;
            },
        }
        const live = &self.box.vm;
        const gpa = testing.allocator;
        const a = try keyframeser.encodeSnapshot(gpa, live);
        defer gpa.free(a);
        const b = try keyframeser.encodeSnapshot(gpa, self.vm);
        defer gpa.free(b);
        try testing.expectEqualSlices(u8, a, b);
        try testing.expectEqual(live.parked_inline_len, self.vm.parked_inline_len);
        try testing.expectEqual(live.parked_results.items.len, self.vm.parked_results.items.len);
        try testing.expectEqual(live.host_refs.items.len, self.vm.host_refs.items.len);
        try testing.expectEqualSlices(u32, live.host_ref_free_list.items, self.vm.host_ref_free_list.items);
    }
};

/// An idle snapshot of `box`, where a replay starts.
fn snapshot(box: *capi.VmBox) ![]u8 {
    return keyframeser.encodeSnapshot(testing.allocator, &box.vm);
}

test "doc 86 §9.6: a replay performs the host's values, tables, globals, refs, metatables and iterators" {
    const box = try recordingVm();
    defer freeVm(box);
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    var t: mh_value = undefined;
    var k: mh_value = undefined;
    var v: mh_value = undefined;
    try ok(capi.mh_table_new(box, &t));
    try ok(capi.mh_string_new(box, s("name"), &k));
    try ok(capi.mh_string_new(box, s("value"), &v));
    try ok(capi.mh_table_set(box, t, k, v));
    try ok(capi.mh_table_set(box, t, capi.mh_int(1), capi.mh_int(10)));
    try ok(capi.mh_table_set(box, t, capi.mh_int(2), capi.mh_int(20)));
    var got: mh_value = undefined;
    try ok(capi.mh_table_get(box, t, k, &got));
    try ok(capi.mh_global_set(box, s("config"), t));
    try ok(capi.mh_global_get(box, s("config"), &got));

    var mt: mh_value = undefined;
    try ok(capi.mh_table_new(box, &mt));
    try ok(capi.mh_table_metatable_set(box, t, mt));
    try ok(capi.mh_table_metatable_get(box, t, &got));

    var r1: u64 = 0;
    var r2: u64 = 0;
    try ok(capi.mh_ref_create(box, t, &r1));
    try ok(capi.mh_ref_create(box, mt, &r2));
    try ok(capi.mh_ref_free(box, r1));
    // Takes the freed slot, at its next generation.
    try ok(capi.mh_ref_create(box, k, &r1));

    var it: *capi.IterBox = undefined;
    try ok(capi.mh_table_iter_new(box, t, &it));
    var done: c_int = 0;
    var pairs: usize = 0;
    while (true) {
        try ok(capi.mh_table_iter_next(box, it, &k, &v, &done));
        if (done != 0) break;
        pairs += 1;
    }
    try testing.expectEqual(@as(usize, 3), pairs);
    try ok(capi.mh_table_iter_free(box, it));
    try ok(capi.mh_collect(box));

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
}

test "doc 86 §9.6: a replay compiles and runs what the host did, failures included" {
    const box = try recordingVm();
    defer freeVm(box);
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    var out: [4]mh_value = undefined;
    _ = try eval(box,
        \\function add(a, b) return a + b, tostring(a) .. "+" .. tostring(b) end
        \\function boom(x) error("boom " .. x) end
        \\counter = { n = 0 }
        \\return 1
    , &out);
    var f: mh_value = undefined;
    try ok(capi.mh_global_get(box, s("add"), &f));
    var n: usize = 0;
    const args = [_]mh_value{ capi.mh_int(2), capi.mh_int(3) };
    try ok(capi.mh_call(box, f, &args, args.len, &out, out.len, &n));
    try testing.expectEqual(@as(usize, 2), n);
    // A call that raises, and a chunk that does not compile.
    try ok(capi.mh_global_get(box, s("boom"), &f));
    try testing.expectEqual(Status.err_runtime, capi.mh_call(box, f, &args, 1, &out, out.len, &n));
    try testing.expectEqual(Status.err_compile, capi.mh_eval(box, s("return +"), s("bad"), &out, out.len, &n));
    var script: *capi.ScriptBox = undefined;
    try ok(capi.mh_compile(box, s("counter.n = counter.n + 1 return counter.n"), s("inc"), &script));
    try ok(capi.mh_run(box, script, &out, out.len, &n));
    try ok(capi.mh_run(box, script, &out, out.len, &n));
    capi.mh_script_free(script);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
}

const Effect = struct {
    live: *capi.VmBox,
    calls: usize = 0,
    in_scratch: usize = 0,

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

/// `fetch(n)`: makes a string with the host's API, calls the guest's
/// `shape` with it, and returns what `shape` returned, plus a counter only
/// the host knows (an effect: a replay must not call it).
fn fetchFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    const e: *Effect = @ptrCast(@alignCast(userdata.?));
    const box = vm.?;
    if (box != e.live) {
        e.in_scratch += 1;
        return .err_runtime;
    }
    e.calls += 1;
    if (nargs < 1 or max_results < 2) return .err_runtime;
    var str: mh_value = undefined;
    if (capi.mh_string_new(box, s("item"), &str) != .ok) return .err_runtime;
    var shape: mh_value = undefined;
    if (capi.mh_global_get(box, s("shape"), &shape) != .ok) return .err_runtime;
    const cargs = [_]mh_value{ str, args.?[0] };
    var n: usize = 0;
    if (capi.mh_call(box, shape, &cargs, cargs.len, results.?, 1, &n) != .ok) return .err_runtime;
    results.?[1] = capi.mh_int(@intCast(e.calls * 100));
    nresults.* = 2;
    return .ok;
}

test "doc 86 §9.6: a replay does not call an effect function: it performs what the host did inside it and returns its results" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{ .live = box };
    try ok(capi.mh_register_fn(box, s("fetch"), capi.MH_FN_EFFECT, &fetchFn, &fx, &Effect.destroy));
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    var out: [2]mh_value = undefined;
    const n = try eval(box,
        \\function shape(s, i) return s .. "#" .. i end
        \\local acc = {}
        \\for i = 1, 3 do
        \\    local name, count = fetch(i)
        \\    acc[#acc + 1] = name .. "@" .. count
        \\end
        \\return table.concat(acc, ",")
    , &out);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(usize, 3), fx.calls);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
    try testing.expectEqual(@as(usize, 0), fx.in_scratch);
    try testing.expectEqual(@as(usize, 3), fx.calls);
}

/// The bytes of host record `i` of `box`'s log, to tamper with.
fn recordBytes(box: *capi.VmBox, i: usize) []u8 {
    const log = box.vm.effect_log;
    const span = log.entries.items[i].result.bytes;
    return log.bytes.items[span.start - log.byte_base ..][0..span.len];
}

test "doc 86 §9.6: a record the replay cannot follow is a divergence, not a crash" {
    const box = try recordingVm();
    defer freeVm(box);
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);
    var t: mh_value = undefined;
    try ok(capi.mh_table_new(box, &t));
    try ok(capi.mh_global_set(box, s("t"), t));
    // park_clear, table_new, park_clear, global_set.
    const log = box.vm.effect_log;
    try testing.expectEqual(@as(usize, 4), log.len());

    // A table whose id is not the one the live run got.
    const tn = recordBytes(box, 1);
    const saved = tn[tn.len - 1];
    tn[tn.len - 1] +%= 1;
    {
        var rp = try Replay.init(box, snap);
        defer rp.deinit();
        const r = try rp.run();
        try testing.expectEqualStrings("a table the host made has another id in the replay", r.diverged);
    }
    tn[tn.len - 1] = saved;

    // A global set to an object the replay does not have.
    const gs = recordBytes(box, 3);
    std.mem.writeInt(u32, gs[gs.len - 4 ..][0..4], 0xFFFF_FF00, .little);
    {
        var rp = try Replay.init(box, snap);
        defer rp.deinit();
        const r = try rp.run();
        try testing.expectEqualStrings("a host record names an object the replay does not have", r.diverged);
    }

    // A record cut short.
    log.entries.items[3].result.bytes.len -= 1;
    {
        var rp = try Replay.init(box, snap);
        defer rp.deinit();
        const r = try rp.run();
        try testing.expectEqualStrings("a host record is corrupted", r.diverged);
    }
    log.entries.items[3].result.bytes.len += 1;
}

test "doc 86 §9.6: an id a scratch collection freed is not resolved" {
    const box = try recordingVm();
    defer freeVm(box);
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);
    var t: mh_value = undefined;
    try ok(capi.mh_table_new(box, &t));
    const table_id = idOf(t);
    // The table is parked until the next idle entry clears the park, and
    // nothing else holds it: the collection frees it.
    var str: mh_value = undefined;
    try ok(capi.mh_string_new(box, s("x"), &str));
    try ok(capi.mh_collect(box));
    var r: u64 = 0;
    try ok(capi.mh_ref_create(box, capi.mh_int(1), &r));
    // Tamper: the ref holds the freed table instead of 1.
    const log = box.vm.effect_log;
    const last = log.len() - 1;
    const rb = recordBytes(box, last);
    // ref_create: op, val (tag + 8-byte int), ref.
    try testing.expectEqual(@as(u8, @intFromEnum(mahina.hostrec.Op.ref_create)), rb[0]);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    const w: mahina.hostrec.Writer = .{ .list = &bytes, .gpa = testing.allocator };
    try w.record(.{ .ref_create = .{ .val = .{ .tag = .heap_ref, .bits = table_id }, .ref = 0 } });
    try log.appendBytes(testing.allocator, .host, bytes.items);
    // Drop the original ref_create from the replay's view: it is replaced
    // by the tampered copy at the end.
    log.entries.items[last] = log.entries.items[log.len() - 1];
    log.entries.items.len -= 1;

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    const out = try rp.run();
    try testing.expectEqualStrings("a host record names an object the replay does not have", out.diverged);
}

fn idOf(v: mh_value) u32 {
    const h: *mahina.object.GcHeader = @ptrFromInt(v.payload);
    return h.id;
}

test "doc 86 §9.6: a metamethod a host table read runs reads the clock in its place in the log" {
    const clock: mahina.system.Groups = .{ .clock = true };
    const box = try recordingVmWith(.{ .system = @as(u8, @bitCast(clock)) });
    defer freeVm(box);
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);
    var out: [1]mh_value = undefined;
    _ = try eval(box,
        \\probe = setmetatable({}, { __index = function(t, k) return os.clock() end })
        \\return 0
    , &out);
    var probe: mh_value = undefined;
    try ok(capi.mh_global_get(box, s("probe"), &probe));
    var k: mh_value = undefined;
    try ok(capi.mh_string_new(box, s("now"), &k));
    var got: mh_value = undefined;
    try ok(capi.mh_table_get(box, probe, k, &got));
    try ok(capi.mh_table_get(box, probe, k, &got));
    // The clock reads sit between their table read's begin and end.
    var clocks: usize = 0;
    for (box.vm.effect_log.entries.items) |e| {
        if (e.kind == .clock) clocks += 1;
    }
    try testing.expectEqual(@as(usize, 2), clocks);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
}

/// The host side of the task test: the operations `start_op` made.
const Ops = struct {
    live: *capi.VmBox,
    refs: [4]u64 = undefined,
    n: usize = 0,
    next_open: usize = 0,
    waits: usize = 0,

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

/// `start_op()`: a new pending operation (an effect: it changes what the
/// host holds).
fn startOpFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const o: *Ops = @ptrCast(@alignCast(userdata.?));
    if (vm.? != o.live) return .err_runtime;
    var op: mh_value = undefined;
    if (capi.mh_pending_new(vm, &op) != .ok) return .err_api;
    if (capi.mh_ref_create(vm, op, &o.refs[o.n]) != .ok) return .err_api;
    o.n += 1;
    results.?[0] = op;
    nresults.* = 1;
    return .ok;
}

/// The wait: settle the oldest open operation with 20 + its index.
fn waitFn(vm: ?*capi.VmBox, userdata: ?*anyopaque) callconv(.c) Status {
    const o: *Ops = @ptrCast(@alignCast(userdata.?));
    if (vm.? != o.live) return .err_runtime;
    o.waits += 1;
    var op: mh_value = undefined;
    if (capi.mh_ref_get(vm, o.refs[o.next_open], &op) != .ok) return .err_api;
    const v = capi.mh_int(@intCast(20 + o.next_open));
    o.next_open += 1;
    return capi.mh_pending_settle(vm, op, 1, &[_]mh_value{v}, 1);
}

test "doc 86 §9.6: a replay runs the host's tasks, settles its operations and replays its wait" {
    const box = try recordingVm();
    defer freeVm(box);
    var ops: Ops = .{ .live = box };
    try ok(capi.mh_register_fn(box, s("start_op"), capi.MH_FN_EFFECT, &startOpFn, &ops, &Ops.destroy));
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    // A task that waits on an operation the host settles itself.
    var out: [2]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.waiting, capi.mh_eval(box, s("local v = await start_op() result = v + 1 return v"), s("t1"), &out, out.len, &n));
    var op: mh_value = undefined;
    try ok(capi.mh_ref_get(box, ops.refs[0], &op));
    try ok(capi.mh_pending_settle(box, op, 1, &[_]mh_value{capi.mh_int(41)}, 1));
    try ok(capi.mh_tasks_run(box));
    ops.next_open = 1;

    // With a wait, an await waits in place.
    try ok(capi.mh_set_wait_fn(box, &waitFn, &ops));
    try ok(capi.mh_eval(box, s("local a = await start_op() local b = await start_op() return a + b + result"), s("t2"), &out, out.len, &n));
    try testing.expectEqual(@as(usize, 2), ops.waits);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
    try testing.expectEqual(@as(usize, 2), ops.waits);
    for (ops.refs[0..ops.n]) |r| try ok(capi.mh_ref_free(box, r));
}

test "doc 86 §9.6: a replay runs the __close handlers of an entry that failed, and the host calls they make" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{ .live = box };
    try ok(capi.mh_register_fn(box, s("fetch"), capi.MH_FN_EFFECT, &fetchFn, &fx, &Effect.destroy));
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    var out: [2]mh_value = undefined;
    _ = try eval(box,
        \\log = {}
        \\function shape(str, i) return str .. "#" .. i end
        \\function closer(n, raise)
        \\  return setmetatable({}, { __close = function(_, e)
        \\    local name, count = fetch(n)
        \\    log[#log + 1] = name .. "@" .. count .. " " .. tostring(e)
        \\    if raise then error("close " .. n, 0) end
        \\  end })
        \\end
        \\function fail()
        \\  local a <close> = closer(1)
        \\  local b <close> = closer(2, true)
        \\  error("first", 0)
        \\end
        \\meta = setmetatable({}, { __index = fail, __newindex = fail })
        \\return 1
    , &out);
    var n: usize = 0;
    var f: mh_value = undefined;
    try ok(capi.mh_global_get(box, s("fail"), &f));
    try testing.expectEqual(Status.err_runtime, capi.mh_call(box, f, null, 0, null, 0, &n));
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(box, s("local c <close> = closer(3) fail()"), s("main"), null, 0, &n));
    try ok(capi.mh_global_get(box, s("meta"), &f));
    var got: mh_value = undefined;
    try testing.expectEqual(Status.err_runtime, capi.mh_table_get(box, f, capi.mh_int(1), &got));
    try ok(capi.mh_global_get(box, s("meta"), &f));
    try testing.expectEqual(Status.err_runtime, capi.mh_table_set(box, f, capi.mh_int(1), capi.mh_int(1)));
    // What the entry's error left behind is what the next one reads.
    _ = try eval(box, "result = table.concat(log, ',') return result", &out);
    var text: mh_str = undefined;
    try ok(capi.mh_value_str(box, out[0], &text));
    try testing.expectEqualStrings("item#2@100 first,item#1@200 close 2," ++
        "item#2@300 first,item#1@400 close 2,item#3@500 close 2," ++
        "item#2@600 first,item#1@700 close 2," ++
        "item#2@800 first,item#1@900 close 2", text.ptr.?[0..text.len]);
    try testing.expectEqual(@as(usize, 9), fx.calls);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
    try testing.expectEqual(@as(usize, 9), fx.calls);
    try testing.expectEqual(@as(usize, 0), fx.in_scratch);
}

test "doc 86 §9.6: a replay runs the __tostring of an error object an entry failed with" {
    const box = try recordingVm();
    defer freeVm(box);
    var fx: Effect = .{ .live = box };
    try ok(capi.mh_register_fn(box, s("fetch"), capi.MH_FN_EFFECT, &fetchFn, &fx, &Effect.destroy));
    const snap = try snapshot(box);
    defer testing.allocator.free(snap);

    var out: [2]mh_value = undefined;
    var n: usize = 0;
    try testing.expectEqual(Status.err_runtime, capi.mh_eval(box, s(
        \\seen = 0
        \\function shape(str, i) return str .. "#" .. i end
        \\error(setmetatable({}, { __tostring = function()
        \\  seen = seen + 1
        \\  local name, count = fetch(seen)
        \\  return name .. "@" .. count
        \\end }))
    ), s("main"), &out, out.len, &n));
    const e = capi.mh_last_error(box);
    try testing.expectEqualStrings("item#1@100", e.ptr.?[0..e.len]);
    _ = try eval(box, "return seen", &out);

    var rp = try Replay.init(box, snap);
    defer rp.deinit();
    try rp.expectSame();
    try testing.expectEqual(@as(usize, 1), fx.calls);
    try testing.expectEqual(@as(usize, 0), fx.in_scratch);
}
