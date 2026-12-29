//! Trace serialization integration and wire-contract tests.
const std = @import("std");
const ser = @import("traceser.zig");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const TraceCode = trace_code.TraceCode;
const trace_snapshot = @import("trace_snapshot.zig");
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const Value = value.Value;
const string = @import("string.zig");
const schema = ser.schema;
const format_version = ser.format_version;
const toSchemaConst = ser.toSchemaConst;
const toSchemaTrace = ser.toSchemaTrace;
const encodeFile = ser.encodeFile;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const Vm = @import("interp.zig").Vm;
const mahina_parser = @import("parser.zig");
const mahina_compiler = @import("compiler.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const io = @import("io.zig");

fn encodeVmTraces(gpa: std.mem.Allocator, vm: *Vm) ![]u8 {
    return vm.trace.encodeTraceFile(gpa);
}

/// Compile + run `source` with tracing on, then hand the populated VM to `check`
/// (still alive, so trace string consts and protos are valid). Mirrors the
/// recipe in `bench.zig`.
fn withRecordedVm(source: [:0]const u8, check: *const fn (vm: *Vm) anyerror!void) !void {
    const gpa = testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try mahina_parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    var sink_buf: [256]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;

    var chunk = try mahina_compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);

    try check(&vm);
}

test "real recorded numeric loop round-trips struct-exact (incl. proto id)" {
    const Check = struct {
        fn run(vm: *Vm) anyerror!void {
            try testing.expect(vm.trace.registry.cache.items.len >= 1);
            const orig = &vm.trace.registry.cache.items[0].code;

            const bytes = try encodeVmTraces(testing.allocator, vm);
            defer testing.allocator.free(bytes);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const file = try schema.TraceFile.decode(arena.allocator(), bytes);

            try testing.expectEqual(format_version, file.version);
            try testing.expectEqual(vm.trace.registry.cache.items.len, file.traces.len);
            const dec = file.traces[0];

            // Wire v5: the stable Trace.id rides the wire (exec logs join on it).
            try testing.expectEqual(vm.trace.registry.cache.items[0].id, dec.id);
            // Anchor: the in-memory pointer became a stable id.
            try testing.expectEqual(orig.anchor.proto.id, dec.anchor_proto_id);
            try testing.expectEqual(orig.anchor.pc, dec.anchor_pc);

            // Arrays: same lengths, byte-identical instruction fields.
            try testing.expectEqual(orig.instrs.len, dec.instrs.len);
            try testing.expectEqual(orig.consts.len, dec.consts.len);
            try testing.expectEqual(orig.entry_slots.len, dec.entry_slots.len);
            // Loop-carried writebacks are now slot-bound `phi` instrs in the stream,
            // so the instruction-field comparison below covers them too.
            for (orig.instrs, dec.instrs) |o, d| {
                try testing.expectEqual(@intFromEnum(o.op), d.op);
                try testing.expectEqual(o.a, d.a);
                try testing.expectEqual(o.b, d.b);
                try testing.expectEqual(o.aux, d.aux);
                try testing.expectEqual(@intFromEnum(o.ty), d.ty);
                try testing.expectEqual(o.snap, d.snap);
                try testing.expectEqual(o.ord, d.ord);
            }
            for (orig.entry_slots, dec.entry_slots) |o, d| try testing.expectEqual(o, d);
            // Wire v7: the mode rides along (an ordinary loop: entry replay).
            try testing.expectEqual(@intFromEnum(orig.deopt_mode), dec.deopt_mode);
            try testing.expectEqual(@intFromBool(orig.inline_effects), dec.inline_effects);

            // Wire v6 source mapping: every ordinal resolves to a bytecode in
            // the anchor proto, and the trace's `mul` maps back to line 3
            // (`n = n + i * 2`).
            try testing.expectEqual(orig.src_by_ord.len, dec.src_by_ord.len);
            try testing.expect(dec.src_by_ord.len > 1);
            const proto = orig.anchor.proto;
            var saw_mul = false;
            for (dec.instrs) |d| {
                if (d.ord == 0) continue;
                try testing.expect(d.ord < dec.src_by_ord.len);
                const sp = dec.src_by_ord[d.ord];
                try testing.expectEqual(proto.id, sp.proto_id);
                try testing.expect(sp.pc < proto.code.len);
                if (d.op == @intFromEnum(trace_ir.IrOp.mul)) {
                    try testing.expectEqual(@as(u32, 3), proto.spans[sp.pc].line);
                    saw_mul = true;
                }
            }
            try testing.expect(saw_mul);
        }
    };
    try withRecordedVm(
        \\local n = 0
        \\for i = 1, 2000 do
        \\  n = n + i * 2
        \\end
        \\print(n)
    , Check.run);
}

test "a recorded inline-effects trace round-trips its fact (doc 89 §6.17 P2)" {
    const Check = struct {
        fn run(vm: *Vm) anyerror!void {
            const bytes = try encodeVmTraces(testing.allocator, vm);
            defer testing.allocator.free(bytes);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const file = try schema.TraceFile.decode(arena.allocator(), bytes);
            try testing.expectEqual(vm.trace.registry.cache.items.len, file.traces.len);
            var n_inline: usize = 0;
            for (vm.trace.registry.cache.items, file.traces) |ct, dec| {
                try testing.expectEqual(@intFromEnum(ct.code.deopt_mode), dec.deopt_mode);
                try testing.expectEqual(@intFromBool(ct.code.inline_effects), dec.inline_effects);
                n_inline += @intFromBool(ct.code.inline_effects);
            }
            try testing.expect(n_inline >= 1);
        }
    };
    try withRecordedVm(
        \\local s = 0
        \\for i = 1, 300 do
        \\  local t = {}
        \\  t.v = i
        \\  s = s + t.v
        \\end
        \\print(s)
    , &Check.run);
}

