//! Doc 89 §6.18 G7. Guest effects are the oracle; the probe proves that
//! the specific glue guard, not the loop exit that entered the glue, fired.
const std = @import("std");
const testing = std.testing;
const bytecode = @import("bytecode.zig");
const interp = @import("interp.zig");
const io = @import("io.zig");
const util = @import("interp_testutil.zig");
const nativegen = @import("nativegen.zig");
const exit_attach = @import("trace_exit_attach.zig");

// The probe is populated only in runtime-safety builds; every build still
// runs the guest-output matrix.
const Motion = enum { branch, pending_call, for_entry, for_continue };
const Site = struct {
    anchor: []const u8,
    leaf: []const u8,
    line: []const u8,
    pops: u8,
    pushes: u8,
    terminal_pops: u8,
    terminal_pushes: u8,
    stores: usize = 0,
    motion: Motion = .branch,
    finish_phase: ?u1 = null,
    dynamic_first_pop: bool = false,
    non_maskable: bool = false,
    caller_upvalue: bool = false,
    same_proto: bool = false,
};

fn sourceLine(source: []const u8, line: []const u8) u32 {
    const pos = std.mem.indexOf(u8, source, line) orelse unreachable;
    var n: u32 = 1;
    for (source[0..pos]) |b| n += @intFromBool(b == '\n');
    return n;
}

