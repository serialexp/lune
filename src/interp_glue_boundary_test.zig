//! White-box checks for glue admission, receipt publication, and leaf heat.
const std = @import("std");
const interp = @import("interp.zig");
const Vm = interp.Vm;
const CallFrame = interp.CallFrame;
const max_call_depth = interp.max_call_depth;
const Instr = @import("bytecode.zig").Instr;
const Proto = @import("bytecode.zig").Proto;
const Value = @import("value.zig").Value;
const Closure = @import("function.zig").Closure;
const trace = @import("trace.zig");
const trace_exec = @import("trace_exec.zig");
const nativegen = @import("nativegen.zig");
const io = @import("io.zig");
const Glue = interp.GlueTest;

test "doc 89 G7. glue resume refuses pc zero, pending work and stale activations" {
    var vm = try Vm.init(std.testing.allocator);
    defer vm.deinit();
    const ts = &vm.trace;
    ts.config.enabled = true;
    ts.config.hotcall = 1;
    const code = [_]Instr{ Instr.op0(.halt), Instr.op0(.halt) };
    const proto = Proto{ .code = &code, .id = 11 };
    const other = Proto{ .code = &code, .id = 12 };
    const closure = Closure{ .proto = &proto, .header = undefined };
    var leaf = CallFrame{ .closure = &closure, .base = 3, .call_seq = 7 };
    Glue.noteGlueResume(&vm, &leaf, 0);
    try std.testing.expect(ts.pending_ret_anchor == null);
    const key = trace.AnchorKey{ .proto = &proto, .proto_id = proto.id, .pc = 1 };
    ts.setPendingExitAnchor(key);
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(ts.pending_ret_anchor == null and ts.pending_exit_anchor != null);
    ts.setPendingExitAnchor(null);
    ts.setPendingReplayAnchor(key);
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(ts.pending_ret_anchor == null and ts.pending_replay_anchor != null);
    ts.setPendingReplayAnchor(null);
    ts.setPendingCallAnchor(.{ .proto = &proto, .base = 3, .call_seq = 7 });
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(ts.pending_ret_anchor == null and ts.pending_call_anchor != null);
    ts.setPendingCallAnchor(null);
    vm.reg_top_pending = true;
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(ts.pending_ret_anchor == null);
    vm.reg_top_pending = false;
    leaf.in_flight = true;
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(ts.pending_ret_anchor == null);
    leaf.in_flight = false;
    for (0..4) |i| {
        Glue.noteGlueResume(&vm, &leaf, 1);
        try std.testing.expect(ts.pending_ret_anchor.?.call_seq == 7);
        leaf.call_seq = 8;
        Glue.noteGlueResume(&vm, &leaf, 1);
        try std.testing.expect(ts.pending_ret_anchor.?.call_seq == 7);
        leaf.call_seq = 7;
        try std.testing.expect(!ts.maybeStartCont(if (i == 0) &other else &proto, if (i == 1) 0 else 1, if (i == 2) 4 else 3, if (i == 3) 8 else 7));
        try std.testing.expect(ts.pending_ret_anchor == null and !ts.isRecording());
    }
}

test "doc 89 G7.6: a cold glue resume remains retryable after counter allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var vm = try Vm.init(failing.allocator());
    defer vm.deinit();
    const ts = &vm.trace;
    ts.config.enabled = true;
    ts.config.hotcall = 2;
    const code = [_]Instr{ Instr.op0(.halt), Instr.op0(.halt) };
    const proto = Proto{ .code = &code, .id = 11 };
    const closure = Closure{ .proto = &proto, .header = undefined };
    var leaf = CallFrame{ .closure = &closure, .base = 3, .call_seq = 7 };
    const key = trace.AnchorKey{ .proto = &proto, .proto_id = proto.id, .pc = trace.contAnchorPc(1) };
    // Refusal lookup must also fail soft; the cold counter cannot be published.
    const old_fail = failing.fail_index;
    failing.fail_index = failing.alloc_index;
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(ts.pending_ret_anchor == null and !ts.isRecording());
    try std.testing.expectEqual(null, ts.counters.get(key));
    failing.fail_index = old_fail;
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expectEqual(@as(?u32, 1), ts.counters.get(key));
    try std.testing.expect(ts.pending_ret_anchor == null);
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expectEqual(@as(u64, 7), ts.pending_ret_anchor.?.call_seq);
}