test "real recorded trace with a string const round-trips the bytes" {
    const Check = struct {
        fn run(vm: *Vm) anyerror!void {
            try testing.expect(vm.trace.registry.cache.items.len >= 1);

            const bytes = try encodeVmTraces(testing.allocator, vm);
            defer testing.allocator.free(bytes);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const file = try schema.TraceFile.decode(arena.allocator(), bytes);

            // The loop body stores a string literal into a loop-carried slot, so
            // a heap_ref (string) const survives into the trace. Find it.
            var found = false;
            for (file.traces) |t| {
                for (t.consts) |c| {
                    if (c.tag == @intFromEnum(value.Tag.heap_ref)) {
                        try testing.expectEqualStrings("spark", c.body.ConstString.v);
                        found = true;
                    }
                }
            }
            try testing.expect(found);
        }
    };
    try withRecordedVm(
        \\local s = ""
        \\for i = 1, 2000 do
        \\  s = "spark"
        \\end
        \\print(s)
    , Check.run);
}

test "hand-built schema edge corpus round-trips byte-exact" {
    // Drives value ranges a normal program won't reliably emit: extreme ints,
    // negative aux, every const variant, FP specials, a string with NUL + high
    // bytes, and a multi-trace file. Pure schema-level (no VM) — proves the
    // generated codec covers the full wire range.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const nan_bits: u64 = 0x7ff8_0000_0000_0001; // a quiet NaN with payload
    const file: schema.TraceFile = .{
        .version = format_version,
        .traces = &.{
            .{
                .id = std.math.maxInt(u32),
                .anchor_proto_id = 0xDEAD_BEEF,
                .anchor_pc = 0,
                .peeled = 1, // doc 39 wire v3: the semantic peel byte
                .instrs = &.{
                    .{ .op = 0, .a = 0, .b = 0, .aux = std.math.minInt(i32), .ty = 0, .snap = 0, .ord = 0 },
                    .{ .op = 1, .a = 65535, .b = 65535, .aux = std.math.maxInt(i32), .ty = 5, .snap = 4294967295, .ord = 65535 },
                    .{ .op = 250, .a = 1, .b = 2, .aux = -1, .ty = 3, .snap = 7, .ord = 3 },
                    // a slot-bound φ (op 35) — the loop-carried writeback now rides the
                    // instr stream instead of a separate exit_stores array.
                    .{ .op = 35, .a = 0, .b = 1, .aux = 3, .ty = 1, .snap = 0, .ord = 0 },
                },
                .consts = &.{
                    .{ .tag = 0, .body = .{ .ConstNil = .{ .pad = 0 } } },
                    .{ .tag = 1, .body = .{ .ConstBool = .{ .v = 1 } } },
                    .{ .tag = 2, .body = .{ .ConstInt = .{ .v = std.math.minInt(i64) } } },
                    .{ .tag = 2, .body = .{ .ConstInt = .{ .v = std.math.maxInt(i64) } } },
                    .{ .tag = 3, .body = .{ .ConstFloat = .{ .v = -0.0 } } },
                    .{ .tag = 3, .body = .{ .ConstFloat = .{ .v = std.math.inf(f64) } } },
                    .{ .tag = 3, .body = .{ .ConstFloat = .{ .v = @bitCast(nan_bits) } } },
                    .{ .tag = 4, .body = .{ .ConstString = .{ .v = "a\x00b\xff\xfe" } } },
                    .{ .tag = 4, .body = .{ .ConstString = .{ .v = "" } } },
                },
                .entry_slots = &.{ 0, 1, 2, 3 },
                .src_by_ord = &.{
                    .{ .proto_id = 0, .pc = 0 },
                    .{ .proto_id = 0xDEAD_BEEF, .pc = std.math.maxInt(u32) },
                    .{ .proto_id = 2, .pc = 9 },
                    .{ .proto_id = 2, .pc = 10 },
                },
                // Wire v7: a committed trace's exit contract.
                .deopt_mode = 2,
                .inline_effects = 0,
                .exit_snapshots = &.{
                    .{ .resume_pc = 0, .slots_begin = 0, .slots_len = 2, .register_count = 4, .top = 65535, .frames_begin = 0, .frames_len = 0, .pops = 0, .flags = 0 },
                    .{ .resume_pc = std.math.maxInt(u32), .slots_begin = 2, .slots_len = 0, .register_count = 65535, .top = 0, .frames_begin = std.math.maxInt(u32), .frames_len = 255, .pops = 0, .flags = ser.snap_flag_coherent | ser.snap_flag_post },
                },
                .exit_snapshot_slots = &.{
                    .{ .slot = 0, .ref = 3 },
                    .{ .slot = 65535, .ref = 65535 },
                },
                // Wire v10: the field widths of a frame record.
                .exit_frames = &.{.{
                    .proto_id = std.math.maxInt(u32),
                    .base_off = std.math.maxInt(u32) - 1,
                    .caller_pc = std.math.maxInt(u32) - 2,
                    .closure = 65535,
                    .ret_dest = 65534,
                    .ret_count = 65533,
                    .protect = 255,
                    .cont = 254,
                    .phase = 253,
                }},
                .exit_snap_by_ord = &.{ 0, 1, 2, std.math.maxInt(u32) },
                // Wire v11: the frames open where the trace starts.
                .entry_pc = std.math.maxInt(u32) - 3,
                .glue_pops = &.{},
                .entry_frames = &.{ .{
                    .proto_id = std.math.maxInt(u32) - 4,
                    .base_off = 17,
                    .caller_pc = 18,
                    .closure = 0,
                    .ret_dest = 19,
                    .ret_count = 20,
                    .protect = 0,
                    .cont = 0,
                    .phase = 0,
                }, .{
                    .proto_id = 21,
                    .base_off = 22,
                    .caller_pc = std.math.maxInt(u32),
                    .closure = 0,
                    .ret_dest = 65535,
                    .ret_count = 23,
                    .protect = 0,
                    .cont = 0,
                    .phase = 0,
                } },
            },
            .{
                .id = 7,
                .anchor_proto_id = 1,
                .anchor_pc = 12345,
                .peeled = 0,
                .instrs = &.{.{ .op = 99, .a = 0, .b = 0, .aux = 0, .ty = 0, .snap = 0, .ord = 0 }},
                .consts = &.{},
                .entry_slots = &.{},
                .src_by_ord = &.{},
                // Wire v9: a trace with inline effects is a committed one
                // with the fact set.
                .deopt_mode = 2,
                .inline_effects = 1,
                .exit_snapshots = &.{.{ .resume_pc = 12345, .slots_begin = 0, .slots_len = 1, .register_count = 1, .top = 0, .frames_begin = 0, .frames_len = 0, .pops = 0, .flags = 0 }},
                .exit_snapshot_slots = &.{.{ .slot = 0, .ref = 0 }},
                .exit_frames = &.{},
                .exit_snap_by_ord = &.{},
                .entry_pc = 0,
                .entry_frames = &.{},
                .glue_pops = &.{},
            },
        },
    };

    const bytes = try file.encode(a);
    const got = try schema.TraceFile.decode(a, bytes);

    try testing.expectEqual(file.version, got.version);
    try testing.expectEqual(@as(usize, 2), got.traces.len);

    const t0 = got.traces[0];
    try testing.expectEqual(std.math.maxInt(u32), t0.id);
    try testing.expectEqual(@as(u32, 7), got.traces[1].id);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), t0.anchor_proto_id);
    try testing.expectEqual(@as(u8, 1), t0.peeled); // doc 39 wire v3
    try testing.expectEqual(std.math.minInt(i32), t0.instrs[0].aux);
    try testing.expectEqual(std.math.maxInt(i32), t0.instrs[1].aux);
    try testing.expectEqual(@as(u32, 4294967295), t0.instrs[1].snap);
    try testing.expectEqual(@as(u8, 250), t0.instrs[2].op);
    try testing.expectEqual(std.math.minInt(i64), t0.consts[2].body.ConstInt.v);
    try testing.expectEqual(std.math.maxInt(i64), t0.consts[3].body.ConstInt.v);
    // -0.0 must survive with its sign bit.
    try testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(t0.consts[4].body.ConstFloat.v)));
    try testing.expect(std.math.isPositiveInf(t0.consts[5].body.ConstFloat.v));
    try testing.expectEqual(nan_bits, @as(u64, @bitCast(t0.consts[6].body.ConstFloat.v)));
    try testing.expectEqualStrings("a\x00b\xff\xfe", t0.consts[7].body.ConstString.v);
    try testing.expectEqualStrings("", t0.consts[8].body.ConstString.v);
    try testing.expectEqual(@as(usize, 4), t0.entry_slots.len);
    // the slot-bound φ rode the instr stream (op 35, carries slot 3 via aux)
    try testing.expectEqual(@as(u8, 35), t0.instrs[3].op);
    try testing.expectEqual(@as(i32, 3), t0.instrs[3].aux);
    // Wire v7: the exit contract survives field for field.
    try testing.expectEqual(@as(u8, 2), t0.deopt_mode);
    try testing.expectEqual(@as(u8, 0), t0.inline_effects);
    try testing.expectEqual(@as(usize, 2), t0.exit_snapshots.len);
    try testing.expectEqual(std.math.maxInt(u32), t0.exit_snapshots[1].resume_pc);
    try testing.expectEqual(@as(u16, 65535), t0.exit_snapshots[0].top);
    try testing.expectEqual(@as(u16, 65535), t0.exit_snapshots[1].register_count);
    try testing.expectEqual(ser.snap_flag_coherent | ser.snap_flag_post, t0.exit_snapshots[1].flags);
    try testing.expectEqual(@as(u16, 65535), t0.exit_snapshot_slots[1].ref);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, std.math.maxInt(u32) }, t0.exit_snap_by_ord);
    // Wire v10: so do the frame records, at their fields' full widths.
    try testing.expectEqualDeep(file.traces[0].exit_snapshots, t0.exit_snapshots);
    try testing.expectEqualDeep(file.traces[0].exit_frames, t0.exit_frames);
    // Wire v11: and the entry state.
    try testing.expectEqual(std.math.maxInt(u32) - 3, t0.entry_pc);
    try testing.expectEqualDeep(file.traces[0].entry_frames, t0.entry_frames);

    const t1 = got.traces[1];
    try testing.expectEqual(@as(u8, 0), t1.peeled);
    try testing.expectEqual(@as(u32, 12345), t1.anchor_pc);
    try testing.expectEqual(@as(u8, 99), t1.instrs[0].op);
    try testing.expectEqual(@as(usize, 0), t1.consts.len);
    try testing.expectEqual(@as(u8, 2), t1.deopt_mode);
    try testing.expectEqual(@as(u8, 1), t1.inline_effects);
    try testing.expectEqual(@as(u32, 12345), t1.exit_snapshots[0].resume_pc);
    try testing.expectEqual(@as(u32, 0), t1.entry_pc);
    try testing.expectEqual(@as(usize, 0), t1.entry_frames.len);
    try testing.expectEqual(@as(usize, 1), t1.exit_snapshot_slots.len);
}