fn expectFiring(vm: *interp.Vm, mode: util.TraceMode, source: []const u8, want: Site) !void {
    const line = sourceLine(source, want.line);
    for (vm.trace.glue_probe.sites()) |s| {
        if (s.snap == 0 or s.visits == 0 or s.pops != want.pops or s.pushes != want.pushes) continue;
        if (!std.mem.eql(u8, s.proto.name, want.leaf)) continue;
        const owner = vm.trace.traceById(s.owner) orelse continue;
        const code = &owner.code;
        if (!std.mem.eql(u8, code.anchor.proto.name, want.anchor)) continue;
        const gm = code.glue orelse continue;
        if (gm.pop_count != want.terminal_pops or gm.push_count != want.terminal_pushes) continue;
        const prov = code.provAt(s.exit) orelse continue;
        const g = switch (prov) {
            .guard => |guard| guard,
            .link_terminal => continue,
        };
        if (g.source_proto_id != s.proto.id or g.source_pc >= s.proto.spans.len or s.proto.spans[g.source_pc].line != line) continue;
        const ins = code.instrs[s.exit];
        const source_op = s.proto.code[g.source_pc];
        switch (want.motion) {
            .branch => if (g.role != .branch_cond) continue,
            .pending_call => if (g.role != .callee_identity or source_op.op != .call or source_op.b != bytecode.all_results) continue,
            .for_entry => if (g.role != .for_entry or source_op.op != .for_prep) continue,
            .for_continue => if (g.role != .loop_done or source_op.op != .for_loop or ins.op != .guard_false) continue,
        }

        try testing.expectEqual(.committed, code.deopt_mode);
        try testing.expectEqual(ins.snap, s.snap);
        try testing.expect(exit_attach.exitRestoresRecord(code, s.exit));
        const rec = code.exit_snapshots[s.snap - 1];
        try testing.expectEqual(want.pops, rec.pops);
        try testing.expectEqual(want.pushes, rec.frames_len);
        try testing.expectEqual(s.proto, rec.leaf(code).proto);
        try testing.expectEqual(s.pc, rec.resume_pc);
        try testing.expect(s.pc < s.proto.code.len);
        if (want.dynamic_first_pop) try testing.expect(gm.pops[0].dynamic);
        if (want.non_maskable) try testing.expect(!s.proto.maskable);
        if (want.caller_upvalue) {
            for (code.inputs) |input| {
                if (input.kind == .caller_upvalue and input.caller_depth == want.pops) break;
            } else return error.TestMissingCallerUpvalue;
        }
        if (want.same_proto) {
            try testing.expectEqual(code.anchor.proto, s.proto);
            try testing.expectEqual(gm.pops[0].parent_resume_pc, gm.pops[1].parent_resume_pc);
        }
        if (want.finish_phase) |phase| {
            const image = code.exit_frames[rec.frames_begin + rec.frames_len - 1];
            try testing.expectEqual(.finish_op, image.cont);
            try testing.expectEqual(phase, image.phase);
            const caller = rec.survivor(code).proto;
            const pending_op = caller.code[image.caller_pc].op;
            if (phase == 1) {
                try testing.expectEqual(.get_index2, pending_op);
            } else {
                try testing.expect(bytecode.cmpBranchOf(pending_op) != null);
            }
        }
        switch (want.motion) {
            .branch => {
                const branch = bytecode.condBranchOf(source_op, g.source_pc) orelse return error.TestExpectedBranch;
                try testing.expectEqual(@as(u32, @intCast(if (g.polarity == .taken) @as(i64, g.source_pc) + 1 else branch.target)), s.pc);
                try testing.expect(rec.post);
                // The branch retarget shares the producer's pre-branch vector
                // and stack, even after trimming the unused reservation.
                const boundary = code.exit_snapshots[(code.exitSnapIdx(s.exit) orelse return error.TestMissingBoundary) - 1];
                try testing.expectEqual(boundary.slots_begin, rec.slots_begin);
                try testing.expectEqual(boundary.slots_len, rec.slots_len);
                try testing.expectEqual(boundary.frames_begin, rec.frames_begin);
                try testing.expectEqual(boundary.frames_len, rec.frames_len);
            },
            .pending_call => {
                try testing.expectEqual(g.source_pc, s.pc);
                try testing.expectEqual(@as(u32, source_op.a) + 5, rec.top); // callee slot + callee + three arguments + 1
            },
            .for_entry => try testing.expectEqual(g.source_pc, s.pc),
            .for_continue => {
                try testing.expectEqual(bytecode.loopHeaderOf(source_op, g.source_pc).?, s.pc);
                try testing.expect(rec.post);
            },
        }

        var stores: usize = 0;
        for (code.instrs, 0..) |st, i| {
            if (st.op == .astore and exit_attach.appliesAtExit(code, s.exit, s.snap, i)) stores += 1;
        }
        try testing.expectEqual(want.stores, stores);
        if (mode == .record_execute_native) {
            const compiled = switch (owner.native) {
                .compiled => |*c| c,
                else => return error.TestExpectedNativeGlue,
            };
            const desc = compiled.restore orelse return error.TestExpectedNativeRestore;
            const i = desc.indexOf(s.exit) orelse return error.TestExpectedNativeExit;
            const e = desc.exits[i];
            try testing.expectEqual(s.snap, e.snap);
            try testing.expectEqual(@as(u32, want.pushes), e.closures_len);
            try testing.expect(desc.fired[i] > 0);
            var native_stores: usize = 0;
            for (desc.store_refs[e.stores_begin..][0..e.stores_len]) |st| {
                if (desc.stores[st].op == .astore) native_stores += 1;
            }
            try testing.expectEqual(want.stores, native_stores);
        }
        return;
    }
    testing.failPrint("missing glue firing in {s}: {s} -> {s} line {d}, {d}R{d}C (terminal {d}R{d}C)\n", .{
        @tagName(mode), want.anchor, want.leaf, line, want.pops, want.pushes, want.terminal_pops, want.terminal_pushes,
    });
    for (vm.trace.glue_probe.sites()) |s| {
        testing.failPrint("  glue #{d} exit {d} snap {d}: {d}R{d}C {s}:{d} visits={d}\n", .{
            s.owner, s.exit, s.snap, s.pops, s.pushes, s.proto.name, s.pc, s.visits,
        });
    }
    return error.TestMissingGlueFiring;
}

fn expectMotion(comptime source: [:0]const u8, expected: []const u8, comptime sites: []const Site, comptime gc_stress: bool) !void {
    const Inspect = struct {
        fn run(vm: *interp.Vm, mode: util.TraceMode) !void {
            if (gc_stress) {
                try testing.expect(vm.heap.collections > 0);
                if (std.debug.runtime_safety and mode != .off and vm.trace.config.committed_exits) {
                    try testing.expect(restored_handler_collections > 0);
                }
            }
            if (mode == .off) {
                if (std.debug.runtime_safety) try testing.expectEqual(@as(usize, 0), vm.trace.glue_probe.sites().len);
            } else if (vm.trace.config.committed_exits and std.debug.runtime_safety) {
                for (sites) |site| try expectFiring(vm, mode, source, site);
            } else if (!vm.trace.config.committed_exits) {
                // The slow leg must exercise glue, but must not restore any
                // committed glue record. Its replay can be folded into the
                // next ordinary return, so not every coarse exit makes a row.
                try testing.expect(vm.trace.glue_stats.hits > 0);
                try testing.expect(vm.trace.glue_stats.declines.guard_exit > 0);
                if (std.debug.runtime_safety) {
                    for (vm.trace.glue_probe.sites()) |s| try testing.expectEqual(@as(u32, 0), s.snap);
                }
            }
        }
    };
    const old_collect_probe = interp.Vm.test_collect_probe;
    defer interp.Vm.test_collect_probe = old_collect_probe;
    if (gc_stress) interp.Vm.test_collect_probe = collectAtRestoredHandler;
    for ([_]util.TraceMode{ .off, .record_execute, .record_execute_native }) |mode| {
        if (mode == .record_execute_native and !nativegen.is_x64_linux) continue;
        for ([_]bool{ false, true }) |committed| {
            if (mode == .off and !committed) continue;
            if (gc_stress) restored_handler_collections = 0;
            var buf: [1024]u8 = undefined;
            var sink = io.Writer.fixed(&buf);
            try util.runCapturedTuned(testing.allocator, source, &sink, gc_stress, mode, .{
                .committed_exits = committed,
                .setup = if (gc_stress) util.installUnmask else null,
                .inspect = Inspect.run,
            });
            try testing.expectEqualStrings(expected, sink.buffered());
        }
    }
}