test "doc 89 G7.6: a glue resume at a loop patch cannot warm a continuation" {
    var vm = try Vm.init(std.testing.allocator);
    defer vm.deinit();
    const ts = &vm.trace;
    ts.config.enabled = true;
    ts.config.hotcall = 1;
    const code = [_]Instr{ Instr.op0(.halt), .{ .op = .for_loop, .aux = -2 } };
    const proto = Proto{ .code = &code, .id = 11 };
    const closure = Closure{ .proto = &proto, .header = undefined };
    var leaf = CallFrame{ .closure = &closure, .base = 3, .call_seq = 7 };
    var record = trace.Trace{ .id = 9, .code = undefined };
    record.code.anchor = .{ .proto = &proto, .proto_id = proto.id, .pc = 0 };
    record.code.inputs = &.{};
    try std.testing.expectEqual(.installed, ts.registry.entry_registry.installEntryPatch(&record));
    const key = trace.AnchorKey{ .proto = &proto, .proto_id = proto.id, .pc = trace.contAnchorPc(1) };
    Glue.noteGlueResume(&vm, &leaf, 1);
    try std.testing.expect(!ts.counters.contains(key) and ts.pending_ret_anchor == null);
    try std.testing.expectEqual(.jfor_loop, ts.codeFor(&proto)[1].op);
}

test "doc 89 G7.6: a restored leaf respects gates, repatches live code and rewarms after retirement" {
    const source =
        \\local function work(x)
        \\    for i = 1, 16 do x = x + i end
        \\    return x
        \\end
        \\local function frame(x)
        \\    local y = work(x)
        \\    if x % 2 == 1 then y = y + work(x) end
        \\    y = (y * 31 + 1) % 65521
        \\    y = (y * 31 + 2) % 65521
        \\    return y
        \\end
        \\for n = 1, 400 do frame(n) end
    ;
    const Inspect = struct {
        fn check(vm: *Vm, _: @import("interp_testutil.zig").TraceMode) !void {
            const ts = &vm.trace;
            const cont = for (ts.registry.cache.items) |t| {
                if (trace.anchorKind(t.code.anchor.pc) == .cont and std.mem.eql(u8, t.code.anchor.proto.name, "frame")) break t;
            } else return error.MissingContinuation;
            const key = cont.code.anchor;
            const pc = @import("trace_code.zig").entryPc(key.pc);
            const closure = Closure{ .proto = key.proto, .header = undefined };
            var leaf = CallFrame{ .closure = &closure, .base = 3, .call_seq = 7 };
            try std.testing.expectEqual(.jcont, Glue.cachedCodeFor(vm, &leaf, key.proto)[pc].op);
            Glue.noteGlueResume(vm, &leaf, pc);
            try std.testing.expect(ts.pending_ret_anchor == null);

            ts.gateAnchor(key, .legacy_thrash);
            ts.drainEntryPatchWork();
            try std.testing.expectEqual(key.proto.code[pc].op, ts.codeFor(key.proto)[pc].op);
            Glue.noteGlueResume(vm, &leaf, pc);
            try std.testing.expect(ts.pending_ret_anchor == null and ts.isGated(key));
            try std.testing.expectEqual(key.proto.code[pc].op, ts.codeFor(key.proto)[pc].op);

            ts.clearDispatchGates();
            Glue.noteGlueResume(vm, &leaf, pc);
            try std.testing.expect(ts.pending_ret_anchor == null);
            try std.testing.expectEqual(.jcont, Glue.cachedCodeFor(vm, &leaf, key.proto)[pc].op);

            const retired_id = cont.id;
            ts.removeTrace(cont);
            ts.drainEntryPatchWork();
            try std.testing.expect(ts.traceById(retired_id) == null);
            try std.testing.expectEqual(key.proto.code[pc].op, ts.codeFor(key.proto)[pc].op);
            ts.config.hotcall = 1;
            Glue.noteGlueResume(vm, &leaf, pc);
            try std.testing.expectEqual(key.proto, ts.pending_ret_anchor.?.proto);
            try std.testing.expectEqual(pc, ts.pending_ret_anchor.?.resume_pc);
            try std.testing.expectEqual(leaf.call_seq, ts.pending_ret_anchor.?.call_seq);
        }
    };
    var buf: [16]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    try @import("interp_testutil.zig").runCapturedTuned(std.testing.allocator, source, &sink, false, .record_execute, .{
        .hotloop = (trace.TraceConfig{}).hotloop,
        .inspect = Inspect.check,
    });
}