test "inlined frame stacks round-trip from a trace's own records (doc 89 §6.18, wire v10)" {
    const gpa = testing.allocator;
    var bcode = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var proto = bytecode.Proto{ .code = &bcode, .name = "frames", .id = 618 };
    // Built as the recorder builds them: an anchor-frame record, then two
    // records inside a protected call and a metamethod handler, which share
    // one stack, then one in an xpcall alone.
    const stack = [_]trace_snapshot.FrameRecord{
        .{ .proto_id = 7, .base_off = 10, .caller_pc = 4, .closure = 2, .ret_dest = 3, .ret_count = 1, .protect = .pcall },
        .{ .proto_id = 70_000, .base_off = 70_001, .caller_pc = 70_002, .closure = 5, .ret_dest = 6, .ret_count = 8, .cont = .finish_op, .phase = 1 },
    };
    const other = [_]trace_snapshot.FrameRecord{
        .{ .proto_id = 9, .base_off = 11, .caller_pc = 12, .closure = 13, .ret_dest = 14, .ret_count = 15, .protect = .xpcall },
    };
    var b = trace_snapshot.Builder.init(gpa, .{});
    defer b.deinit();
    _ = try b.addFramed(1, 4, &.{.{ .slot = 0, .ref = 1 }}, false, &.{});
    _ = try b.addBoundary(2, 5, &.{.{ .slot = 12, .ref = 3 }}, false, &stack, 4);
    _ = try b.addFramed(3, 5, &.{.{ .slot = 12, .ref = 4 }}, true, &stack);
    _ = try b.addFramed(4, 6, &.{}, false, &other);
    const owned = try b.finalize(gpa);
    defer owned.deinit(gpa);

    var entry: trace_snapshot.EntryFrames = .{ .leaf_pc = 30, .len = 1 };
    entry.buf[0] = .{ .proto_id = 31, .base_off = 32, .caller_pc = 33, .closure = 0, .ret_dest = 34, .ret_count = 1 };
    const code: TraceCode = .{
        .anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id },
        .entry_frames = entry,
        .instrs = &.{},
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
        .deopt_mode = .committed,
        .exit_snapshots = owned.snapshots,
        .exit_snapshot_slots = owned.snapshot_slots,
        .exit_frames = owned.frames,
    };
    const bytes = try encodeFile(gpa, &.{.{ .id = 1, .code = &code }});
    defer gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const file = try schema.TraceFile.decode(arena.allocator(), bytes);
    const dec = file.traces[0];

    try testing.expectEqualDeep(@as([]const schema.SnapFrame, &.{
        .{ .proto_id = 7, .base_off = 10, .caller_pc = 4, .closure = 2, .ret_dest = 3, .ret_count = 1, .protect = 1, .cont = 0, .phase = 0 },
        .{ .proto_id = 70_000, .base_off = 70_001, .caller_pc = 70_002, .closure = 5, .ret_dest = 6, .ret_count = 8, .protect = 0, .cont = 1, .phase = 1 },
        .{ .proto_id = 9, .base_off = 11, .caller_pc = 12, .closure = 13, .ret_dest = 14, .ret_count = 15, .protect = 2, .cont = 0, .phase = 0 },
    }), dec.exit_frames);
    try testing.expectEqualDeep(@as([]const schema.SnapRecord, &.{
        .{ .resume_pc = 1, .slots_begin = 0, .slots_len = 1, .register_count = 4, .top = 0, .frames_begin = 0, .frames_len = 0, .pops = 0, .flags = 0 },
        .{ .resume_pc = 2, .slots_begin = 1, .slots_len = 1, .register_count = 5, .top = 4, .frames_begin = 0, .frames_len = 2, .pops = 0, .flags = 0 },
        .{ .resume_pc = 3, .slots_begin = 2, .slots_len = 1, .register_count = 5, .top = 0, .frames_begin = 0, .frames_len = 2, .pops = 0, .flags = ser.snap_flag_post },
        .{ .resume_pc = 4, .slots_begin = 3, .slots_len = 0, .register_count = 6, .top = 0, .frames_begin = 2, .frames_len = 1, .pops = 0, .flags = 0 },
    }), dec.exit_snapshots);
    try testing.expectEqual(@as(usize, 0), dec.glue_pops.len);
    // Wire v11 (doc 89 §6.19): the frames the trace starts in.
    try testing.expectEqual(@as(u32, 30), dec.entry_pc);
    try testing.expectEqualDeep(@as([]const schema.SnapFrame, &.{
        .{ .proto_id = 31, .base_off = 32, .caller_pc = 33, .closure = 0, .ret_dest = 34, .ret_count = 1, .protect = 0, .cont = 0, .phase = 0 },
    }), dec.entry_frames);
}