const multi_pop =
    \\local function pair(n)
    \\  return n, 7
    \\end
    \\local function leaf(data, marks, r)
    \\  local s = 0
    \\  if r == 185 then s = s + 2000000 end
    \\  for i = 1, 16 do s = s + data[i] end
    \\  marks[1] = marks[1] + 1
    \\  if r == 181 then s = s + 1000 end
    \\  return pair(s)
    \\end
    \\local function wrap(data, marks, r)
    \\  local x, y, pad = leaf(data, marks, r)
    \\  marks[2] = marks[2] + 2
    \\  if pad ~= nil then x = x + 5000000 end
    \\  if r == 182 then x = x + 10000 end
    \\  return x + y, pad, 99
    \\end
    \\local function target(data, marks, r, x)
    \\  marks[4] = marks[4] + 4
    \\  if r == 184 then x = x + 1000000 end
    \\  for i = 1, 16 do x = x + data[i] * i end
    \\  return x
    \\end
    \\local function drive(data, marks)
    \\  local total = 0
    \\  for r = 1, 240 do
    \\    local x, pad = wrap(data, marks, r)
    \\    marks[3] = marks[3] + 3
    \\    if r == 183 then x = x + 100000 end
    \\    total = total + target(data, marks, r, x) + (pad or 0)
    \\  end
    \\  return total
    \\end
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\local marks = { 1000000000000, 1000000000000, 1000000000000, 1000000000000 }
    \\print(drive(data, marks), marks[1], marks[2], marks[3], marks[4])
;

test "doc 89 G7: one 2R1C body fires before, between and after returns, and in its new frame" {
    // Four different late branch misses see monotonically larger prefixes
    // of the same non-idempotent array updates. The cold arms may not replay
    // a prefix or run a store of a later bytecode. The first return is a
    // dynamic return into fixed demand (nil-fill); the second truncates.
    try expectMotion(multi_pop, "3504360\t1000000000240\t1000000000480\t1000000000720\t1000000000960\n", &.{
        .{ .anchor = "leaf", .leaf = "leaf", .line = "if r == 181", .pops = 0, .pushes = 0, .terminal_pops = 2, .terminal_pushes = 1, .stores = 1, .dynamic_first_pop = true },
        .{ .anchor = "leaf", .leaf = "wrap", .line = "if r == 182", .pops = 1, .pushes = 0, .terminal_pops = 2, .terminal_pushes = 1, .stores = 2 },
        .{ .anchor = "leaf", .leaf = "drive", .line = "if r == 183", .pops = 2, .pushes = 0, .terminal_pops = 2, .terminal_pushes = 1, .stores = 3 },
        .{ .anchor = "leaf", .leaf = "target", .line = "if r == 184", .pops = 2, .pushes = 1, .terminal_pops = 2, .terminal_pushes = 1, .stores = 4 },
        // The reverse link from target pushes wrap and then leaf.
        .{ .anchor = "target", .leaf = "leaf", .line = "if r == 185", .pops = 1, .pushes = 2, .terminal_pops = 1, .terminal_pushes = 2 },
    }, false);
}