test "doc 89 F2: glue reserves full scratch at exact capacity and headroom for transient pushes" {
    const testing = std.testing;
    const instructions = [_]Instr{ Instr.op0(.halt), Instr.op0(.halt) };
    const caller: Proto = .{ .id = 61, .code = &instructions, .num_registers = 4 };
    const callee: Proto = .{ .id = 62, .code = &instructions, .num_registers = 3 };
    const caller_closure: Closure = .{ .proto = &caller, .header = undefined };
    const callee_closure: Closure = .{ .proto = &callee, .header = undefined };
    var page: trace.Trace = .{ .id = 1, .code = .{
        .anchor = .{ .proto = &callee, .proto_id = callee.id, .pc = 1 },
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
        .glue = .{ .pop_count = 1, .total_pop_shift = 4, .target_base_shift = 0, .target_proto = &caller, .exit_pushes = 2, .scratch_end = 11 },
    } };
    page.code.glue.?.pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 1, .ret_dest = 0, .ret_count = 1, .shift = 4 };
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    try vm.trace.registry.attach(&page);
    defer {
        const detached = vm.trace.registry.detach(&page);
        std.debug.assert(detached);
    }

    vm.depth = 2;
    const base = vm.regCapacity() - 11;
    vm.frames[0] = .{ .closure = &caller_closure, .base = base, .pc = 1, .call_seq = 1 };
    vm.frames[1] = .{ .closure = &callee_closure, .base = base + 4, .ret_count = 1, .call_seq = 2 };
    vm.next_call_seq = std.math.maxInt(u64) - 2;
    const exact = Glue.selectRunnableGlue(&vm, &callee, 1, true, .untyped) orelse return error.TestExpectedGlueAtExactCapacity;
    try testing.expectEqual(&page, exact.gct);
    try testing.expectEqual(@as(usize, 11), exact.slot_bound);

    vm.frames[0].base += 1;
    vm.frames[1].base += 1;
    try testing.expect(Glue.selectRunnableGlue(&vm, &callee, 1, true, .untyped) == null);
    try testing.expectEqual(@as(u64, 1), vm.trace.glue_stats.declines.capacity);
    vm.frames[0].base -= 1;
    vm.frames[1].base -= 1;

    for ([_]u64{ std.math.maxInt(u64) - 1, std.math.maxInt(u64) }) |seq| {
        vm.next_call_seq = seq;
        try testing.expect(Glue.selectRunnableGlue(&vm, &callee, 1, true, .untyped) == null);
        try testing.expectEqual(seq, vm.next_call_seq);
    }
    try testing.expectEqual(@as(u64, 2), vm.trace.glue_stats.declines.call_seq);
    try testing.expectEqual(@as(u32, 2), vm.depth);
    try testing.expectEqual(@as(u64, 1), vm.frames[0].call_seq);
    try testing.expectEqual(@as(u64, 2), vm.frames[1].call_seq);
}

test "doc 89 F2: a recursive partial pop publishes the surviving sequence and caller before reload" {
    const testing = std.testing;
    const code = [_]Instr{ Instr.opABC(.call, 0, 0, 1), Instr.op0(.halt) };
    const proto: Proto = .{ .id = 64, .code = &code, .num_registers = 2 };
    const closure: Closure = .{ .proto = &proto, .header = undefined };
    var page: trace.Trace = .{ .id = 2, .code = .{
        .anchor = .{ .proto = &proto, .proto_id = proto.id, .pc = 0 },
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
        .glue = .{ .pop_count = 2, .total_pop_shift = 4, .target_base_shift = 0, .target_proto = &proto },
    } };
    const pop: trace.GluePop = .{ .parent_proto = &proto, .parent_resume_pc = 1, .ret_dest = 0, .ret_count = 1, .shift = 2 };
    page.code.glue.?.pops[0] = pop;
    page.code.glue.?.pops[1] = pop;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    vm.depth = 3;
    for (vm.frames[0..3], 0..) |*frame, i| {
        frame.* = .{ .closure = &closure, .base = i * 2, .pc = 1, .ret_count = 1, .call_seq = 100 + i };
    }
    vm.next_call_seq = 103;
    vm.trace.setRegionContext(3, 102);
    Glue.syncRegionCallerContext(&vm);
    const directive = Glue.moveGlueFrames(&vm, &page, 1, &.{}, 0, false);
    try testing.expect(directive == .resume_frame_motion);
    try testing.expectEqual(@as(usize, 0), directive.resume_frame_motion);
    try testing.expectEqual(@as(u32, 2), vm.depth);
    try testing.expectEqual(@as(usize, 0), vm.frames[1].pc);
    try testing.expectEqual(@as(u64, 101), vm.frames[1].call_seq);
    try testing.expectEqual(@as(u64, 103), vm.next_call_seq);
    const current = vm.trace.region_policy.regionContext().?;
    const caller = vm.trace.region_policy.callerContext().?;
    try testing.expectEqual(@as(u32, 2), current.depth);
    try testing.expectEqual(@as(u64, 101), current.call_seq);
    try testing.expectEqual(@as(u32, 1), caller.depth);
    try testing.expectEqual(@as(u64, 100), caller.call_seq);
}