test "wire v13 preserves a glue prefix, shared records and a pop-only leaf" {
    const gpa = testing.allocator;
    var callee_code = [_]bytecode.Instr{bytecode.Instr.op0(.halt)};
    var caller_code: [20]bytecode.Instr = @splat(bytecode.Instr.op0(.halt));
    var ancestor_code: [8]bytecode.Instr = @splat(bytecode.Instr.op0(.halt));
    var anchor = bytecode.Proto{ .code = &callee_code, .name = "callee", .id = 618 };
    var caller = bytecode.Proto{ .code = &caller_code, .name = "caller", .id = 70_001, .num_registers = 6 };
    var ancestor = bytecode.Proto{ .code = &ancestor_code, .name = "ancestor", .id = 70_002, .num_registers = 10 };
    var records = [_]trace_snapshot.Snapshot{
        .{ .resume_pc = 1, .slots_begin = 0, .slots_len = 1, .register_count = 5, .frames_len = 1, .pops = 1 },
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 1, .register_count = 5, .frames_len = 1, .pops = 1, .post = true },
        // Only the first real return has run: this pc is in caller, not ancestor or anchor.
        .{ .resume_pc = 19, .slots_begin = 1, .slots_len = 1, .register_count = 6, .pops = 1 },
    };
    var slots = [_]trace_snapshot.SnapshotSlot{ .{ .slot = 28, .ref = 3 }, .{ .slot = 12, .ref = 4 } };
    var frames = [_]trace_snapshot.FrameRecord{.{ .proto_id = 801, .base_off = 26, .caller_pc = 8, .closure = 2, .ret_dest = 3, .ret_count = 1 }};
    var by_ord = [_]trace_ir.SnapIdx{ 0, 1, 2, 3 };
    var instrs = [_]trace_ir.IrInstr{
        .{ .op = .slot_load, .aux = 10 },
        .{ .op = .slot_load, .aux = 11 },
        .{ .op = .slot_load, .aux = 12 },
        .{ .op = .slot_load, .aux = 13 },
        .{ .op = .slot_load, .aux = 14 },
        .{ .op = .guard_int, .a = 3, .snap = 1, .ord = 1 },
        .{ .op = .guard_int, .a = 3, .snap = 2, .ord = 2 },
        .{ .op = .guard_int, .a = 4, .snap = 3, .ord = 3 },
    };
    const code: TraceCode = .{
        .anchor = .{ .proto = &anchor, .pc = 0, .proto_id = anchor.id },
        .instrs = &instrs,
        .consts = &.{},
        .entry_slots = &.{},
        .entry_guards = &.{},
        .deopt_mode = .committed,
        .exit_snapshots = &records,
        .exit_snapshot_slots = &slots,
        .exit_frames = &frames,
        .exit_snap_by_ord = &by_ord,
        .glue = .{
            .pops = .{
                .{ .parent_proto = &caller, .parent_resume_pc = 4, .shift = 6, .ret_dest = 2, .ret_count = 1 },
                .{ .parent_proto = &ancestor, .parent_resume_pc = 7, .shift = 10, .ret_dest = 4, .ret_count = 3 },
                undefined,
                undefined,
            },
            .pop_count = 2,
            .total_pop_shift = 16,
            .target_base_shift = 0,
            .target_proto = &ancestor,
        },
    };
    const bytes = try encodeFile(gpa, &.{.{ .id = 42, .code = &code }});
    defer gpa.free(bytes);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const file = try schema.TraceFile.decode(arena.allocator(), bytes);
    try testing.expectEqual(@as(u32, 13), file.version);
    try testing.expectEqual(@as(usize, 1), file.traces.len);
    const dec = file.traces[0];
    try testing.expectEqual(@as(u32, 42), dec.id);
    try testing.expectEqual(@as(u32, 618), dec.anchor_proto_id);
    try testing.expectEqualDeep(@as([]const schema.GluePop, &.{
        .{ .parent_proto_id = 70_001, .parent_resume_pc = 4, .shift = 6, .ret_dest = 2, .ret_count = 1 },
        .{ .parent_proto_id = 70_002, .parent_resume_pc = 7, .shift = 10, .ret_dest = 4, .ret_count = 3 },
    }), dec.glue_pops);
    try testing.expectEqualDeep(@as([]const schema.SnapRecord, &.{
        .{ .resume_pc = 1, .slots_begin = 0, .slots_len = 1, .register_count = 5, .top = 0, .frames_begin = 0, .frames_len = 1, .flags = 0, .pops = 1 },
        .{ .resume_pc = 2, .slots_begin = 0, .slots_len = 1, .register_count = 5, .top = 0, .frames_begin = 0, .frames_len = 1, .flags = ser.snap_flag_post, .pops = 1 },
        .{ .resume_pc = 19, .slots_begin = 1, .slots_len = 1, .register_count = 6, .top = 0, .frames_begin = 0, .frames_len = 0, .flags = 0, .pops = 1 },
    }), dec.exit_snapshots);
    try testing.expectEqualDeep(@as([]const schema.SnapSlot, &.{ .{ .slot = 28, .ref = 3 }, .{ .slot = 12, .ref = 4 } }), dec.exit_snapshot_slots);
    try testing.expectEqualDeep(@as([]const schema.SnapFrame, &.{.{
        .proto_id = 801,
        .base_off = 26,
        .caller_pc = 8,
        .closure = 2,
        .ret_dest = 3,
        .ret_count = 1,
        .protect = 0,
        .cont = 0,
        .phase = 0,
    }}), dec.exit_frames);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, dec.exit_snap_by_ord);
    for (dec.instrs[5..], 1..) |ins, i| try testing.expectEqual(@as(u32, @intCast(i)), ins.snap);
    const again = try file.encode(gpa);
    defer gpa.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "wire enum ordinals are a pinned contract (mirrored by viz/src/enums.ts)" {
    // The wire stores `op`, `ty`, and `tag` as raw u8 ordinals; the visualiser
    // (viz/src/enums.ts) maps them back to names by *position*. The round-trip
    // tests above only check ordinals survive encode→decode (relative), so they
    // would NOT catch a reordering of these enums — which would silently desync
    // the TS name tables. This test pins the absolute ordinals: reorder/insert an
    // enum member and this fails, signalling that viz/src/enums.ts must change in
    // lockstep. (If you add a member at the end, extend both this test and
    // enums.ts.) See docs/design/04-snapshot-replay-schema.md.
    const IrOp = trace_ir.IrOp;
    try testing.expectEqual(@as(u8, 0), @intFromEnum(IrOp.slot_load));
    try testing.expectEqual(@as(u8, 1), @intFromEnum(IrOp.konst));
    try testing.expectEqual(@as(u8, 2), @intFromEnum(IrOp.add));
    try testing.expectEqual(@as(u8, 3), @intFromEnum(IrOp.sub));
    try testing.expectEqual(@as(u8, 4), @intFromEnum(IrOp.mul));
    try testing.expectEqual(@as(u8, 5), @intFromEnum(IrOp.div));
    try testing.expectEqual(@as(u8, 6), @intFromEnum(IrOp.idiv));
    try testing.expectEqual(@as(u8, 7), @intFromEnum(IrOp.mod));
    try testing.expectEqual(@as(u8, 8), @intFromEnum(IrOp.pow));
    try testing.expectEqual(@as(u8, 9), @intFromEnum(IrOp.band));
    try testing.expectEqual(@as(u8, 10), @intFromEnum(IrOp.bor));
    try testing.expectEqual(@as(u8, 11), @intFromEnum(IrOp.bxor));
    try testing.expectEqual(@as(u8, 12), @intFromEnum(IrOp.shl));
    try testing.expectEqual(@as(u8, 13), @intFromEnum(IrOp.shr));
    try testing.expectEqual(@as(u8, 14), @intFromEnum(IrOp.neg));
    try testing.expectEqual(@as(u8, 15), @intFromEnum(IrOp.not));
    try testing.expectEqual(@as(u8, 16), @intFromEnum(IrOp.bnot));
    try testing.expectEqual(@as(u8, 17), @intFromEnum(IrOp.eq));
    try testing.expectEqual(@as(u8, 18), @intFromEnum(IrOp.ne));
    try testing.expectEqual(@as(u8, 19), @intFromEnum(IrOp.lt));
    try testing.expectEqual(@as(u8, 20), @intFromEnum(IrOp.le));
    try testing.expectEqual(@as(u8, 21), @intFromEnum(IrOp.guard_int));
    try testing.expectEqual(@as(u8, 22), @intFromEnum(IrOp.guard_float));
    try testing.expectEqual(@as(u8, 23), @intFromEnum(IrOp.guard_number));
    try testing.expectEqual(@as(u8, 24), @intFromEnum(IrOp.guard_true));
    try testing.expectEqual(@as(u8, 25), @intFromEnum(IrOp.guard_false));
    try testing.expectEqual(@as(u8, 26), @intFromEnum(IrOp.aref));
    try testing.expectEqual(@as(u8, 27), @intFromEnum(IrOp.aload));
    try testing.expectEqual(@as(u8, 28), @intFromEnum(IrOp.astore));
    try testing.expectEqual(@as(u8, 29), @intFromEnum(IrOp.guard_table));
    try testing.expectEqual(@as(u8, 30), @intFromEnum(IrOp.guard_lane));
    try testing.expectEqual(@as(u8, 31), @intFromEnum(IrOp.guard_bounds));
    try testing.expectEqual(@as(u8, 32), @intFromEnum(IrOp.guard_present));
    try testing.expectEqual(@as(u8, 33), @intFromEnum(IrOp.guard_fits));
    try testing.expectEqual(@as(u8, 34), @intFromEnum(IrOp.loop));
    try testing.expectEqual(@as(u8, 35), @intFromEnum(IrOp.phi));
    try testing.expectEqual(@as(u8, 36), @intFromEnum(IrOp.preheader));
    try testing.expectEqual(@as(u8, 37), @intFromEnum(IrOp.int_of_float));
    try testing.expectEqual(@as(u8, 38), @intFromEnum(IrOp.guard_append));
    try testing.expectEqual(@as(u8, 39), @intFromEnum(IrOp.astore_append));
    try testing.expectEqual(@as(u8, 40), @intFromEnum(IrOp.guard_func));
    try testing.expectEqual(@as(u8, 41), @intFromEnum(IrOp.href));
    try testing.expectEqual(@as(u8, 42), @intFromEnum(IrOp.hload));
    try testing.expectEqual(@as(u8, 43), @intFromEnum(IrOp.hstore));
    try testing.expectEqual(@as(u8, 44), @intFromEnum(IrOp.guard_hash));
    try testing.expectEqual(@as(u8, 45), @intFromEnum(IrOp.guard_builtin));
    try testing.expectEqual(@as(u8, 46), @intFromEnum(IrOp.fsqrt));
    try testing.expectEqual(@as(u8, 47), @intFromEnum(IrOp.sar));
    // Flattened-grid cell access (doc 14, Phase 8), appended after `sar` so wire
    // ordinals 0..47 are undisturbed.
    try testing.expectEqual(@as(u8, 48), @intFromEnum(IrOp.garow));
    try testing.expectEqual(@as(u8, 49), @intFromEnum(IrOp.gcell));
    try testing.expectEqual(@as(u8, 50), @intFromEnum(IrOp.gload));
    try testing.expectEqual(@as(u8, 51), @intFromEnum(IrOp.gstore));
    try testing.expectEqual(@as(u8, 52), @intFromEnum(IrOp.guard_grid));
    try testing.expectEqual(@as(u8, 53), @intFromEnum(IrOp.guard_stride));
    try testing.expectEqual(@as(u8, 54), @intFromEnum(IrOp.guard_gcol));
    try testing.expectEqual(@as(u8, 55), @intFromEnum(IrOp.guard_gpresent));
    // Nested-loop trace linking (doc 15, Phase 2), appended after `guard_gpresent`
    // so wire ordinals 0..55 are undisturbed.
    try testing.expectEqual(@as(u8, 56), @intFromEnum(IrOp.link));
    // Builtin recording breadth (doc 23, arc A), appended after `link` so wire
    // ordinals 0..56 are undisturbed.
    try testing.expectEqual(@as(u8, 57), @intFromEnum(IrOp.alen));
    try testing.expectEqual(@as(u8, 58), @intFromEnum(IrOp.fsin));
    try testing.expectEqual(@as(u8, 59), @intFromEnum(IrOp.fcos));
    // Deterministic on-trace allocation (doc 24, arc B), appended after `fcos`
    // so wire ordinals 0..59 are undisturbed.
    try testing.expectEqual(@as(u8, 60), @intFromEnum(IrOp.tostr_int));
    try testing.expectEqual(@as(u8, 61), @intFromEnum(IrOp.tostr_num));
    try testing.expectEqual(@as(u8, 62), @intFromEnum(IrOp.slen));
    try testing.expectEqual(@as(u8, 63), @intFromEnum(IrOp.guard_string));
    try testing.expectEqual(@as(u8, 64), @intFromEnum(IrOp.guard_gc));
    try testing.expectEqual(@as(u8, 65), @intFromEnum(IrOp.ssub));
    try testing.expectEqual(@as(u8, 66), @intFromEnum(IrOp.srev));
    try testing.expectEqual(@as(u8, 67), @intFromEnum(IrOp.schar1));
    try testing.expectEqual(@as(u8, 68), @intFromEnum(IrOp.srep2));
    // Non-pattern string surface completion (doc 26), appended after `srep2`
    // so wire ordinals 0..68 are undisturbed.
    try testing.expectEqual(@as(u8, 69), @intFromEnum(IrOp.supper));
    try testing.expectEqual(@as(u8, 70), @intFromEnum(IrOp.slower));
    try testing.expectEqual(@as(u8, 71), @intFromEnum(IrOp.scp));
    // Doc 30: pattern-engine + str2num callouts, appended after `scp`.
    try testing.expectEqual(@as(u8, 72), @intFromEnum(IrOp.sfindp));
    try testing.expectEqual(@as(u8, 73), @intFromEnum(IrOp.smatch));
    try testing.expectEqual(@as(u8, 74), @intFromEnum(IrOp.sgmatch));
    try testing.expectEqual(@as(u8, 75), @intFromEnum(IrOp.scap_int));
    try testing.expectEqual(@as(u8, 76), @intFromEnum(IrOp.scap_str));
    try testing.expectEqual(@as(u8, 77), @intFromEnum(IrOp.str2num_i));
    try testing.expectEqual(@as(u8, 78), @intFromEnum(IrOp.str2num_f));
    try testing.expectEqual(@as(u8, 79), @intFromEnum(IrOp.sgm_setpos));
    try testing.expectEqual(@as(u8, 80), @intFromEnum(IrOp.guard_sid));
    // Doc 35: rounding builtins (float→int).
    try testing.expectEqual(@as(u8, 81), @intFromEnum(IrOp.ffloor));
    try testing.expectEqual(@as(u8, 82), @intFromEnum(IrOp.fceil));
    // Doc 43 P5: closed-upvalue-cell family, appended after `fceil`.
    try testing.expectEqual(@as(u8, 83), @intFromEnum(IrOp.uref));
    try testing.expectEqual(@as(u8, 84), @intFromEnum(IrOp.uload));
    try testing.expectEqual(@as(u8, 85), @intFromEnum(IrOp.ustore));
    // Doc 44 P0: the one-shot head-trace terminator.
    try testing.expectEqual(@as(u8, 86), @intFromEnum(IrOp.terminal));
    try testing.expectEqual(@as(u8, 87), @intFromEnum(IrOp.guard_absent));
    // Doc 45 D3: identity-bearing table effects (precise traces only).
    try testing.expectEqual(@as(u8, 88), @intFromEnum(IrOp.tnew));
    try testing.expectEqual(@as(u8, 89), @intFromEnum(IrOp.tset));
    // Doc 57: value-specialized primitive pins.
    try testing.expectEqual(@as(u8, 90), @intFromEnum(IrOp.guard_is_nil));
    try testing.expectEqual(@as(u8, 91), @intFromEnum(IrOp.guard_is_false));
    try testing.expectEqual(@as(u8, 92), @intFromEnum(IrOp.guard_is_true));
    // Doc 63 §5.1: host calls from precise traces.
    try testing.expectEqual(@as(u8, 93), @intFromEnum(IrOp.guard_native));
    try testing.expectEqual(@as(u8, 94), @intFromEnum(IrOp.call_host));
    try testing.expectEqual(@as(u8, 95), @intFromEnum(IrOp.guard_host_epoch));
    try testing.expectEqual(@as(u8, 96), @intFromEnum(IrOp.host_result));
    // Numeric-for step-direction guards (LuaJIT `rec_for_check`).
    try testing.expectEqual(@as(u8, 97), @intFromEnum(IrOp.guard_step_up));
    try testing.expectEqual(@as(u8, 98), @intFromEnum(IrOp.guard_step_down));
    try testing.expectEqual(@as(u8, 99), @intFromEnum(IrOp.guard_for_nov));
    // Doc 63 §5.10.7: the type-only bool guard.
    try testing.expectEqual(@as(u8, 100), @intFromEnum(IrOp.guard_bool));
    // Doc 82 §5: the template join.
    try testing.expectEqual(@as(u8, 101), @intFromEnum(IrOp.sjpart));
    try testing.expectEqual(@as(u8, 102), @intFromEnum(IrOp.sjoin));
    // Wire ordinal 103 is retired.
    try testing.expectEqual(@as(u8, 104), @intFromEnum(IrOp.load_meta));
    try testing.expectEqual(@as(u8, 105), @intFromEnum(IrOp.uvload));
    try testing.expectEqual(@as(u8, 106), @intFromEnum(IrOp.guard_uvslot));
    try testing.expectEqual(@as(u8, 107), @intFromEnum(IrOp.iabs));
    try testing.expectEqual(@as(u8, 108), @intFromEnum(IrOp.fabs));
    try testing.expectEqual(@as(u8, 109), @intFromEnum(IrOp.imin));
    try testing.expectEqual(@as(u8, 110), @intFromEnum(IrOp.imax));
    try testing.expectEqual(@as(u8, 111), @intFromEnum(IrOp.fmin));
    try testing.expectEqual(@as(u8, 112), @intFromEnum(IrOp.fmax));
    try testing.expectEqual(@as(u8, 113), @intFromEnum(IrOp.fexp));
    try testing.expectEqual(@as(u8, 114), @intFromEnum(IrOp.flog));
    try testing.expectEqual(@as(u8, 115), @intFromEnum(IrOp.flogb));
    try testing.expectEqual(@as(u8, 116), @intFromEnum(IrOp.ftan));
    try testing.expectEqual(@as(u8, 117), @intFromEnum(IrOp.fasin));
    try testing.expectEqual(@as(u8, 118), @intFromEnum(IrOp.facos));
    try testing.expectEqual(@as(u8, 119), @intFromEnum(IrOp.fatan2));
    try testing.expectEqual(@as(u8, 120), @intFromEnum(IrOp.rem));
    try testing.expectEqual(@as(u8, 121), @intFromEnum(IrOp.ult));
    try testing.expectEqual(@as(u8, 122), @intFromEnum(IrOp.ftrunc));
    try testing.expectEqual(@as(u8, 123), @intFromEnum(IrOp.fmodf_frac));
    try testing.expectEqual(@as(u8, 124), @intFromEnum(IrOp.tis_frozen));
    try testing.expectEqual(@as(u8, 125), @intFromEnum(IrOp.scodes_step));
    try testing.expectEqual(@as(u8, 126), @intFromEnum(IrOp.tbounds));
    try testing.expectEqual(@as(u8, 127), @intFromEnum(IrOp.tconcat));
    try testing.expectEqual(@as(u8, 128), @intFromEnum(IrOp.sgsub));
    try testing.expectEqual(@as(u8, 129), @intFromEnum(IrOp.sfmt_arg));
    try testing.expectEqual(@as(u8, 130), @intFromEnum(IrOp.sfmt));
    try testing.expectEqual(@as(u8, 131), @intFromEnum(IrOp.tnext));
    try testing.expectEqual(@as(u8, 132), @intFromEnum(IrOp.kvload));
    try testing.expectEqual(@as(u8, 133), @intFromEnum(IrOp.tclone));
    try testing.expectEqual(@as(u8, 134), @intFromEnum(IrOp.tfreeze));
    try testing.expectEqual(@as(u8, 135), @intFromEnum(IrOp.tinsert));
    try testing.expectEqual(@as(u8, 136), @intFromEnum(IrOp.tremove));
    try testing.expectEqual(@as(u8, 137), @intFromEnum(IrOp.tmove));
    try testing.expectEqual(@as(u8, 138), @intFromEnum(IrOp.tsort));
    try testing.expectEqual(@as(u8, 139), @intFromEnum(IrOp.sconcat));
    try testing.expectEqual(@as(u8, 140), @intFromEnum(IrOp.tsetmt));
    try testing.expectEqual(@as(u8, 141), @intFromEnum(IrOp.sencode));
    try testing.expectEqual(@as(u8, 142), @intFromEnum(IrOp.sdecode));
    try testing.expectEqual(@as(u8, 143), @intFromEnum(IrOp.tlen));
    try testing.expectEqual(@as(u8, 144), @intFromEnum(IrOp.guard_room));
    try testing.expectEqual(@as(u8, 145), @intFromEnum(IrOp.tset_run));
    try testing.expectEqual(@as(u8, 146), @intFromEnum(IrOp.guard_bytes));
    try testing.expectEqual(@as(u8, 147), @intFromEnum(IrOp.blen));
    try testing.expectEqual(@as(u8, 148), @intFromEnum(IrOp.bload));
    try testing.expectEqual(@as(u8, 149), @intFromEnum(IrOp.bstore));
    // Exhaustiveness: if a member is added/removed, this count changes and forces
    // both this test and enums.ts to be revisited.
    try testing.expectEqual(@as(usize, 149), @typeInfo(IrOp).@"enum".field_names.len);

    // Wire v7: `Trace.deopt_mode`. Wire v9 retired `precise` (1); the
    // number is not reused.
    const DeoptMode = @import("trace_snapshot.zig").DeoptMode;
    try testing.expectEqual(@as(u8, 0), @intFromEnum(DeoptMode.entry_replay));
    try testing.expectEqual(@as(u8, 2), @intFromEnum(DeoptMode.committed));
    try testing.expectEqual(@as(usize, 2), @typeInfo(DeoptMode).@"enum".field_names.len);
    try testing.expectEqual(@as(u32, 13), format_version);

    const ObsType = trace_ir.ObsType;
    try testing.expectEqual(@as(u8, 0), @intFromEnum(ObsType.unknown));
    try testing.expectEqual(@as(u8, 1), @intFromEnum(ObsType.int));
    try testing.expectEqual(@as(u8, 2), @intFromEnum(ObsType.float));
    try testing.expectEqual(@as(u8, 3), @intFromEnum(ObsType.boolean));
    try testing.expectEqual(@as(u8, 4), @intFromEnum(ObsType.nil));
    try testing.expectEqual(@as(u8, 5), @intFromEnum(ObsType.heap));
    try testing.expectEqual(@as(usize, 6), @typeInfo(ObsType).@"enum".field_names.len);

    const Tag = value.Tag;
    try testing.expectEqual(@as(u8, 0), @intFromEnum(Tag.nil));
    try testing.expectEqual(@as(u8, 1), @intFromEnum(Tag.boolean));
    try testing.expectEqual(@as(u8, 2), @intFromEnum(Tag.int));
    try testing.expectEqual(@as(u8, 3), @intFromEnum(Tag.float));
    try testing.expectEqual(@as(u8, 4), @intFromEnum(Tag.heap_ref));
    // 5: transient grid row handle (doc 14), appended so existing wire ordinals
    // 0..4 are undisturbed. Never serialized (inflates to a table first), but the
    // ordinal is pinned to keep value.Tag and enums.ts in lockstep.
    try testing.expectEqual(@as(u8, 5), @intFromEnum(Tag.row_view));
    try testing.expectEqual(@as(usize, 6), @typeInfo(Tag).@"enum".field_names.len);
}