test "doc 89 F2: replaying a committed glue prefix repeats non-idempotent updates" {
    for ([_]util.TraceMode{ .record_execute, .record_execute_native }) |mode| {
        if (mode == .record_execute_native and !nativegen.is_x64_linux) continue;
        var buf: [128]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        try util.runCapturedTuned(testing.allocator, multi_pop, &sink, false, mode, .{ .committed_exits = true });
        try testing.expectEqualStrings("3504360\t1000000000240\t1000000000480\t1000000000720\t1000000000960\n", sink.buffered());
    }
}

// `Vm.collect` sees the newly published leaf at the resume instruction,
// before that instruction executes. In particular the suspended comparison
// caller is still in flight and the new handler has its own activation.
threadlocal var restored_handler_collections: usize = 0;

fn collectAtRestoredHandler(vm: *interp.Vm) void {
    if (comptime !std.debug.runtime_safety) return;
    if (vm.depth < 2) return;
    const probe = &vm.trace.glue_probe;
    const s = probe.sites()[probe.active orelse return];
    if (s.snap == 0 or s.pops != 1 or s.pushes != 1) return;
    const leaf = &vm.frames[vm.depth - 1];
    const parent = &vm.frames[vm.depth - 2];
    if (leaf.closure.proto != s.proto or !std.mem.eql(u8, s.proto.name, "less")) return;
    if (leaf.pc != s.pc or leaf.base != probe.base or leaf.call_seq != probe.seq) return;
    if (!parent.in_flight or leaf.call_seq <= parent.call_seq or leaf.ctl.cont != .finish_op) return;
    restored_handler_collections += 1;
}

const comparison =
    \\local scale = 5
    \\local function leaf(data)
    \\  local s = 0
    \\  for i = 1, 16 do s = s + data[i] end
    \\  return s
    \\end
    \\local function less(a, b)
    \\  local n = a[1]
    \\  if n == 181 then
    \\    local bt = debug.traceback()
    \\    assert(string.find(bt, "function 'less'", 1, true))
    \\    assert(string.find(bt, "function 'drive'", 1, true))
    \\    assert(not string.find(bt, "function 'leaf'", 1, true))
    \\    assert(a[2] == 7 and b[2] == 11)
    \\    return false
    \\  end
    \\  return n < b[1]
    \\end
    \\local function target(data, x)
    \\  for i = 1, 16 do x = x + data[i] end
    \\  return x
    \\end
    \\local function drive(data, a, b)
    \\  local sum = 0
    \\  for r = 1, 240 do
    \\    a[1] = r
    \\    local x = leaf(data)
    \\    local left, right = b, a
    \\    left, right = right, left
    \\    if left < right then x = x + scale end
    \\    sum = sum + target(data, x)
    \\  end
    \\  return sum
    \\end
    \\unmask(less)
    \\local mt = { __lt = less }
    \\local a = setmetatable({ 240, 7 }, mt)
    \\local b = setmetatable({ 183, 11 }, mt)
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\print(drive(data, a, b), a[1], b[1])
;

test "doc 89 G7: restore a non-maskable comparison handler and later its caller, with immediate GC" {
    // The cold handler sees the original operands and the pending caller in
    // its traceback. Later the handler returns normally but changes the
    // caller's branch, so that record must have no image for it at all.
    // Its hot arm reads the caller's captured scale through a caller seed.
    try expectMotion(comparison, "66185\t240\t183\n", &.{
        .{ .anchor = "leaf", .leaf = "less", .line = "if n == 181", .pops = 1, .pushes = 1, .terminal_pops = 1, .terminal_pushes = 1, .finish_phase = 0, .non_maskable = true },
        .{ .anchor = "leaf", .leaf = "drive", .line = "if left < right", .pops = 1, .pushes = 0, .terminal_pops = 1, .terminal_pushes = 1, .caller_upvalue = true },
    }, true);
}

const pending_args =
    \\local function leaf(data)
    \\  local s = 0
    \\  for i = 1, 16 do s = s + data[i] end
    \\  return s
    \\end
    \\local function span(x)
    \\  return x, x + 1, x + 2
    \\end
    \\local function short(_, a)
    \\  return a
    \\end
    \\local function wide(_, a, b, c)
    \\  return a + b * 10 + (c or 0) * 100
    \\end
    \\local function target(data, x, a, b, c, d)
    \\  x = x + a + b + c + d
    \\  for i = 1, 16 do x = x + data[i] end
    \\  return x
    \\end
    \\local function drive(data, consumer, rounds)
    \\  local sum = 0
    \\  for r = 1, rounds do
    \\    local x = leaf(data)
    \\    local v = consumer(span(x + r))
    \\    sum = sum + target(data, v, 1, 2, 3, 4)
    \\  end
    \\  return sum
    \\end
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\local mt = { __call = short }
    \\local consumer = setmetatable({}, mt)
    \\local warm = drive(data, consumer, 180)
    \\mt.__call = wide
    \\print(warm, drive(data, consumer, 1))