test "doc 89 F2: native glue rejects one-short room, scratch and sequence independently" {
    if (!nativegen.is_x64_linux) return error.SkipZigTest;
    const testing = std.testing;
    const ir = @import("trace_ir.zig");
    const exit_snapshot = @import("trace_snapshot.zig");
    const caller: Proto = .{ .id = 65, .code = &.{ Instr.opABC(.call, 0, 0, 1), Instr.op0(.halt) }, .num_registers = 4 };
    const callee: Proto = .{ .id = 66, .code = &.{Instr.op0(.halt)}, .num_registers = 3 };
    const caller_closure: Closure = .{ .proto = &caller, .header = undefined };
    const callee_closure: Closure = .{ .proto = &callee, .header = undefined };
    var body = [_]ir.IrInstr{
        .{ .op = .konst, .aux = 0, .ty = .int },
        .{ .op = .guard_room, .aux = (ir.RoomAux{ .frames = 1, .extent = 8 }).encode(), .ord = 2, .snap = 1 },
        .{ .op = .link, .a = @backingInt(ir.LinkKind.glue_pop), .aux = 1 },
    };
    var pool = [_]Value{Value.int(42)};
    var records = [_]exit_snapshot.Snapshot{.{ .resume_pc = 1, .register_count = 4, .slots_begin = 0, .slots_len = 1, .pops = 1 }};
    var rows = [_]exit_snapshot.SnapshotSlot{.{ .slot = 0, .ref = 0 }};
    var page: trace.TraceCode = .{
        .anchor = .{ .proto = &callee, .proto_id = callee.id, .pc = 0 },
        .instrs = &body,
        .consts = &pool,
        .entry_slots = &.{},
        .entry_guards = &.{},
        .glue = .{ .pop_count = 1, .total_pop_shift = 4, .target_base_shift = 0, .target_proto = &caller, .exit_pushes = 2, .scratch_end = 9 },
        .deopt_mode = .committed,
        .exit_snapshots = &records,
        .exit_snapshot_slots = &rows,
    };
    page.glue.?.pops[0] = .{ .parent_proto = &caller, .parent_resume_pc = 1, .ret_dest = 0, .ret_count = 1, .shift = 4 };
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    const registry = &vm.trace.registry;
    const ctx = registry.native_seed_ctx.?;
    var compiled = nativegen.compileInto(testing.allocator, &registry.mcode_arena, &page, 1, ctx, vm.heap) orelse return error.TestExpectedNativeGlue;
    defer compiled.deinit();
    const desc = compiled.restore orelse return error.TestExpectedDescriptor;
    const e = desc.indexOf(1) orelse return error.TestExpectedRoomExit;
    const max_seq = std.math.maxInt(u64);
    const Case = struct { depth: u32, slots_left: usize, seq: u64, reason: trace_exec.ExitReason };
    for ([_]Case{
        .{ .depth = max_call_depth - 1, .slots_left = 8, .seq = max_seq - 2, .reason = .normal },
        .{ .depth = max_call_depth, .slots_left = 8, .seq = max_seq - 2, .reason = .committed },
        .{ .depth = 2, .slots_left = 7, .seq = max_seq - 2, .reason = .committed },
        .{ .depth = 2, .slots_left = 5, .seq = max_seq - 2, .reason = .committed }, // exact entry scratch, too little for the later push
        .{ .depth = 2, .slots_left = 4, .seq = max_seq - 2, .reason = .prologue_fail },
        .{ .depth = 2, .slots_left = 8, .seq = max_seq - 1, .reason = .prologue_fail },
        .{ .depth = 2, .slots_left = 8, .seq = max_seq, .reason = .prologue_fail },
    }) |want| {
        const base = vm.regCapacity() - want.slots_left;
        vm.depth = want.depth;
        vm.frames[want.depth - 2] = .{ .closure = &caller_closure, .base = base - 4, .pc = 1, .call_seq = 1 };
        vm.frames[want.depth - 1] = .{ .closure = &callee_closure, .base = base, .ret_count = 1, .call_seq = 2 };
        vm.next_call_seq = want.seq;
        vm.regSet(base - 4, Value.int(7));
        vm.prepareNativeEpisode(&callee_closure, &callee, base);
        const before = desc.fired[e];
        const got = compiled.run(vm.frameWindow(base, want.slots_left));
        try testing.expectEqual(want.reason, got.exit_reason);
        try testing.expectEqual(want.seq, vm.next_call_seq);
        if (want.reason == .normal) {
            try testing.expectEqual(@as(u32, 2), got.exit_instr);
            try testing.expectEqual(before, desc.fired[e]);
            continue;
        }
        try testing.expectEqual(want.depth, vm.depth);
        if (want.reason == .committed) {
            try testing.expectEqual(@as(u32, 1), got.exit_instr);
            try testing.expectEqual(@as(u32, 1), got.snapshot_id);
            try testing.expectEqual(before + 1, desc.fired[e]);
            try testing.expect(!got.closures_set);
            try testing.expectEqual(Value.int(42), vm.regGet(base - 4));
        } else {
            try testing.expectEqual(before, desc.fired[e]);
            try testing.expectEqual(Value.int(7), vm.regGet(base - 4));
        }
    }
}