;

test "doc 89 G7: a popped caller resumes a dynamic call with the full result span" {
    // The warm callee ignores two arguments. Once the callee pin fails after
    // span returns, the cold callee reads all three, including the final slot.
    // Load __call at the consuming bytecode, after the span exists; a
    // slot-specialized closure could miss at the entry wall instead.
    // The cold callee tolerates a missing third value so a one-slot-short
    // top produces an observable wrong result instead of an arithmetic error.
    try expectMotion(pending_args, "67050\t15563\n", &.{
        .{ .anchor = "leaf", .leaf = "drive", .line = "local v = consumer", .pops = 1, .pushes = 0, .terminal_pops = 1, .terminal_pushes = 1, .motion = .pending_call },
    }, false);
}

fn transientStack(comptime indexes: []const u8) [:0]const u8 {
    const prefix =
        \\local function leaf(data)
        \\  local s = 0
        \\  for i = 1, 16 do s = s + data[i] end
        \\  return s
        \\end
        \\local function tiny(x, n)
        \\  for i =
    ;
    const suffix =
        \\  return x
        \\end
        \\local function deeper(x, n)
        \\  return tiny(x, n) + 5
        \\end
        \\local function invoke(x, n)
        \\  return deeper(x, n) + 7
        \\end
        \\local function target(data, x)
        \\  for i = 1, 16 do x = x + data[i] end
        \\  return x
        \\end
        \\local function drive(data, counts)
        \\  local sum = 0
        \\  for r = 1, 240 do
        \\    local x = leaf(data)
        \\    x = invoke(x, counts[r])
        \\    sum = sum + target(data, x)
        \\  end
        \\  return sum
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local counts = {}
        \\for i = 1, 240 do counts[i] = 1 end
        \\counts[237] = 0
        \\counts[238] = 2
        \\print(drive(data, counts))
    ;
    return prefix ++ " " ++ indexes ++ " do x = x + i end\n" ++ suffix;
}

test "doc 89 G7: temporary maximum-depth images outlive their recording slots" {
    // The terminal only pushes target, reusing invoke's image slot. The two
    // misses need all three original frames. Warm with one trip so tiny
    // cannot root its own loop before the glue records: the zero-trip and the
    // last-iteration guard taking the continue edge (including visible i).
    inline for (.{ "1, n", "n, 1, -1" }) |indexes| {
        try expectMotion(transientStack(indexes), "68401\n", &.{
            .{ .anchor = "leaf", .leaf = "tiny", .line = "for i = " ++ indexes, .pops = 1, .pushes = 3, .terminal_pops = 1, .terminal_pushes = 1, .motion = .for_entry },
            .{ .anchor = "leaf", .leaf = "tiny", .line = "for i = " ++ indexes, .pops = 1, .pushes = 3, .terminal_pops = 1, .terminal_pushes = 1, .motion = .for_continue },
        }, false);
    }
}

const recursive =
    \\local function recur(data, depth, r)
    \\  if depth == 0 then
    \\    local s = 0
    \\    for i = 1, 16 do s = s + data[i] end
    \\    return s
    \\  end
    \\  local x = recur(data, depth - 1, r)
    \\  if depth == 2 then
    \\    if r == 181 then x = x + 10000 end
    \\  end
    \\  return x + depth
    \\end
    \\local function target(data, x)
    \\  for i = 1, 16 do x = x + data[i] end
    \\  return x
    \\end
    \\local function drive(data)
    \\  local sum = 0
    \\  for r = 1, 240 do
    \\    local x = recur(data, 3, r)
    \\    sum = sum + target(data, x)
    \\  end
    \\  return sum
    \\end
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\print(drive(data))
;

test "doc 89 G7: recursive frames share a proto and return cursor, not the survivor activation" {
    // Require the own committed firing in both JIT tiers even though the
    // anchor and the surviving frame share proto and return cursor.
    try expectMotion(recursive, "76720\n", &.{
        .{ .anchor = "recur", .leaf = "recur", .line = "if r == 181", .pops = 2, .pushes = 0, .terminal_pops = 4, .terminal_pushes = 1, .same_proto = true },
    }, false);
}

const phase_one =
    \\local function leaf(data)
    \\  local s = 0
    \\  for i = 1, 16 do s = s + data[i] end
    \\  return s
    \\end
    \\local function index(row, key)
    \\  local n = row[1]
    \\  if n == 181 then return key + 15 end
    \\  return key + 1
    \\end
    \\local function drive(data, rows, row)
    \\  local sum = 0
    \\  for r = 1, 240 do
    \\    row[1] = r
    \\    local x = leaf(data)
    \\    local y = rows[1][2]
    \\    for i = 16, 1, -1 do x = x + data[i] end
    \\    sum = sum + x + y
    \\  end
    \\  return sum
    \\end
    \\local row = setmetatable({ 240 }, { __index = index })
    \\local data = {}
    \\for i = 1, 16 do data[i] = i end
    \\print(drive(data, { row }, row))
;

test "doc 89 G7: a transient phase-1 finish_op image in a pop-only glue" {
    // The first index succeeds raw; the second requires the handler. Its
    // return must finish the second half, not use the answer as a new row.
    // The eventual glue link is a pop-only jump into the descending loop.
    try expectMotion(phase_one, "66014\n", &.{
        .{ .anchor = "leaf", .leaf = "index", .line = "if n == 181", .pops = 1, .pushes = 1, .terminal_pops = 1, .terminal_pushes = 0, .finish_phase = 1 },
    }, false);
}

test "doc 89 G7: committed glue at ledger cap and after silent frame motion" {
    if (!std.debug.runtime_safety or !nativegen.is_x64_linux) return;
    // Two rows per turn. Vary the number of turns across every possible
    // phase of a full ledger, not a magic warmup-dependent iteration.
    const src =
        \\local function work(t, off)
        \\  local s = off
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local function drive(t, n)
        \\  local acc = 0
        \\  for r = 1, n do acc = acc + work(t, r % 5) end
        \\  return acc
        \\end
        \\local data = {}
        \\for i = 1, 16 do data[i] = i end
        \\local sum = 0
        \\for n = 400, 431 do sum = sum + drive(data, n) end
        \\print(sum)
    ;
    const Inspect = struct {
        fn check(vm: *interp.Vm, mode: util.TraceMode) !void {
            const ts = &vm.trace;
            const r = ts.glue_probe.routes;
            errdefer testing.failPrint("mode={s} silent={} routes={any}\n", .{ @tagName(mode), ts.config.silent_promotion_enabled, r });
            try testing.expectEqual(ts.glue_stats.runs, ts.glue_stats.hits + ts.glue_stats.declines.guard_exit);
            try testing.expect(ts.glue_committed_exits >= 20);
            try testing.expect(ts.region_policy.noOpenActivation());
            if (mode == .record_execute) return testing.expect(r.ir);
            if (ts.config.silent_promotion_enabled) {
                try testing.expect(r.silent and r.single and r.moved);
            } else {
                try testing.expect(r.multi and r.moved and r.cap);
                try testing.expect(r.yielded);
            }
        }
    };
    var reference: [64]u8 = undefined;
    var out = io.Writer.fixed(&reference);
    try util.runCapturedTuned(testing.allocator, src, &out, false, .off, .{});
    for ([_]util.TraceMode{ .record_execute, .record_execute_native, .record_execute_native }, [_]bool{ false, false, true }) |mode, silent| {
        var buffer: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buffer);
        try util.runCapturedTuned(testing.allocator, src, &sink, false, mode, .{ .silent_promotion = silent, .inspect = Inspect.check });
        try testing.expectEqualStrings(out.buffered(), sink.buffered());
    }
}

test "doc 89 G7: census sees balanced returns and execution logging inhibits glue" {
    const src =
        \\local function work(t, off)
        \\  local s = off
        \\  for i = 1, #t do s = s + t[i] end
        \\  return s
        \\end
        \\local t = {1, 2, 3, 4, 5, 6, 7, 8}
        \\local acc = 0
        \\for n = 1, 128 do
        \\  local v = work(t, n)
        \\  if n % 2 == 0 then v = v + work(t, 2) end
        \\  acc = acc + v
        \\end
        \\print(acc)
    ;
    const Inspect = struct {
        fn census(vm: *interp.Vm) !void {
            try vm.trace.enableGlueCensus();
        }
        fn log(vm: *interp.Vm) !void {
            vm.trace.config.record_exec_log = true;
        }
        fn check(vm: *interp.Vm, _: util.TraceMode) !void {
            const ts = &vm.trace;
            if (ts.config.record_exec_log) {
                try testing.expect(ts.exec_logs.items.len > 0);
                try testing.expectEqual(0, ts.glue_stats.runs);
                return;
            }
            try testing.expect(ts.glue_committed_exits > 10);
            const g = ts.glue.?;
            g.finish();
            try testing.expectEqual(0, g.stats.lost);
            try testing.expectEqual(0, g.stats.dropped);
            var it = g.windows.iterator();
            while (it.next()) |e| {
                const k: @import("trace_glue_census.zig").WindowKey = @bitCast(e.key_ptr.*);
                try testing.expect(!k.flags.untracked);
            }
        }
    };
    for ([_]bool{ false, true }) |logging| {
        var buffer: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buffer);
        try util.runCapturedTuned(testing.allocator, src, &sink, false, .record_execute, .{
            .setup = if (logging) Inspect.log else Inspect.census,
            .inspect = Inspect.check,
        });
        try testing.expectEqualStrings("15296\n", sink.buffered());
    }
}

test "doc 89 G7: the glue callee fits exactly and then misses the slab by one register" {
    // The vararg span moves drive up one slot per call. The terminal pushes
    // sum (8 registers), but the intervening wide call needs 18. Its room
    // guard must restore drive at the call, after sum has already returned.
    const src =
        \\local function wide(x)
        \\  local a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p = x,x,x,x,x,x,x,x,x,x,x,x,x,x,x,x
        \\  return a + 1
        \\end
        \\local function sum(t, x)
        \\  for i = 1, #t do x = x + t[i] end
        \\  return x
        \\end
        \\local function drive(t, h, f)
        \\  local s = 0
        \\  for i = 1, 100 do
        \\    local v = f(t, i)
        \\    s = s + h(v)
        \\  end
        \\  return s
        \\end
        \\local function enter(t, ...)
        \\  return drive(t, wide, sum)
        \\end
        \\local args = {}
        \\for i = 1, 65536 do args[i] = i end
        \\local t = {1,2,3,4,5,6,7,8}
        \\for n = 65487, 65489 do
        \\  local ok, v = pcall(enter, t, table.unpack(args, 1, n))
        \\  print(n, ok, ok and v or "err")
        \\end
    ;
    const Inspect = struct {
        fn check(vm: *interp.Vm, mode: util.TraceMode) !void {
            if (mode == .off or !std.debug.runtime_safety) return;
            for (vm.trace.glue_probe.sites()) |s| {
                const owner = vm.trace.traceById(s.owner) orelse continue;
                if (owner.code.instrs[s.exit].op != .guard_room) continue;
                try testing.expectEqual(1, s.pops);
                try testing.expectEqual(0, s.pushes);
                try testing.expectEqual(1, s.visits);
                try testing.expectEqual(.call, s.proto.code[s.pc].op);
                if (mode == .record_execute_native and nativegen.is_x64_linux) {
                    const desc = owner.native.compiled.restore.?;
                    try testing.expectEqual(1, desc.fired[desc.indexOf(s.exit).?]);
                }
                return;
            }
            return error.TestMissingRoomGuard;
        }
    };
    for ([_]util.TraceMode{ .off, .record_execute, .record_execute_native }) |mode| {
        var buffer: [128]u8 = undefined;
        var sink = io.Writer.fixed(&buffer);
        // At the harness's low threshold a different trace serves this
        // loop without entering the glue. Exercise the CLI entry route.
        try util.runCapturedTuned(testing.allocator, src, &sink, false, mode, .{
            .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
            .inspect = Inspect.check,
        });
        try testing.expectEqualStrings("65487\ttrue\t8750\n65488\ttrue\t8750\n65489\tfalse\terr\n", sink.buffered());
    }
}

test "doc 89 G7: a coroutine yields after a restored caller branch and resumes once" {
    const src =
        \\local function work(t, r)
        \\    local s = r
        \\    for i = 1, #t do s = s + t[i] end
        \\    return s
        \\end
        \\local function drive(t)
        \\    local total = 0
        \\    for r = 1, 300 do
        \\        local v = work(t, r)
        \\        total = total + v
        \\        if r > 256 and r < 258 then coroutine.yield(total) end
        \\    end
        \\    return total
        \\end
        \\local co = coroutine.create(function(t) return drive(t) end)
        \\print(coroutine.resume(co, {1,2,3,4,5,6,7,8}))
        \\print(coroutine.resume(co))
    ;
    const Inspect = struct {
        fn check(vm: *interp.Vm, mode: util.TraceMode) !void {
            if (mode == .off or !std.debug.runtime_safety) return;
            for (vm.trace.glue_probe.sites()) |s| {
                if (s.pops != 1 or s.pushes != 0 or s.pc != 11) continue;
                const owner = vm.trace.traceById(s.owner) orelse continue;
                try testing.expectEqualStrings("drive", s.proto.name);
                try testing.expect(owner.code.exit_snapshots[s.snap - 1].post);
                if (mode == .record_execute_native and nativegen.is_x64_linux) {
                    const desc = owner.native.compiled.restore.?;
                    try testing.expect(desc.fired[desc.indexOf(s.exit).?] > 0);
                }
                try testing.expect(vm.trace.region_policy.noOpenActivation());
                return;
            }
            return error.TestMissingGlueFiring;
        }
    };
    for ([_]util.TraceMode{ .off, .record_execute, .record_execute_native }) |mode| {
        var buffer: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buffer);
        try util.runCapturedTuned(testing.allocator, src, &sink, false, mode, .{
            .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
            .inspect = Inspect.check,
        });
        try testing.expectEqualStrings("true\t42405\ntrue\t55950\n", sink.buffered());
    }
}

test "doc 89 F2: emitRoomGuard completes a 1-pop 1-push glue at max_call_depth and overflows one deeper" {
    const trace_ir = @import("trace_ir.zig");
    const d_limit = interp.max_call_depth - 3;
    const src = std.fmt.comptimePrint(
        \\local out = 0
        \\local function callee(x)
        \\  local s = 0
        \\  for k = 1, 20 do s = s + x + k end
        \\  return s
        \\end
        \\local function mid(n)
        \\  local acc = 0
        \\  for i = 1, n do acc = acc + i end
        \\  return acc
        \\end
        \\local function outer(reps)
        \\  for r = 1, reps do
        \\    local v = mid(20)
        \\    out = out + callee(v)
        \\  end
        \\  return out
        \\end
        \\local function descend(d, reps)
        \\  if d > 1 then return descend(d - 1, reps) end
        \\  return outer(reps)
        \\end
        \\for _, d in ipairs({{ {d}, {d} }}) do
        \\  out = 0
        \\  local ok, res = pcall(descend, d, 200)
        \\  print(d, ok, ok and res or (string.find(tostring(res), "stack overflow", 1, true) and "stack overflow" or tostring(res)))
        \\end
    , .{ d_limit, d_limit + 1 });
    const want = std.fmt.comptimePrint("{d}\ttrue\t882000\n{d}\tfalse\tstack overflow\n", .{ d_limit, d_limit + 1 });
    const Inspect = struct {
        fn check(vm: *interp.Vm, mode: util.TraceMode) !void {
            if (mode == .off) return;
            try testing.expect(vm.trace.glue_stats.hits > 0);
            var found_glue = false;
            for (vm.trace.registry.cache.items) |t| {
                const gm = t.code.glue orelse continue;
                if (gm.pop_count != 1 or gm.push_count != 1) continue;
                var has_room_guard = false;
                for (t.code.instrs, 0..) |ins, idx| {
                    if (ins.op != .guard_room) continue;
                    has_room_guard = true;
                    try testing.expectEqual(@as(u8, 0), trace_ir.RoomAux.decode(ins.aux).frames);
                    if (mode == .record_execute_native and nativegen.is_x64_linux) {
                        if (t.native == .compiled) {
                            if (t.native.compiled.restore) |desc| {
                                if (desc.indexOf(@intCast(idx))) |di| {
                                    try testing.expectEqual(@as(u64, 0), desc.fired[di]);
                                }
                            }
                        }
                    }
                }
                if (has_room_guard) found_glue = true;
            }
            try testing.expect(found_glue);
            if (std.debug.runtime_safety) {
                for (vm.trace.glue_probe.sites()) |s| {
                    const owner = vm.trace.traceById(s.owner) orelse continue;
                    try testing.expect(owner.code.instrs[s.exit].op != .guard_room);
                }
            }
        }
    };
    for ([_]util.TraceMode{ .off, .record_execute, .record_execute_native }) |mode| {
        var buffer: [128]u8 = undefined;
        var sink = io.Writer.fixed(&buffer);
        try util.runCapturedTuned(testing.allocator, src, &sink, false, mode, .{
            .hotloop = (@import("trace.zig").TraceConfig{}).hotloop,
            .inspect = Inspect.check,
        });
        try testing.expectEqualStrings(want, sink.buffered());
    }
}
