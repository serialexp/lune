//! Tests for `interp.zig` — native.
//!
//! Extracted verbatim from `interp.zig`; bodies are unchanged.
//! Shared harness lives in `interp_testutil.zig`.

const interp = @import("interp.zig");
const std = @import("std");
const bytecode = @import("bytecode.zig");
const arith = @import("arith.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const gc = @import("gc.zig");
const object = @import("object.zig");
const string = @import("string.zig");
const table = @import("table.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const trace = @import("trace.zig");
const irinterp = @import("irinterp.zig");
const execlog = @import("execlog.zig");
const compiler = @import("compiler.zig");
const io = @import("io.zig");
const stdmath = @import("stdlib/math.zig");
const stdtable = @import("stdlib/table.zig");
const stdbase = @import("stdlib/base.zig");
const stdbasic = @import("stdlib/basic.zig");
const stdstring = @import("stdlib/string.zig");
const stderrors = @import("stdlib/errors.zig");
const stddebug = @import("stdlib/debug.zig");
const stdload = @import("stdlib/load.zig");
const stdpackage = @import("stdlib/package.zig");
const unicode_case = @import("gen/unicode_case.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const Closure = function.Closure;
const RegWindow = regwindow.RegWindow;
const testing = std.testing;

const Error = interp.Error;
const Vm = interp.Vm;
const lenOf = interp.lenOf;

const util = @import("interp_testutil.zig");
const TraceMode = util.TraceMode;
const expectProgram = util.expectProgram;
const expectProgramTuned = util.expectProgramTuned;
const expectTier0Equiv = util.expectTier0Equiv;
const runCaptured = util.runCaptured;
const runExecForTrace = util.runExecForTrace;
const runNativeForTrace = util.runNativeForTrace;

// ---------------------------------------------------------------------------
// Tier-1b (native codegen) integration — the compiled trace must be *invisible*:
// identical output to tier-0 / tier-1a, plus the same deopt behaviour. The broad
// `expectProgram` matrix already exercises `.record_execute_native` across every
// program test (silent tier-1a fallback where a trace leaves the int/bool subset);
// these focused tests assert the decisive internal signal — that a supported loop
// was *actually lowered to machine code* (`.compiled`), and an unsupported one is
// terminally `.unsupported`.
// ---------------------------------------------------------------------------

test "native: a hot integer for-loop is lowered to machine code and matches tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + i end
        \\print(acc)
    , &sink);
    defer chunk.deinit();

    // Same result tier-0 produces — and the decisive signal that it ran natively.
    try testing.expectEqualStrings("5050\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "native: a loop that only rotates its locals compiles (typed carried loads) and matches tier-0" {
    // `a, b, c, d = b, c, d, a + i` inspects only `a`. The other three are
    // copied into each other's slots, so before the recorder typed the loads
    // they carry, the loop's φs were untyped and native refused the trace.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b, c, d = 1, 2, 3, 4
        \\for i = 1, 100 do a, b, c, d = b, c, d, a + i end
        \\print(a, b, c, d)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("1226\t1252\t1278\t1304\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "native: a float rotation compiles (typed carried loads, float)" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b, c = 0.5, 1.5, 2.5
        \\for i = 1, 100 do a, b, c = b, c, a + 0.25 end
        \\print(a, b, c)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("9.75\t10.75\t9\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "typed carried loads: rotated locals byte-identical across all modes, including a type change" {
    try expectProgram(
        \\local a, b, c, d = 1, 2, 3, 4
        \\for i = 1, 100 do a, b, c, d = b, c, d, a + i end
        \\print(a, b, c, d)
    , "1226\t1252\t1278\t1304\n");
    // A rotated int becomes a float mid-run: the carried load's guard fails
    // and the run continues correctly wherever it lands.
    try expectProgram(
        \\local a, b, c = 1, 2, 3
        \\for i = 1, 300 do a, b, c = b, c, a + 1 if i == 150 then b = b + 0.5 end end
        \\print(a, b, c)
    , "101\t102.5\t103\n");
}

test "native: a table rotation compiles (typed carried loads, guard_table)" {
    // Only `a` is read (through its hash part); `b` and `c` are copies the
    // recorder types at the close, so native carries all three as heap φs.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b, c = {x = 1}, {x = 2}, {x = 3}
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + a.x end
        \\print(s, a.x, b.x, c.x)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("200\t2\t3\t1\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "native: a table rotation read and written as arrays compiles (carried-heap array path)" {
    // `a` is indexed through its array part: native re-reads the CURRENT
    // table's lane, asize and data base every iteration (doc 63 §5.10.7).
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b, c = {1, 2}, {3, 4}, {5, 6}
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + a[1] a[2] = a[2] + 1 end
        \\print(s, a[1], a[2], b[2], c[2])
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("300\t3\t38\t39\t35\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "aref CSE: a store into a hole sets presence; a store behind a read of its slot skips it" {
    // `t[2] = i  s = s + t[2]` shares one aref between the store and the read.
    // Each outer pass makes t[2] a hole again, so the store's presence bit is
    // the only thing that makes the read see it: the guard_present after the
    // store must not count as proof for it.
    try expectProgram(
        \\local s = 0
        \\for j = 1, 60 do
        \\  local t = {1, 2, 3}
        \\  t[2] = nil
        \\  for i = 1, 60 do t[2] = i s = s + t[2] end
        \\  s = s + #t
        \\end
        \\print(s)
    , "109980\n");
    // `t[k] = t[k] + 1` over a sparse int array: read, then store to the same
    // aref; the read's guard_present proves the slot, so no bit is set.
    try expectProgram(
        \\local t = {}
        \\for k = 1, 8 do t[k] = k end
        \\t[3] = nil
        \\local s = 0
        \\for i = 1, 400 do
        \\  local k = i % 8 + 1
        \\  if t[k] then t[k] = t[k] + 1 s = s + t[k] end
        \\end
        \\print(s, t[1], t[3], t[8])
    , "10575\t51\tnil\t58\n");
}

test "native: constant-key reads and writes on a .value-lane array compile and match" {
    // `t[1]`/`t[3]` address `[data + k*16]` with no index register: the tag
    // check, the int and float payload loads, and both tagged stores.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const src =
        \\local t = {1, "x", 2.5}
        \\local s = 0
        \\for i = 1, 100 do s = s + t[1] + t[3] t[1] = i t[3] = i * 0.5 end
        \\print(s, t[1], t[2], t[3])
    ;
    const want = "7428.5\t100\tx\t50\n";
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.coverage = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(want, sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
    // A misaddressed element fails its tag check and still prints the right
    // answer through tier-0; the loop must stay on the trace instead.
    var traced: u64 = 0;
    var fallback: u64 = 0;
    var it = vm.trace.coverage.iterator();
    while (it.next()) |e| {
        traced +|= e.value_ptr.traced;
        fallback +|= e.value_ptr.fallback;
    }
    try testing.expectEqual(@as(u64, 0), fallback);
    try testing.expect(traced > 0);
    try expectProgram(src, want);
}

test "native: a table read only through hoisted bases gives up its register under pressure" {
    // Doc 63 register pressure, item 2. `pts` is invariant and every body
    // read of it goes through its hoisted `data`/`len` bases, so when the
    // integer `%` and the element reads run out of registers it moves to a
    // frame cell, which the prologue checks it from. The element hole at 40
    // takes the `c == nil` side exit from that layout, the `break` the loop
    // exit, and a second call re-enters the compiled trace.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const src =
        \\local pts = {}
        \\for i = 1, 64 do pts[i] = {i, 2 * i, 3 * i} end
        \\pts[40] = {40, 80}
        \\local function r(n, cap)
        \\  local s, h = 0, 0
        \\  for j = 1, n do
        \\    local p = pts[(j % 64) + 1]
        \\    local c = p[3]
        \\    if c then s = s + p[1] + p[2] + c else h = h + p[2] end
        \\    if s > cap then break end
        \\  end
        \\  return s, h
        \\end
        \\print(r(1000, 150000))
        \\print(r(300, 1e9))
    ;
    const want = "150042\t960\n54924\t400\n";
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.coverage = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(want, sink.buffered());
    for (vm.trace.registry.cache.items) |e| try testing.expect(e.native == .compiled);
    var traced: u64 = 0;
    var it = vm.trace.coverage.iterator();
    while (it.next()) |e| traced +|= e.value_ptr.traced;
    try testing.expect(traced > 0);
    try expectProgram(src, want);
}

test "native: constant operands lower as immediates and match" {
    // Konsts that fit a sign-extended imm32 (`Loc.imm`) on either side of
    // `sub` and a compare, as `imul`'s third operand, as every leg of a
    // constant shift count (in range, past 63, negative, past -63, `~>>`'s
    // sign fill), at both ends of the imm32 range (2^31 itself keeps a home),
    // as a bool store, as a carried φ's back-edge source (`z`), and as a
    // write-only slot's back-edge commit (`y`), which the `break` exit leaves
    // as the final value: its replayed iteration never rewrites `y`.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const src =
        \\local t = {}
        \\local s, x, b, y, z = 0, 0, 0, 0, 0
        \\for i = 1, 100 do
        \\  if i == 99 then break end
        \\  local d = i - 7
        \\  local e = 7 - i
        \\  local m = i * -3
        \\  local w = (i << 3) ~ (i >> 1) ~ (-i ~>> 2) ~ (i << 70) ~ (i >> -2) ~ (i << -2) ~ (i << -70) ~ (-i ~>> 99) ~ (i << 0)
        \\  local c = (i & 0xff) | 0x100
        \\  if i < 50 then s = s + 1 end
        \\  if 50 < i then x = x + 2147483647 end
        \\  if i <= -2147483648 then x = x + 1 end
        \\  b = (b + d + e + m + w + c + x + z - 2147483648) % 1000003
        \\  z = 5
        \\  t[i] = true
        \\  y = 3
        \\end
        \\print(s, x, b, y, #t)
    ;
    const want = "49\t103079215056\t489587\t3\t98\n";
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.coverage = true;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings(want, sink.buffered());
    for (vm.trace.registry.cache.items) |e| try testing.expect(e.native == .compiled);
    var traced: u64 = 0;
    var it = vm.trace.coverage.iterator();
    while (it.next()) |e| traced +|= e.value_ptr.traced;
    try testing.expect(traced > 0);
    try expectProgram(src, want);
}

test "native: a string rotation compiles (typed carried loads, guard_string)" {
    // A carried string whose write-back is another pinned slot's load.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b, c = "x", "yy", "zzz"
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + #a end
        \\print(s, a, b, c)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("200\tyy\tzzz\tx\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "typed carried loads: rotated tables and strings byte-identical across all modes, including type changes" {
    try expectProgram(
        \\local a, b, c = {x = 1}, {x = 2}, {x = 3}
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + a.x end
        \\print(s, a.x, b.x, c.x)
    , "200\t2\t3\t1\n");
    try expectProgram(
        \\local a, b, c = "x", "yy", "zzz"
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + #a end
        \\print(s, a, b, c)
    , "200\tyy\tzzz\tx\n");
    // A table with a metatable joins the rotation, then a fresh one: the
    // carried guard_table fails on the first and the run carries on.
    try expectProgram(
        \\local a, b, c = {x = 1}, {x = 2}, {x = 3}
        \\local s = 0
        \\for i = 1, 300 do
        \\  a, b, c = b, c, a
        \\  s = s + a.x
        \\  if i == 150 then b = setmetatable({x = 7}, {}) end
        \\  if i == 200 then c = {x = 5} end
        \\end
        \\print(s, a.x, b.x, c.x)
    , "784\t1\t5\t3\n");
    // Rotated tables read and written as arrays. Mid-run one joins with a
    // float lane, one with no [2], and a string passes through `c` and `b`
    // before a table replaces it: the dynamic lane and bounds checks and the
    // carried guard_table each exit and the run carries on.
    try expectProgram(
        \\local a, b, c = {1, 2}, {3, 4}, {5, 6}
        \\local s = 0
        \\for i = 1, 100 do a, b, c = b, c, a s = s + a[1] a[2] = a[2] + 1 end
        \\print(s, a[1], a[2], b[2], c[2])
    , "300\t3\t38\t39\t35\n");
    try expectProgram(
        \\local a, b, c = {1, 2}, {3, 4}, {5, 6}
        \\local s = 0
        \\for i = 1, 300 do
        \\  a, b, c = b, c, a
        \\  s = s + (a[2] or 100)
        \\  a[1] = a[1] + 1
        \\  if i == 100 then b = {0.5, 1.5} end
        \\  if i == 150 then c = {7} end
        \\  if i == 200 then c = "str" end
        \\  if i == 201 then b = {9, 9} end
        \\end
        \\print(s, a[1], a[2], b[1], c[1])
    , "5988.5\t101\t2\t42\t57\n");
    // A rotated string becomes a table, then a string again.
    try expectProgram(
        \\local a, b, c = "x", "yy", "zzz"
        \\local s = 0
        \\for i = 1, 300 do
        \\  a, b, c = b, c, a
        \\  s = s + i
        \\  if i == 150 then b = {} end
        \\  if i == 200 then b = "w" end
        \\end
        \\print(s, type(a), type(b), type(c))
    , "45150\tstring\ttable\tstring\n");
}

test "native: a bool copy compiles (typed carried loads, guard_bool)" {
    // `a` takes `b`'s value, which a compare produced: either boolean, so
    // only a type-only guard holds across iterations (a pin would fail on
    // every change).
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local a, b = true, false
        \\local s = 0
        \\for i = 1, 100 do a, b = b, (i % 3 == 0) s = s + i end
        \\print(s, a, b)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("5050\ttrue\tfalse\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "typed carried loads: bool copies byte-identical across all modes, including type changes" {
    try expectProgram(
        \\local a, b = true, false
        \\local s = 0
        \\for i = 1, 100 do a, b = b, (i % 3 == 0) s = s + i end
        \\print(s, a, b)
    , "5050\ttrue\tfalse\n");
    // A bool copy turns into a number, then a string.
    try expectProgram(
        \\local a, b = true, false
        \\local s = 0
        \\for i = 1, 300 do
        \\  a, b = b, (i % 3 == 0)
        \\  s = s + i
        \\  if i == 150 then b = 7 end
        \\  if i == 200 then b = "x" end
        \\end
        \\print(s, a, b)
    , "45150\tfalse\ttrue\n");
    // A bool and a number swapped every iteration.
    try expectProgram(
        \\local a, b = true, 1
        \\local s = 0
        \\for i = 1, 300 do a, b = b, a s = s + i end
        \\print(s, a, b)
    , "45150\ttrue\t1\n");
}

test "native: a multi-op for-loop with dropped temporaries lowers and matches tier-0 (task A)" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    // The body computes `(i + 7) * (i + 7)` through write-only expression
    // temporaries that the recorder now drops from the exit snapshot. The trace
    // must still lower to machine code, and — the decisive soundness check — its
    // result must be bit-identical to the tier-0 oracle (413950). If dropping a
    // live value were unsound, native and tier-0 would diverge here.
    var chunk = try runNativeForTrace(&vm, gpa,
        \\local acc = 0
        \\for i = 1, 100 do acc = acc + (i + 7) * (i + 7) end
        \\print(acc)
    , &sink);
    defer chunk.deinit();

    try testing.expectEqualStrings("413950\n", sink.buffered());
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
}

test "native: a float-accumulate loop compiles to the XMM path (Phase D / F1)" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const source =
        \\local acc = 0.0
        \\for i = 1, 100 do acc = acc + 1.5 end
        \\print(acc)
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    // Phase D: the float add (carried float accumulator + int-controlled for loop)
    // is now inside the native subset — the compiler lowers it to the SSE2/XMM path
    // (cvtsi2sd-free here: both add operands are float) and memoizes `.compiled`.
    try testing.expectEqual(@as(usize, 1), vm.trace.registry.cache.items.len);
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);

    // Decisive soundness check: native output is byte-identical to a plain tier-0 run
    // (strict-FP addsd matches the oracle bit-for-bit — 150.0).
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "native: a compiled int loop that flips to float mid-run deopts and matches tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // Recorded all-int (the `i == 50` branch isn't taken when it goes hot), so it
    // compiles to native code. At runtime the branch *is* taken: the native trace's
    // `guard_false` on `i == 50` fires, side-exits, and tier-0 turns `acc` into a
    // float — every later re-entry then fails `guard_int` on `acc`. The result must
    // still match tier-0 to the last decimal, proving native deopt is sound.
    const source =
        \\local acc = 0
        \\for i = 1, 100 do
        \\  if i == 50 then acc = acc + 0.5 end
        \\  acc = acc + i
        \\end
        \\print(acc)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    // The pre-flip trace did compile to machine code...
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
    // ...and the native run's output equals a plain tier-0 run, deopt and all.
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "native: int_of_float — a float-limit loop compiles native, then deopts on a non-integral limit, matching tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // The numeric-for limit is a FLOAT that is integral (`100.0`), so the recorder
    // emits `int_of_float` to convert it to an exact i64 once (LICM-hoisted into the
    // preheader), making the body compare int-vs-int — the whole reason `proveKinds`
    // accepts the trace and it lowers to machine code. The function is called first
    // with an integral float limit (compiles native + runs it), then with a
    // *non-integral* limit (`100.5`): the native trace's `int_of_float` round-trip
    // check (cvttsd2si;cvtsi2sd;ucomisd;jne/jp) fails and side-exits to tier-0, which
    // runs the loop with the exact mixed int-vs-float compare. The result must equal a
    // plain tier-0 run to the last unit — proving the convert-or-deopt is sound.
    const source =
        \\local function f(m)
        \\  local acc = 0
        \\  for i = 1, m do acc = acc + i end
        \\  return acc
        \\end
        \\local s = 0
        \\for _ = 1, 8 do s = s + f(100.0) end
        \\s = s + f(100.0)
        \\s = s + f(100.5)
        \\print(s)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    // The float-limit loop did lower to machine code (int_of_float made it native-able)...
    try testing.expect(vm.trace.registry.cache.items[0].native == .compiled);
    // ...and the native run (deopt on 100.5 included) is byte-identical to tier-0.
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "int_of_float: float-limit loop is byte-identical across all 8 modes (deopt on non-integral limit)" {
    // Same convert-then-deopt shape, but pinned through the full mode matrix
    // (off / record_only / record_execute_noopt / record_execute / native) × GC
    // stress. record_execute_noopt keeps `int_of_float` in-body (one extra idempotent
    // convert per iteration); record_execute / native hoist it into the preheader —
    // all five must agree to the byte. The non-integral final call exercises the
    // side-exit in every mode that runs the op.
    try expectProgram(
        \\local function f(m)
        \\  local acc = 0
        \\  for i = 1, m do acc = acc + i end
        \\  return acc
        \\end
        \\local s = 0
        \\for _ = 1, 8 do s = s + f(100.0) end
        \\s = s + f(100.5)
        \\print(s)
    , "45450\n");
}

test "native: a bool-lane growth loop compiles native (astore_append) and matches tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // `for i=2,N do t[i]=true end` grows the boolean array part. After the first
    // rehash narrows to the bool lane and drains the hash, every iteration is an
    // append (idx == len+1): the recorder emits guard_append + astore_append, and
    // proveKinds accepts the bool-lane grow store so it lowers to machine code (a
    // byte store + an in-place `inc qword [tbl+len]`; the realloc on a cap-doubling
    // boundary is peeled to a guard_append side-exit, never on-trace).
    const source =
        \\local t = {}
        \\for i = 2, 5000 do t[i] = true end
        \\local c = 0
        \\for i = 1, 5000 do if t[i] then c = c + 1 end end
        \\print(c)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    // Some cached trace is the grow loop and carries an astore_append — and that
    // trace lowered to machine code (proveKinds admitted the bool-lane grow store).
    var saw_append = false;
    var compiled_append = false;
    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            if (ins.op == .astore_append) {
                saw_append = true;
                if (tr.native == .compiled) compiled_append = true;
            }
        }
    }
    try testing.expect(saw_append);
    try testing.expect(compiled_append);
    // The native run (grow loop + read loop) is byte-identical to pure tier-0.
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "astore_append: a bool-lane growth loop is byte-identical across all 8 modes" {
    // The grow store through the full matrix (off / record_only / record_execute_noopt
    // / record_execute / native) × GC stress. The realloc-as-side-exit design is sound
    // only if `len`/`cap`/`data` land identically in tier-0, tier-1a, and native — a
    // divergence (a missed len bump, a wrong byte, a realloc leaking on-trace) prints a
    // different count here. The read loop afterward observes the grown array, so a
    // mis-sized grow would change the printed total.
    try expectProgram(
        \\local t = {}
        \\for i = 2, 5000 do t[i] = true end
        \\local c = 0
        \\for i = 1, 5000 do if t[i] then c = c + 1 end end
        \\print(c)
    , "4999\n");
}

test "eager commit: a dense-from-1 bool fill traces + compiles native (no hole, no rehash detour)" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // `for i=1,N do t[i]=true end` — the common array-fill idiom, dense from index
    // 1. Without eager lane commitment this stays on the `.value` lane forever (the
    // append fast path keeps the hash empty so Table.rehash never fires) and the
    // recorder aborts on every store. Eager commit narrows to the boolean lane on
    // the FIRST append, so the steady-state append loop records guard_append +
    // astore_append and lowers to native — exactly like the hole-at-1 shape, but
    // for real dense-from-1 code.
    const source =
        \\local t = {}
        \\for i = 1, 5000 do t[i] = true end
        \\local c = 0
        \\for i = 1, 5000 do if t[i] then c = c + 1 end end
        \\print(c)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    var saw_append = false;
    var compiled_append = false;
    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            if (ins.op == .astore_append) {
                saw_append = true;
                if (tr.native == .compiled) compiled_append = true;
            }
        }
    }
    try testing.expect(saw_append);
    try testing.expect(compiled_append);
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "eager commit: a dense-from-1 bool fill is byte-identical across all 8 modes" {
    // The eager-commit representation change is determinism-adjacent: it changes
    // *when* the lane narrows (append-time vs rehash-time). The lane is never
    // serialized and keyframe restore re-derives it by replaying these same
    // appends, so every mode must evolve it identically. A mis-timed commit, a
    // wrong byte, or an on-trace realloc would change the printed count here.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 5000 do t[i] = true end
        \\local c = 0
        \\for i = 1, 5000 do if t[i] then c = c + 1 end end
        \\print(c)
    , "5000\n");
}

test "astore_append (int lane): a dense-from-1 fill (t[i]=i) compiles native and matches tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // `for i=1,N do t[i]=i end` — the int analogue of the bool fill, storing the loop
    // counter. Eager commit narrows to `.i8` on the first append; the value then
    // outgrows the lane (i==128) and `guard_fits` side-exits to tier-0, which WIDENS
    // (i8→i16) and re-enters, so the steady-state append trace records on the i16 lane.
    // The recorder emits guard_append + guard_fits + astore_append and proveKinds now
    // admits the int grow store, so it lowers to a width store + `bts [present]` +
    // `inc [len]` (Phase B). The read loop sums the values, exercising int aload too.
    // (A *constant* fill like `t[i]=7` stays tier-1a today: the optimizer folds the
    // provably-in-range guard_fits, leaving no fits proof — a pre-existing gap shared
    // with the in-bounds int astore, tracked separately. A dynamic value is the case
    // Phase B targets.)
    const source =
        \\local t = {}
        \\for i = 1, 5000 do t[i] = i end
        \\local c = 0
        \\for i = 1, 5000 do c = c + t[i] end
        \\print(c)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    var saw_append = false;
    var compiled_append = false;
    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            if (ins.op == .astore_append) {
                saw_append = true;
                if (tr.native == .compiled) compiled_append = true;
            }
        }
    }
    try testing.expect(saw_append);
    try testing.expect(compiled_append);
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "widen-eviction: a lane-crossing fill retires the narrow trace and stabilises on the wider one" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // `for i=1,5000 do t[i]=i end` eager-commits `.u8` (the byte lane — values
    // start in [0,255]), records a u8 append trace, then crosses u8→i16 at i=256
    // (value 256 escapes the byte range). Pre-eviction the dead u8 trace lingered
    // (consuming a per-anchor slot) and the loop ran the i16 tail under a
    // permanently-failing guard. Widen-eviction retires the u8 trace the first time
    // its `guard_lane` fails against the now-wider live array, and reopens the
    // anchor so the *stable* i16 lane records + compiles. We assert the surviving
    // append trace guards i16, NOT u8, proving the dead narrow trace was evicted and
    // the wider one took its place.
    const arr = @import("array.zig");
    const u8_ord = @intFromEnum(arr.Lane.u8);
    const i16_ord = @intFromEnum(arr.Lane.i16);
    const source =
        \\local t = {}
        \\for i = 1, 5000 do t[i] = i end
        \\print(t[5000])
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    var saw_i16_append = false;
    var saw_u8_append = false;
    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            if (ins.op != .astore_append) continue;
            // The append's lane lives in its own `aux`; the leading guard_lane
            // carries the same ordinal. Read the op directly.
            if (ins.aux == i16_ord and tr.native == .compiled) saw_i16_append = true;
            if (ins.aux == u8_ord) saw_u8_append = true;
        }
    }
    try testing.expect(saw_i16_append); // the stable wider lane records + compiles
    try testing.expect(!saw_u8_append); // the dead narrow trace was evicted
    try testing.expectEqualStrings("5000\n", nsink.buffered());
}

test "astore_append (int lane): a widening int fill is byte-identical across all 8 modes" {
    // The full matrix for an int grow store that crosses a lane boundary. The grow
    // store, its guard_fits side-exit, the tier-0 widen, and the separate presence
    // bitmap must all land identically in tier-0, tier-1a, and native — a missed len
    // bump, a wrong width store, or an unset presence bit would change the printed sum.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 5000 do t[i] = i end
        \\local c = 0
        \\for i = 1, 5000 do c = c + t[i] end
        \\print(c)
    , "12502500\n");
}

test "astore_append (f64 lane, doc 47): a float fill compiles native, preserves -0.0, matches tier-0" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // `for i=1,5000 do t[i]=(i-2500)*-0.5 end` — the float analogue of the int
    // fill. Eager commit narrows to `.f64` on the first append; the recorder now
    // admits the f64 lane in the append branch, so it records guard_append +
    // guard_fits(f64 — the float type pin) + astore_append, and native lowers it
    // to movsd + `bts [present]` + `inc [len]`. 5000 slots cross many presence-
    // bitmap word boundaries (incl. bits 63/64). At i=2500 the store is
    // `0 * -0.5 == -0.0`: `1/t[2500]` prints `-inf` only if the movsd preserved
    // the sign bit — a reboxing through an int register would lose it. The read
    // loop sums through the f64 aload.
    const source =
        \\local t = {}
        \\for i = 1, 5000 do t[i] = (i - 2500) * -0.5 end
        \\print(1/t[2500])
        \\local c = 0
        \\for i = 1, 5000 do c = c + t[i] end
        \\print(c)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    const f64_ord = @intFromEnum(array.Lane.f64);
    var compiled_f64_append = false;
    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            if (ins.op == .astore_append and ins.aux == f64_ord and tr.native == .compiled)
                compiled_f64_append = true;
        }
    }
    try testing.expect(compiled_f64_append);
    var obuf: [64]u8 = undefined;
    var osink = io.Writer.fixed(&obuf);
    try runCaptured(gpa, source, &osink, false, .off);
    try testing.expectEqualStrings(osink.buffered(), nsink.buffered());
}

test "astore_append (f64 lane): float and NaN fills are byte-identical across all 8 modes" {
    // The full matrix for the f64 grow store: the movsd data write, the separate
    // presence bit, and the len bump must land identically in tier-0, tier-1a, and
    // native. The NaN fill (`z/z` with `z=0.0`) additionally pins bit-pattern
    // transparency: a NaN survives the append and still fails `t[i] == t[i]`.
    try expectProgram(
        \\local t = {}
        \\for i = 1, 5000 do t[i] = (i - 2500) * -0.5 end
        \\print(1/t[2500])
        \\local c = 0
        \\for i = 1, 5000 do c = c + t[i] end
        \\print(c)
        \\local u = {}
        \\local z = 0.0
        \\for i = 1, 5000 do u[i] = z/z end
        \\local n = 0
        \\for i = 1, 5000 do if u[i] ~= u[i] then n = n + 1 end end
        \\print(n)
    ,
        \\-inf
        \\-1250
        \\5000
        \\
    );
}

test "astore_append: a `.value`-lane append still refuses (no astore_append recorded)" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // A mixed table (int at 1, string at 2) widens to the `.value` lane; the
    // numeric fill that follows appends on `.value`, which the append branch
    // still excludes (doc 32 write-barrier reasoning) — it falls through to the
    // in-bounds check and aborts. The loop must stay correct on tier-0 and no
    // `astore_append` may appear in any recorded trace.
    const source =
        \\local t = {}
        \\t[1] = 1
        \\t[2] = "x"
        \\for i = 3, 5000 do t[i] = i * 1.0 end
        \\print(t[5000])
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    for (vm.trace.registry.cache.items) |tr| {
        for (tr.code.instrs) |ins| {
            try testing.expect(ins.op != .astore_append);
        }
    }
    try testing.expectEqualStrings("5000\n", nsink.buffered());
}

/// scimark-sparse's grow-then-reuse shape (doc 47 convergence): a calibration
/// call grows `vy` from empty (an append), the steady calls store in-bounds.
const sparse_grow_reuse_src =
    \\local n, nr = 1000, 5
    \\local vx, val, vy, col, row = {}, {}, {}, {}, {}
    \\for i = 1, n do vx[i] = i * 0.5 end
    \\for i = 1, n * nr do val[i] = i * 0.25 end
    \\row[1] = 1
    \\for r = 1, n do
    \\  local rr = row[r]
    \\  row[r+1] = rr + nr
    \\  for i = 0, nr - 1 do col[rr+i] = 1 + i end
    \\end
    \\local function sparse_mult(nn, cycles, vy_, val_, row_, col_, vx_)
    \\  for p = 1, cycles do
    \\    for r = 1, nn do
    \\      local sum = 0
    \\      for i = row_[r], row_[r+1] - 1 do sum = sum + vx_[col_[i]] * val_[i] end
    \\      vy_[r] = sum
    \\    end
    \\  end
    \\end
    \\sparse_mult(n, 1, vy, val, row, col, vx)
    \\sparse_mult(n, 40, vy, val, row, col, vx)
    \\print(vy[n])
;

test "doc 47 convergence: grow-then-reuse commits an append continuation, then the in-bounds sibling takes over" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // The codex-required end-to-end regression for the doc 47 convergence story
    // (thread 01a09045): scimark-sparse's shape. A calibration call grows an f64
    // `vy` from empty, so the loop-done continuation for the short inner loop
    // records `vy[r]=sum` as an APPEND and commits + links. The steady-state
    // calls store in-bounds; the append trace's `guard_append` then fails on
    // every entry, goes hot (`wants_side_trace` via the ledger-terminal count),
    // and an IN-BOUNDS sibling continuation records at the same anchor and links.
    // Assertions pin the whole transition:
    //   * both continuations exist at the SAME anchor, both `.link`-terminated —
    //     one carrying `astore_append` (f64), one carrying `astore` (f64);
    //   * loop-done fusion is live (`native_loopdone_link_fused > 0`) — the nest
    //     runs fused, not through the dispatcher seam per row;
    //   * the continuation anchor never took a record_gate strike (the pre-doc-47
    //     failure mode was 6 append aborts → permanent record blacklist);
    //   * no retirement was needed: the append trace is still cached.
    //
    // Native exit adapters OFF: this pins doc 47's same-anchor sibling. With
    // them on (the default since doc 58 B2) the append continuation's
    // `guard_append` exit is attachable, and doc 56's exit-side route serves
    // it with a child that starts AT the exit — LuaJIT's side-trace shape —
    // before the sibling's evidence accrues. The next test pins that form.
    //
    // Committed exits OFF too (doc 89 §6.15): a committed continuation's
    // `guard_append` exit restores its own record mid-iteration, which a
    // same-anchor sibling cannot take over (it needs the anchor's entry
    // state), so only entry-replay pages keep this form, until Phase 11.
    const source = sparse_grow_reuse_src;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.config.exit_side_native = false;
    vm.trace.config.committed_exits = false;
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, source, &nsink);
    defer chunk.deinit();

    const f64_ord = @intFromEnum(array.Lane.f64);
    var append_cont: ?*trace.Trace = null; // the calibration-call continuation
    var inbounds_cont: ?*trace.Trace = null; // the steady-state sibling
    for (vm.trace.registry.cache.items) |tr| {
        if (tr.code.instrs.len == 0) continue;
        if (tr.code.instrs[tr.code.instrs.len - 1].op != .link) continue;
        for (tr.code.instrs) |ins| {
            if (ins.op == .astore_append and ins.aux == f64_ord) append_cont = tr;
            if (ins.op == .astore and ins.aux == f64_ord) inbounds_cont = tr;
        }
    }
    const ap = append_cont orelse return testing.expect(false);
    const ib = inbounds_cont orelse return testing.expect(false);
    // Same anchor: the sibling specialized the SAME continuation site.
    try testing.expect(ap.code.anchor.proto == ib.code.anchor.proto);
    try testing.expectEqual(ap.code.anchor.pc, ib.code.anchor.pc);
    // The nest runs fused through the loop-done link, not per-row dispatch.
    try testing.expect(vm.trace.native_loopdone_link_fused > 0);
    // The pre-doc-47 failure mode (append aborts → record blacklist) is gone:
    // the continuation anchor never took a record_gate strike…
    const key = trace.AnchorKey{ .proto = ap.code.anchor.proto, .pc = ap.code.anchor.pc, .proto_id = ap.code.anchor.proto_id };
    try testing.expect(vm.trace.record_gate.get(key) == null);
    // …and convergence needed no retirement: the stale append trace is still
    // cached (found above), the sibling simply took over.

    // Doc 47 Increment B: the fully-closed {inner root, continuation} SCC now
    // elects the inner root through the closed-SCC fallback (the unique
    // loop-root destination of the continuation's `.link` back-edge), so the
    // cycle's region is ARMABLE and silent promotion actually engages —
    // pre-inc-B this minted `armable=false` forever and every burst drained at
    // LEDGER_CAP through the runtime seam.
    {
        var armable_cycle = false;
        var it = vm.trace.region_policy.region_defs.valueIterator();
        while (it.next()) |def| {
            if (def.classifier.kind == .cross_trace_cycle and def.armable) armable_cycle = true;
        }
        try testing.expect(armable_cycle);
    }
    try testing.expect(vm.trace.registry.native_physical.silent_promotions > 0);
    try testing.expect(vm.trace.silent_transitions_total > 0);
    // The steady-state cycle carries all three expected arm kinds: the
    // loop-done link into the continuation, the guard_append sibling handoff,
    // and the `.link` terminal back into the inner root.
    {
        var saw_loopdone = false;
        var saw_sibling = false;
        var saw_link = false;
        for (vm.trace.registry.native_physical.armedLinks()) |l| switch (l.kind) {
            .loop_done_linked => saw_loopdone = true,
            .sibling_handoff => saw_sibling = true,
            .link_terminal => saw_link = true,
            else => {},
        };
        try testing.expect(saw_loopdone and saw_sibling and saw_link);
    }
    // Promoted steady state stays structurally clean (codex): no open-chain /
    // child-mismatch candidacy rejects accumulate while the set is live.
    try testing.expectEqual(@as(u64, 0), vm.trace.silent_rejects.open_chain);
    try testing.expectEqual(@as(u64, 0), vm.trace.silent_rejects.child_mismatch);
    try testing.expectEqualStrings("9372.5\n", nsink.buffered());
}

test "doc 47 convergence, default config: the append continuation's guard_append exit binds an in-bounds exit-side child" {
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    // The same grow-then-reuse transition with native exit adapters on (the
    // default since doc 58 B2). The steady-state calls fail the append
    // continuation's `guard_append` on every entry; doc 56 serves that exit
    // with a `.link` child recorded AT its resume pc, storing in-bounds — and
    // the resulting cycle still elects, promotes and runs silent.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var nbuf: [64]u8 = undefined;
    var nsink = io.Writer.fixed(&nbuf);
    var chunk = try runNativeForTrace(&vm, gpa, sparse_grow_reuse_src, &nsink);
    defer chunk.deinit();
    try testing.expectEqualStrings("9372.5\n", nsink.buffered());

    const f64_ord = @intFromEnum(array.Lane.f64);
    var bound: usize = 0;
    for (vm.trace.registry.cache.items) |ap| {
        const n = ap.code.instrs.len;
        if (n == 0 or ap.code.instrs[n - 1].op != .link) continue;
        for (ap.code.instrs, 0..) |ins, ei| {
            if (ins.op != .guard_append) continue;
            // The append continuation's growth guard is attached …
            if (ap.exitSideAt(ei) != .attached) continue;
            const p = ap.code.exitResumePc(ei) orelse continue;
            // … to an in-bounds `.link` child anchored at its resume pc.
            for (vm.trace.registry.cache.items) |ch| {
                const cn = ch.code.instrs.len;
                if (ch.code.anchor.proto != ap.code.anchor.proto or ch.code.anchor.pc != p) continue;
                if (cn == 0 or ch.code.instrs[cn - 1].op != .link) continue;
                for (ch.code.instrs) |ci| {
                    if (ci.op == .astore and ci.aux == f64_ord) bound += 1;
                }
            }
        }
    }
    try testing.expect(bound >= 1);
    try testing.expect(vm.trace.registry.native_physical.silent_promotions > 0);
    try testing.expect(vm.trace.silent_transitions_total > 0);
}

// ---- doc 18 §T: slot-0 array part, cross-tier ----

test "slot-0: a 0-indexed fill + read loop is byte-identical across all 8 modes" {
    // The headline doc-18 behaviour: `t[0]` is a first-class array key and a
    // 0-based loop appends/reads through the same guarded fast paths as a
    // 1-based one — bounds (idx0 == key, no sub), append (key == asize), and
    // the unsigned admit of key 0 must land identically in tier-0, tier-1a,
    // and native. Boundary probes: key -1 (hash), one past the extent (nil),
    // and `#t` (1-based border, unchanged by t[0]).
    try expectProgram(
        \\local t = {}
        \\for i = 0, 5000 do t[i] = i end
        \\local c = 0
        \\for i = 0, 5000 do c = c + t[i] end
        \\print(c)
        \\print(#t)
        \\print(t[-1] == nil)
        \\print(t[5001] == nil)
        \\t[-1] = 7
        \\print(t[-1])
        \\print(#t)
    ,
        \\12502500
        \\5000
        \\true
        \\true
        \\7
        \\5000
        \\
    );
}

test "slot-0: pairs iterates key 0 first, then the 1-based run (all 8 modes)" {
    // The one signed-off observable change: with key 0 array-resident, `pairs`
    // yields it at the FRONT of the array walk (it used to come from the hash,
    // after the array part).
    try expectProgram(
        \\local t = {}
        \\t[2] = "b"
        \\t[1] = "a"
        \\t[0] = "z"
        \\local out = ""
        \\for k, v in pairs(t) do out = out .. tostring(k) .. "=" .. v .. ";" end
        \\print(out)
    , "0=z;1=a;2=b;\n");
}

test "slot-0: deleting key 0 mid-iteration resumes at key 1 (all 8 modes)" {
    // Lua's `next` contract allows deleting the CURRENT key during traversal;
    // key 0's slot becomes a hole and the walk resumes at 1 without re-yielding
    // or crashing.
    try expectProgram(
        \\local t = {}
        \\t[0] = 10
        \\t[1] = 20
        \\local k1 = next(t)
        \\t[k1] = nil
        \\local k2 = next(t, k1)
        \\print(k1)
        \\print(k2)
        \\print(t[0] == nil)
    , "0\n1\ntrue\n");
}

test "slot-0: next() folds a float-spelled integer control key (all 8 modes)" {
    // Table keys identity-normalize (`0.0`, `-0.0`, and `0` are one key), so
    // `next`'s control argument must fold the same way before classification —
    // a float-spelled array-resident control used to fall into the hash arm
    // and yield nothing (codex post-landing review, blocker 2).
    try expectProgram(
        \\local t = {}
        \\t[0] = "z"
        \\t[1] = "one"
        \\local a = next(t, 0.0)
        \\local b = next(t, -0.0)
        \\local c = next(t, 0)
        \\print(a == 1 and b == 1 and c == 1)
    , "true\n");
}

test "slot-0: fresh seeds at key 0 and key 1 read back exactly (all 8 modes)" {
    // D2a's two seed shapes: `t[0] = v` (asize 1, no hole) and `t[1] = v`
    // (asize 2, slot-0 hole). Back-filling the hole is an in-place store.
    try expectProgram(
        \\local a = {}
        \\a[1] = 15
        \\a[0] = 5
        \\local b = {}
        \\b[0] = true
        \\print(a[0] + a[1])
        \\print(b[0])
        \\print(#a)
        \\print(#b)
    , "20\ntrue\n1\n0\n");
}

test "slot-0: grid-shaped matrix — bare key-0 access deflates and proceeds (all 8 modes)" {
    // D6's key-0 policy, script-observable half: a bare `m[0]` read/write on a
    // (possibly grid-flattened) matrix deflates first and then behaves like any
    // nested table whose outer part covers key 0. Row values, `#m`, and the
    // key-0 slot must agree across every tier and GC mode.
    try expectProgram(
        \\local m = {}
        \\for i = 1, 3 do
        \\  m[i] = {}
        \\  for j = 1, 3 do m[i][j] = i * 10 + j end
        \\end
        \\local s = 0
        \\for i = 1, 3 do for j = 1, 3 do s = s + m[i][j] end end
        \\print(s)
        \\print(m[0] == nil)
        \\m[0] = 99
        \\print(m[0])
        \\print(m[1][1])
        \\print(#m)
    , "198\ntrue\n99\n11\n3\n");
}

test "executor: integer //-by-zero inside a hot loop side-exits; tier-0 re-raises identically" {
    const source =
        \\local x = 0
        \\for i = 1, 100 do x = x + (100 // (50 - i)) end
        \\print(x)
    ;
    // The divisor `50 - i` is 0 at i == 50 — long after the loop has gone hot and
    // is running through the executor. `arith.floorDiv` returns `DivisionByZero`,
    // the executor side-exits, and tier-0 re-runs the partial iteration and raises
    // the *same* error. Tier-0 (execute off) raises it identically — same error,
    // same place — which is the whole point of re-running rather than reconstructing.
    inline for (.{ TraceMode.off, TraceMode.record_execute }) |mode| {
        const gpa = testing.allocator;
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, source, &diags);
        defer tree.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.out = &sink;
        vm.trace.config.enabled = mode != .off;
        vm.trace.config.execute = mode == .record_execute;
        vm.trace.config.hotloop = 4;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        try testing.expect(!diags.hasErrors());
        try testing.expectError(Error.DivisionByZero, vm.run(chunk.proto));
    }
}

test "executor: a variable that flips int->float mid-loop deopts to tier-0 and still matches tier-0" {
    // Recorded as an integer loop (the `i == 20` branch is not taken when it goes
    // hot). At i == 20 tier-0 takes the branch and `x` becomes a float; every later
    // back-edge is a fingerprint mismatch — the trace is skipped, tier-0 runs the
    // tail directly. No failed entries, no blacklisting. The result must still
    // equal tier-0's to the last decimal.
    const source =
        \\local x = 0
        \\for i = 1, 200 do
        \\  if i == 20 then x = x + 0.5 end
        \\  x = x + 1
        \\end
        \\print(x)
    ;
    try expectTier0Equiv(source);

    // Introspect: the type flip causes fingerprint mismatches, not blacklisting.
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    // The anchor is NOT blacklisted — fingerprinting skips the trace after the
    // type change instead of trial-entering and failing.
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
}

test "executor: a branchy low-yield loop stays UNGATED under clear-on-productive yet prints correctly" {
    // Doc 31 D2 inverts this test's original expectation, deliberately. The trace
    // records one parity of `if i % 2 == 0`; the opposite parity fails its branch
    // guard after ~1 committed iteration *every* entry. Under the old
    // `completed >= min_useful` clear this ratcheted the penalty and blacklisted
    // the anchor; under clear-on-productive every `completed=1` receipt resets the
    // strike, so the anchor NEVER gates — the "accepted give" of doc 31 §4 (the
    // same rule that fixes the str_gmatch ratchet, where fixed-length productive
    // instances below min_useful were being gated into 3% native residency).
    // Escalation path, if a bench ever demonstrates this shape's cost: a
    // deterministic saturating work-credit score — not a return to the ratchet.
    // Output stays exact (100 evens × 1 + 100 odds × 2 == 300).
    const source =
        \\local s = 0
        \\for i = 1, 200 do
        \\  if i % 2 == 0 then s = s + 1 else s = s + 2 end
        \\end
        \\print(s)
    ;
    try expectTier0Equiv(source);

    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("300\n", sink.buffered());
    // Pin the new steady state: no gate, no residual penalty, and the anchor
    // stays covered instead of being ratcheted out. Doc 56 Phase 3: the
    // opposite parity's branch exit is exit-side (tier-1a): it becomes wanted
    // once, its first hop records a `.continuation` at the resume pc (the one
    // unchained hop), and every later hop chains straight into that child,
    // which finishes the iteration and links back to the root. So the
    // iterations are shared between dispatcher entries (55 at n=200) and
    // chained hops (44); together they cover ~one per even iteration, as the
    // entries alone did before exit-side.
    // Doc 89 §6.15 item 4: the root commits its exits, so the branch exit's
    // firings inside the child's bursts (no adapter there) take the same
    // resume action and chain into the child too, instead of resuming tier
    // 0 at its resume pc: every routed firing but the recording one chains,
    // direct (`exit_side_hops`) or not (`exit_side_committed_routes`).
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.penalty.count());
    try testing.expectEqual(@as(u64, 1), vm.trace.exit_side_wants);
    try testing.expectEqual(@as(u64, 1), vm.trace.exit_side_binds);
    try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_giveups);
    try testing.expect(vm.trace.exit_side_committed_routes > 0);
    try testing.expectEqual(vm.trace.exit_side_hops + vm.trace.exit_side_committed_routes, vm.trace.exit_side_chains + 1);
    try testing.expect(vm.trace.entries + vm.trace.exit_side_chains > 80);
}

test "executor: a thrashing anchor that later stabilizes recovers from the gate" {
    // The gate is not a death sentence — an anchor that thrashes transiently must
    // come back. The branch `i % 100 < 90` is a SINGLE guard that oscillates in
    // phases: 90 iterations true (the trace, recorded on the true arm at i=5, runs
    // one long useful entry) then 10 iterations false (the trace is entered and the
    // guard fails immediately → < min_useful → the penalty climbs and, at
    // max_penalty, gates the anchor with backoff). Crucially the next true-phase
    // re-enters the SAME cached trace on the SAME guard and commits a long useful
    // run, which CLEARS the gate. The loop ends deep in a true-phase (i=389,
    // i%100=89) well past the last gate's cooldown, so recovery has completed and
    // the gate is empty. A permanent blacklist would have abandoned the anchor on
    // the first low-yield burst and left it gated forever.
    //
    // Doc 56 Phase 3: with exit-side routing (tier-1a) the false-phase exit gets
    // an exit-side child instead — a `.continuation` at the else arm that links
    // back to the root as an iteration — so the anchor never gates at all, and
    // the scenario above only exists on the legacy route. Both legs run:
    //  - `exit_side = false` pins the gate-recovery story above;
    //  - `exit_side = true` pins that NOTHING gates, the child included. Its
    //    bursts enter the root as an "inner" that fails at once in a false
    //    phase; before the `LinkKind.enclosing_iteration` credit the burst's
    //    zero-progress tail struck the child for that and gated it.
    const gpa = testing.allocator;
    const source =
        \\local s = 0
        \\for i = 1, 389 do
        \\  if i % 100 < 90 then s = s + 1 else s = s + 2 end
        \\end
        \\print(s)
    ;
    try expectTier0Equiv(source);

    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());

    inline for (.{ false, true }) |exit_side| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.trace.config.enabled = true;
        vm.trace.config.execute = true;
        vm.trace.config.hotloop = 4;
        vm.trace.config.max_penalty = 8; // gate after 8 low-yield entries
        vm.trace.config.backoff_base = 16; // short cooldown so recovery fits in 400 iters
        vm.trace.config.exit_side = exit_side;

        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        vm.out = &sink;
        var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        defer chunk.deinit();
        _ = try vm.run(chunk.proto);

        // `else` (s+2) taken when i%100 ∈ {90..99}: i ∈ {90..99,190..199,290..299} = 30.
        // `then` (s+1) the other 359. s = 359×1 + 30×2 = 419.
        try testing.expectEqualStrings("419\n", sink.buffered());
        // Recovered: the long stable tail committed a useful entry which removed the
        // gate. If recovery were broken (permanent abandonment) the gate would persist.
        try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
        if (exit_side) {
            try testing.expectEqual(@as(u64, 1), vm.trace.exit_side_binds);
        } else {
            try testing.expectEqual(@as(u64, 0), vm.trace.exit_side_wants);
        }
    }
}

/// Post-run oracle for the A-vii-c matrix: the EXERCISED form the A-vii-c review
/// asked for. Every execute leg must prove the flipped gate really ran — a live
/// armable region, physical members indexed against it, and at least one
/// authoritative window flush — so a discovery/armability regression cannot
/// quietly degrade this into an ordinary output test.
///
/// History (kept because the sequence is the load-bearing insight): the A-vii-c
/// landing found this shape's cycle minted with `armable = false` and asserted
/// that dormancy as a tripwire. A-vii-d.0 then established WHY: a cycle is
/// necessarily minted before its external-entry side trace records (the internal
/// cycle triggers minting; the entry is a guard-hot side trace recorded later),
/// so first sight is always owner-not-unique — and armability was frozen
/// monotone-decreasing at first sight, making it unreachable for every recorded
/// shape (measured on nsieve: `both_count` evolves 0→0→1 across rebuilds while
/// the frozen bit stayed false). Discovery now recomputes armability on every
/// rebind (only `tombstoned` is sticky), the tripwire fired exactly as designed,
/// and this is its mandated upgrade.
fn assertRegionGateExercised(vm: *Vm, mode: TraceMode) anyerror!void {
    // Only the executing legs can form the region at all: the cross-anchor cycle
    // closes through SIDE traces, and side-trace recording is driven by guard
    // failures during trace EXECUTION. With `.off` there is no recorder, and with
    // `.record_only` the roots are recorded but never entered, so no guard fails
    // and discovery sees no cycle (measured: `region_defs.count() == 0`). Those
    // legs still carry the output oracle.
    if (mode == .off or mode == .record_only) return;

    try testing.expect(vm.trace.region_policy.region_defs.count() >= 1);

    var armable: usize = 0;
    var defs = vm.trace.region_policy.region_defs.valueIterator();
    while (defs.next()) |def| {
        if (def.armable) armable += 1;
    }
    var live_members: usize = 0;
    var members = vm.trace.region_policy.dest_entry_regions.iterator();
    while (members.next()) |entry| {
        for (entry.value_ptr.*) |id| {
            const def = vm.trace.region_policy.region_defs.get(id) orelse continue;
            if (def.armable) {
                live_members += 1;
                break;
            }
        }
    }
    try testing.expect(armable >= 1);
    // A region that went resident is quiet and leaves the receipt maps (doc
    // 88 §7.3), so its members are no longer indexed: residency is the
    // stronger proof that the gate ran (the native leg closes this cycle on
    // committed exit sides and promotes it, doc 89 §6.15 item 8).
    try testing.expect(live_members >= 1 or vm.trace.registry.native_physical.resident_set_count > 0);
    try testing.expect(vm.trace.region_policy.region_profit_flushes >= 1);
}

test "A-vii-c: a region-forming sieve shape stays byte-identical across all 10 modes" {
    // The gate-consumption flip (doc 17 §A8-iii, A-vii.1) is the FIRST
    // selection-diverging change: region-member traces' penalty/gate now comes
    // from region window flushes keyed on the OWNER anchor, so trace selection
    // for genuine cross-anchor cycles may differ from the pre-flip machine. The
    // contract is output identity, not selection identity (P-EBP-1) — so pin the
    // 10-mode matrix on a program SHAPED to mint a cross-trace-cycle region
    // (branchy outer scan whose taken arm runs an inner numeric-for: the
    // skip/ramp/inner/cont shape; a `while` inner does NOT close the cycle).
    // π(80) = 22 primes.
    //
    // A-vii-d.0: every execute leg additionally proves it really exercised the
    // flipped gate (`assertRegionGateExercised`) — live armable region, indexed
    // members, at least one authoritative window flush — so a discovery or
    // armability regression cannot quietly turn this into an ordinary output
    // test. `hotguard = 3` records side traces early enough for the cross-anchor
    // cycle to close inside the matrix's short loops.
    try expectProgramTuned(
        \\local count = 0
        \\local flags = {}
        \\for j = 1, 5 do
        \\  count = 0
        \\  for i = 2, 80 do flags[i] = true end
        \\  for i = 2, 80 do
        \\    if flags[i] then
        \\      count = count + 1
        \\      for k = i + i, 80, i do flags[k] = false end
        \\    end
        \\  end
        \\end
        \\print(count)
    , "22\n", .{ .hotguard = 3, .inspect = &assertRegionGateExercised });
}

test "e2e (executor): a long hot loop stays correct across every trace + gc mode" {
    // Long enough to record, execute, side-exit at the loop close, and clear its
    // penalty — run under gc_stress too (record_execute × stress is in the matrix).
    try expectProgram(
        \\local acc = 0
        \\for i = 1, 64 do acc = acc + i end
        \\print(acc)
    , "2080\n"); // sum 1..64 == 2080
}

test "tropt: every loop-carried variable survives DCE (exit-store observability)" {
    // Three chained loop-carried variables, all read after the loop. The optimizer
    // must root *every* exit_store during dead-code elimination — drop any one and
    // tier-0 would resume with a stale register and the printed value would differ.
    // The 8-way matrix proves opt == noopt == tier-0 for all three.
    try expectProgram(
        \\local a = 0
        \\local b = 1
        \\local c = 2
        \\for i = 1, 50 do
        \\  a = a + i
        \\  b = b + a
        \\  c = c + b
        \\end
        \\print(a)
        \\print(b)
        \\print(c)
    , "1275\n22101\n292877\n");
}

test "tropt: seeded differential fuzz — tier-0 == execute-noopt == execute-opt" {
    // A fixed-seed PRNG generates small all-integer arithmetic loops. For each, the
    // three modes (tier-0, record+execute unoptimized, record+execute optimized)
    // must print byte-identically — the optimizer is output-invariant. Operands are
    // kept non-zero (b ∈ [1,9], the loop index i ∈ [1,k]) so `//`/`%` never divide
    // by zero; everything stays int so there are no type errors, only wrapping.
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xA11CE);
    const rnd = prng.random();
    const ops = [_][]const u8{ "+", "-", "*", "//", "%", "&", "|" };

    var iter: usize = 0;
    while (iter < 64) : (iter += 1) {
        const a0 = rnd.intRangeAtMost(i64, -20, 20);
        const b0 = rnd.intRangeAtMost(i64, 1, 9); // non-zero divisor
        const k = rnd.intRangeAtMost(i64, 5, 40);
        const op1 = ops[rnd.uintLessThan(usize, ops.len)];
        const op2 = ops[rnd.uintLessThan(usize, ops.len)];

        var src_buf: [256]u8 = undefined;
        const source = try std.fmt.bufPrintSentinel(&src_buf,
            \\local a = {d}
            \\local b = {d}
            \\for i = 1, {d} do a = (a {s} b) {s} i end
            \\print(a)
        , .{ a0, b0, k, op1, op2 }, 0);

        var b_off: [64]u8 = undefined;
        var s_off = io.Writer.fixed(&b_off);
        try runCaptured(gpa, source, &s_off, false, .off);
        var b_no: [64]u8 = undefined;
        var s_no = io.Writer.fixed(&b_no);
        try runCaptured(gpa, source, &s_no, false, .record_execute_noopt);
        var b_op: [64]u8 = undefined;
        var s_op = io.Writer.fixed(&b_op);
        try runCaptured(gpa, source, &s_op, false, .record_execute);

        try testing.expectEqualStrings(s_off.buffered(), s_no.buffered());
        try testing.expectEqualStrings(s_off.buffered(), s_op.buffered());
    }
}

// --- the grid gate: bare index access deflates (Phase 4c, doc 14) ------------
//
// Row forwarding through a live `row_view` (Phase 3) is exercised directly in
// table.zig ("grid row_view: get/set forward …"). At the *interpreter* boundary
// the escape model forbids ever handing a bare `row_view` to user code: any
// ordinary `indexGet`/`indexSet` on a grid table deflates it back to real row
// Tables first, so no stale-alias hazard can arise. These tests pin that gate.

test "grid gate: a bare indexGet on a grid deflates it and returns a real row table" {
    const arr = @import("array.zig");
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // Hand-built grid, off the GC list (plain create/destroy). deflateGrid mints
    // the row Tables via the heap, so those land on the GC list and free at deinit.
    const t = try table.Table.create(gpa);
    defer t.destroy(gpa);
    t.array = try arr.ArrayPart.initGrid(gpa, 2, 3, .i32); // 2 rows × 3 i32 cells
    t.array.gridSet(0, 0, Value.int(10));
    t.array.gridSet(0, 1, Value.int(20));
    t.array.gridSet(1, 0, Value.int(70));
    const g = Value.heap(&t.header);

    // A bare outer `g[1]` deflates the grid and yields a *real* heap Table — never
    // a row_view. The parent is now nested and flagged so it won't re-inflate.
    const r1 = try vm.indexGet(g, Value.int(1));
    try testing.expect(!r1.isRowView());
    try testing.expect(r1.isHeap() and r1.heapType() == .table);
    try testing.expect(!t.array.isGrid());
    try testing.expect(t.no_grid);

    // The rebuilt row reproduces the cells (cols 0,1 set ⇒ keys 1,2; col 2 a hole).
    try testing.expectEqual(@as(i64, 10), (try vm.indexGet(r1, Value.int(1))).asInt());
    try testing.expectEqual(@as(i64, 20), (try vm.indexGet(r1, Value.int(2))).asInt());
    try testing.expect((try vm.indexGet(r1, Value.int(3))).isNil());
    try testing.expectEqual(@as(i64, 2), (try lenOf(r1)).asInt());

    // `#g` is still the row count; the second row is an independent table.
    try testing.expectEqual(@as(i64, 2), (try lenOf(g)).asInt());
    const r2 = try vm.indexGet(g, Value.int(2));
    try testing.expect(r2.isHeap() and r2.heapType() == .table);
    try testing.expect(!r1.eql(r2));
    try testing.expectEqual(@as(i64, 70), (try vm.indexGet(r2, Value.int(1))).asInt());
}

test "grid gate: a bare indexSet on a grid deflates it, then stores the whole row" {
    const arr = @import("array.zig");
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    const t = try table.Table.create(gpa);
    defer t.destroy(gpa);
    t.array = try arr.ArrayPart.initGrid(gpa, 2, 3, .i32);
    t.array.gridSet(0, 0, Value.int(10));
    t.array.gridSet(1, 0, Value.int(70));
    const g = Value.heap(&t.header);

    // A bare outer store replaces the whole slot — that is only meaningful on a
    // nested table, so the grid deflates first, then the store lands as a scalar.
    try vm.indexSet(g, Value.int(1), Value.int(9));
    try testing.expect(!t.array.isGrid());
    try testing.expect(t.no_grid);
    try testing.expectEqual(@as(i64, 9), (try vm.indexGet(g, Value.int(1))).asInt());

    // Row 2 survived the deflation as a real row table.
    const r2 = try vm.indexGet(g, Value.int(2));
    try testing.expectEqual(@as(i64, 70), (try vm.indexGet(r2, Value.int(1))).asInt());
}

// --- Phase 4b: inflation + reshape through the fused store path (doc 14) ------

test "fused store: a homogeneous-numeric matrix inflates, reshapes, then deflates on type change" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // Build nested `{ {1,2}, {3,4} }` on the heap (everything GC-linked; freed at
    // deinit whether or not it's rooted, so no globals dance is needed).
    const a = try vm.heap.newTable();
    const r0 = try vm.heap.newTable();
    const r1 = try vm.heap.newTable();
    try r0.set(gpa, Value.int(1), Value.int(1));
    try r0.set(gpa, Value.int(2), Value.int(2));
    try r1.set(gpa, Value.int(1), Value.int(3));
    try r1.set(gpa, Value.int(2), Value.int(4));
    try a.set(gpa, Value.int(1), Value.heap(&r0.header));
    try a.set(gpa, Value.int(2), Value.heap(&r1.header));
    const av = Value.heap(&a.header);

    // First fused store inflates `a` into a grid and writes the cell in-grid.
    try vm.fusedStore(av, Value.int(1), Value.int(1), Value.int(9));
    try testing.expect(a.array.isGrid());
    try testing.expectEqual(@as(i64, 9), (try vm.fusedGet(av, Value.int(1), Value.int(1))).asInt());
    try testing.expectEqual(@as(i64, 4), (try vm.fusedGet(av, Value.int(2), Value.int(2))).asInt());

    // Reshape on stride overflow: column 3 outruns the stride-2 grid → geometric
    // grow (stays a grid, never deflates — Bart's reshape-on-overflow rule).
    try vm.fusedStore(av, Value.int(1), Value.int(3), Value.int(7));
    try testing.expect(a.array.isGrid());
    try testing.expect(a.array.stride >= 3);
    try testing.expectEqual(@as(i64, 7), (try vm.fusedGet(av, Value.int(1), Value.int(3))).asInt());

    // Lane widen: a value past the current int lane climbs the cell-lane ladder
    // in place, still a grid.
    try vm.fusedStore(av, Value.int(2), Value.int(1), Value.int(100000));
    try testing.expect(a.array.isGrid());
    try testing.expectEqual(@as(i64, 100000), (try vm.fusedGet(av, Value.int(2), Value.int(1))).asInt());

    // Type change (float into an int grid) is the one trigger that deflates; the
    // store still lands, now nested, and the earlier cells survive intact.
    try vm.fusedStore(av, Value.int(1), Value.int(1), Value.float(1.5));
    try testing.expect(!a.array.isGrid());
    try testing.expect(a.no_grid);
    try testing.expectEqual(@as(f64, 1.5), (try vm.fusedGet(av, Value.int(1), Value.int(1))).asFloat());
    try testing.expectEqual(@as(i64, 7), (try vm.fusedGet(av, Value.int(1), Value.int(3))).asInt());
    try testing.expectEqual(@as(i64, 100000), (try vm.fusedGet(av, Value.int(2), Value.int(1))).asInt());

    // Hysteresis: a deflated matrix does not re-inflate on the next fused store.
    try vm.fusedStore(av, Value.int(2), Value.int(2), Value.int(8));
    try testing.expect(!a.array.isGrid());
    try testing.expectEqual(@as(i64, 8), (try vm.fusedGet(av, Value.int(2), Value.int(2))).asInt());
}

test "a string-key read or store on a grid deflates it, as indexGet/indexSet do" {
    // `get_index`/`set_index`'s heap-key fast paths skip a grid, so the full
    // lookup still deflates it before touching the hash part (doc 14 gate).
    const gpa = testing.allocator;
    inline for (.{ "local _ = G.name", "G.name = 1" }) |src| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        const a = try vm.heap.newTable();
        const r0 = try vm.heap.newTable();
        try r0.set(gpa, Value.int(1), Value.int(1));
        try a.set(gpa, Value.int(1), Value.heap(&r0.header));
        const av = Value.heap(&a.header);
        try vm.fusedStore(av, Value.int(1), Value.int(1), Value.int(9));
        try testing.expect(a.array.isGrid());
        try vm.globals.set(gpa, try vm.heap.internValue("G"), av);
        try util.compileRun(gpa, &vm, src);
        try testing.expect(!a.array.isGrid());
        try testing.expectEqual(@as(i64, 9), (try vm.fusedGet(av, Value.int(1), Value.int(1))).asInt());
    }
}

// --- Phase 4a: fused two-level index (get_index2 / set_index2) ---------------

test "fused index: chained get/set on nested tables is byte-identical across 8 modes" {
    try expectProgram(
        \\local a = { {10,20,30}, {40,50,60} }
        \\a[1][2] = 99
        \\print(a[1][2], a[2][3], a[1][1])
        \\local b = { { {7,8} } }
        \\b[1][1][2] = 88
        \\print(b[1][1][2], b[1][1][1])
        \\
    ,
        "99\t60\t10\n88\t7\n",
    );
}

test "fused index: __index / __newindex on the inner level still dispatch" {
    try expectProgram(
        \\local proto = { z = 42 }
        \\local row = setmetatable({}, { __index = proto })
        \\local outer = { row }
        \\print(outer[1]["z"])
        \\local log = {}
        \\local mrow = setmetatable({}, { __newindex = function(t,k,v) log[k]=v end })
        \\local o2 = { mrow }
        \\o2[1]["hit"] = 7
        \\print(log["hit"], rawget(mrow, "hit"))
        \\
    ,
        "42\n7\tnil\n",
    );
}

test "fused index: evaluation order is Lua's, target keys before the value" {
    // Lua evaluates a store's prefix and keys before its value
    // (`g[k(1)]=k(2)` ⇒ 1 then 2); the fused two-level store keeps that
    // order: the two keys left to right, then the value.
    try expectProgram(
        \\local order = {}
        \\local function k(n) order[#order+1] = n; return n end
        \\local g = { {0,0,0} }
        \\g[k(1)][k(2)] = k(3)
        \\print(order[1], order[2], order[3])
        \\local rd = {}
        \\local function r(n) rd[#rd+1] = n; return n end
        \\local a = { {5} }
        \\local _ = a[r(1)][r(2)]
        \\print(rd[1], rd[2])
        \\
    ,
        "1\t2\t3\n1\t2\n",
    );
}

/// The loop's trace ran and no recording stopped at a fused read.
fn assertIndex2Recorded(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return;
    for (vm.trace.abort_log.items) |r| try testing.expect(r.op != .get_index2);
    if (mode != .record_only) try testing.expect(vm.trace.entries > 0);
}

test "fused index: a read of plain nested tables records as two reads" {
    // Rows of mixed values (no grid), a row swap, constant string keys (a
    // key that is not a constant aborts in any read, TODO.md), and a table
    // `__index` chain at both levels.
    try expectProgramTuned(
        \\local rows = {}
        \\for i = 1, 8 do rows[i] = { i, i * 2, "x", i + 0.5 } end
        \\rows[1], rows[2] = rows[2], rows[1]
        \\local cfg = { a = { w = 3 } }
        \\local P = { __index = { w = 9 } }
        \\local o = setmetatable({}, { __index = { a = setmetatable({}, P) } })
        \\local s = 0
        \\for k = 1, 300 do
        \\  local i = k % 8 + 1
        \\  s = s + rows[i][1] + rows[i][4] + cfg["a"]["w"] + o["a"]["w"]
        \\end
        \\print(s)
    , "6440\n", .{ .record_aborts = true, .inspect = assertIndex2Recorded });
}

test "fused index: a nested read whose row or element changes exits to tier 0" {
    // An element turns float, a row is replaced, the container inflates to
    // a grid under a fused store, and a row turns nil, so tier 0 raises.
    try expectProgramTuned(
        \\local rows = {}
        \\for i = 1, 4 do rows[i] = { i, i * 2 } end
        \\local s = 0
        \\for k = 1, 300 do
        \\  local i = k % 4 + 1
        \\  if k == 150 then rows[3][2] = 0.25 end
        \\  if k == 200 then rows[4] = { 7, 8 } end
        \\  s = s + rows[i][2]
        \\end
        \\local g = {}
        \\for i = 1, 3 do g[i] = { 1, 2, 3 } end
        \\local t = 0
        \\for k = 1, 300 do
        \\  if k == 100 then g[1][1] = 5 end
        \\  t = t + g[k % 3 + 1][2]
        \\end
        \\local ok, err = pcall(function()
        \\  local z = 0
        \\  local m = { { 1 }, { 2 } }
        \\  for k = 1, 300 do
        \\    if k == 250 then m[2] = nil end
        \\    z = z + m[k % 2 + 1][1]
        \\  end
        \\  return z
        \\end)
        \\print(s, t, ok, (string.find(err, "attempt to index a nil value", 1, true)) ~= nil)
    , "1281.5\t600\tfalse\ttrue\n", .{ .record_aborts = true, .inspect = assertIndex2Recorded });
}

test "fused index: a function __index at either level records as an inlined call" {
    // Doc 77 §6.3: tier 0 calls a first-lookup handler in a frame with a
    // phase bit, then reads its result; the recording inlines the handler
    // and records the second lookup at its return. `F` answers the first
    // lookup and its row 200 turns the second lookup's element float, so
    // that exit comes after the handler's counting store (`c.f` counts
    // each call once). `G` and `Row` answer both lookups of `G[k][k]`;
    // `Row`'s handler adds `c.a`, so the sum shows they run in order.
    try expectProgramTuned(
        \\local c = { a = 0, b = 0, f = 0 }
        \\local rows = {}
        \\for i = 1, 300 do rows[i] = { i, i * 2 } end
        \\rows[200] = { 200, 0.5 }
        \\local F = setmetatable({}, { __index = function(_, k)
        \\  c.f = c.f + 1
        \\  return rows[k]
        \\end })
        \\local Row = setmetatable({}, { __index = function(_, j)
        \\  c.b = c.b + c.a
        \\  return j * 3
        \\end })
        \\local G = setmetatable({}, { __index = function(_, k)
        \\  c.a = c.a + 1
        \\  return Row
        \\end })
        \\local R = { Row }
        \\local u = 0
        \\for k = 1, 300 do
        \\  u = u + F[k][2] + G[k][k] + R[1][k]
        \\end
        \\print(u, c.a, c.b, c.f)
    , "360800.5\t300\t90300\t300\n", .{ .record_aborts = true, .inspect = assertIndex2Recorded });
}

test "fused index: a first-lookup handler returning a non-table exits to tier 0" {
    // The second lookup needs a table; a handler that answers with a
    // number at k == 250 makes tier 0 raise, and the handler ran once.
    try expectProgramTuned(
        \\local c = { n = 0 }
        \\local row = { 4, 5 }
        \\local F = setmetatable({}, { __index = function(_, k)
        \\  c.n = c.n + 1
        \\  if k == 250 then return 7 end
        \\  return row
        \\end })
        \\local ok, err = pcall(function()
        \\  local u = 0
        \\  for k = 1, 300 do u = u + F[k][2] end
        \\  return u
        \\end)
        \\print(ok, c.n, (string.find(err, "attempt to index a number value", 1, true)) ~= nil)
    , "false\t250\ttrue\n", .{ .record_aborts = true, .inspect = assertIndex2Recorded });
}

/// The loop's trace ran and no recording stopped at a fused store.
fn assertIndex2SetRecorded(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return;
    for (vm.trace.abort_log.items) |r| try testing.expect(r.op != .set_index2);
    if (mode != .record_only) try testing.expect(vm.trace.entries > 0);
}

test "fused index: a store into plain nested tables records as a read and a store" {
    // Mixed rows (no grid), an int and a float element overwritten, an
    // inlined function `__newindex` on a row, and a table `__index` chain
    // on the container. A row with a metatable takes no present-slot store
    // in a `.value` lane, fused or not (`has_metatable`, `arraySetShape`).
    try expectProgramTuned(
        \\local log = { n = 0 }
        \\local P = { __newindex = function(r, k, v) log.n = log.n + v end }
        \\local rows, mrows = {}, {}
        \\for i = 1, 6 do
        \\  rows[i] = { i, "x", i + 0.5 }
        \\  mrows[i] = setmetatable({}, P)
        \\end
        \\local cfg = setmetatable({}, { __index = { a = { w = 3 } } })
        \\for k = 1, 300 do
        \\  local i = k % 6 + 1
        \\  rows[i][1] = rows[i][1] + 1
        \\  rows[i][3] = k * 0.5
        \\  mrows[i]["y"] = k
        \\  cfg["a"]["w"] = cfg["a"]["w"] + 1
        \\end
        \\local s = 0
        \\for i = 1, 6 do s = s + rows[i][1] + rows[i][3] end
        \\print(s, log.n, cfg.a.w, rawget(mrows[1], "y"))
    , "1213.5\t45150\t303\tnil\n", .{ .record_aborts = true, .inspect = assertIndex2SetRecorded });
}

test "fused index: a store whose row changes or turns nil exits to tier 0" {
    try expectProgramTuned(
        \\local rows = {}
        \\for i = 1, 4 do rows[i] = { i, "s" } end
        \\local ok, err = pcall(function()
        \\  for k = 1, 300 do
        \\    if k == 150 then rows[3] = { 0, "t" } end
        \\    if k == 250 then rows[2] = nil end
        \\    rows[k % 4 + 1][1] = k
        \\  end
        \\end)
        \\print(ok, rows[3][1], rows[1][1], (string.find(err, "attempt to index a nil value", 1, true)) ~= nil)
    , "false\t250\t252\ttrue\n", .{ .record_aborts = true, .inspect = assertIndex2SetRecorded });
}

/// `assertIndex2SetRecorded`, and in global list `G` the first 150
/// containers stay plain while the rest are grids, in every mode.
fn assertFreshContainersInflated(vm: *Vm, mode: TraceMode) anyerror!void {
    try assertIndex2SetRecorded(vm, mode);
    const g = vm.globals.get(try vm.heap.internValue("G"));
    try testing.expect(g.isHeap() and g.heapType() == .table);
    const list = table.Table.fromHeader(g.asHeap());
    for (1..301) |k| {
        const c = list.getInt(@intCast(k));
        try testing.expect(c.isHeap() and c.heapType() == .table);
        try testing.expectEqual(k > 150, table.Table.fromHeader(c.asHeap()).array.isGrid());
    }
}

test "fused index: a store into a container not yet marked no_grid leaves it to tier 0" {
    // Tier 0 tries to inflate a container on its first fused store
    // (`fusedStoreGrid`), and marks `no_grid` one that cannot be. Each
    // iteration stores into its own container, first ones with a hash
    // part (never a grid, marked by their store), then all-int matrices no
    // store has touched. The trace's store proves the mark
    // (`GUARD_TABLE_NO_GRID`), so each of those exits before its store,
    // tier 0 inflates it, and it is a grid in all modes.
    try expectProgramTuned(
        \\local list = {}
        \\for k = 1, 300 do
        \\  if k <= 150 then list[k] = { tag = "x", { 1, 2 }, { 3, 4 } } else list[k] = { { 1, 2 }, { 3, 4 } } end
        \\end
        \\G = list
        \\local s = 0
        \\for k = 1, 300 do
        \\  local t = list[k]
        \\  t[k % 2 + 1][1] = k
        \\  s = s + t[k % 2 + 1][1] + t[1][2]
        \\end
        \\print(s)
    , "45750\n", .{ .record_aborts = true, .inspect = assertFreshContainersInflated });
}

test "fused index: a function __index on a store's first lookup records as an inlined call" {
    // `F`'s handler answers the first lookup with a row; the store into it
    // follows the handler's return. At k == 200 row 2 turns into a float
    // row, so the store's guards fail after the handler ran (doc 77 §7
    // route 2: coarse, the handler runs once). `G`'s handler answers with
    // a row whose own `__newindex` function takes the store.
    try expectProgramTuned(
        \\local function mk()
        \\  local c = { n = 0, w = 0 }
        \\  local rows = {}
        \\  for i = 1, 4 do rows[i] = { i, 0 } end
        \\  local F = setmetatable({}, { __index = function(_, k)
        \\    c.n = c.n + 1
        \\    if c.n == 200 then rows[2] = { 0.5, 0.5 } end
        \\    return rows[k]
        \\  end })
        \\  local P = setmetatable({}, { __newindex = function(r, k, v) c.w = c.w + v end })
        \\  local G = setmetatable({}, { __index = function() return P end })
        \\  return c, rows, F, G
        \\end
        \\local c, rows, F, G = mk()
        \\for k = 1, 300 do F[k % 4 + 1][2] = k end
        \\for k = 1, 300 do G[k]["y"] = 2 end
        \\print(rows[1][2], rows[2][2], rows[3][2], rows[4][2], rows[2][1], c.n, c.w)
    , "300\t297\t298\t299\t0.5\t300\t600\n", .{ .record_aborts = true, .inspect = assertIndex2SetRecorded });
}

fn assertInflatingStoreLeftToTier0(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode != .off) {
        var refused = false;
        for (vm.trace.abort_log.items) |r| refused = refused or r.op == .set_index2;
        try testing.expect(refused);
    }
    const g = vm.globals.get(try vm.heap.internValue("G"));
    try testing.expect(g.isHeap() and g.heapType() == .table);
    const list = table.Table.fromHeader(g.asHeap());
    for (1..301) |k| {
        const c = list.getInt(@intCast(k));
        try testing.expect(c.isHeap() and c.heapType() == .table);
        try testing.expect(table.Table.fromHeader(c.asHeap()).array.isGrid());
    }
}

test "fused index: a store that would inflate its container is not recorded" {
    // Recording runs before tier 0 executes the store, so every container
    // here is unmarked when it is recorded, and each is an all-int matrix
    // that tier 0 inflates on this very store. A plain two-step store
    // recorded on it would fail its `no_grid` proof on every entry, so the
    // recorder leaves the store to tier 0 (`Heap.gridPlan`).
    try expectProgramTuned(
        \\local list = {}
        \\for k = 1, 300 do list[k] = { { 1, 2 }, { 3, 4 } } end
        \\G = list
        \\local s = 0
        \\for k = 1, 300 do
        \\  local t = list[k]
        \\  t[k % 2 + 1][1] = k
        \\  s = s + t[k % 2 + 1][1] + t[1][2]
        \\end
        \\print(s)
    , "45750\n", .{ .record_aborts = true, .inspect = assertInflatingStoreLeftToTier0 });
}

// --- Phase 4b/4c: grids end-to-end from Lua (8-mode byte-identical) -----------
// A grid is logically transparent: every program below must print exactly what
// the equivalent nested-table program would, in all 8 execution modes. That the
// matrix flattens (or reshapes, or deflates) underneath is invisible to the user.

test "grid e2e: fill a matrix with fused stores then read it back" {
    try expectProgram(
        \\local m = { {1,2,3}, {4,5,6}, {7,8,9} }
        \\for i=1,3 do for j=1,3 do m[i][j] = m[i][j] * 10 end end
        \\local s = 0
        \\for i=1,3 do for j=1,3 do s = s + m[i][j] end end
        \\print(s, m[1][1], m[3][3])
        \\
    ,
        "450\t10\t90\n",
    );
}

test "grid e2e: an f64 cell grid fills, accumulates, and reads back (native XMM cells)" {
    // The float twin of the fill test, sized to tier up so the f64 grid cell path
    // (gload/gstore via `movsd`, doc 14 Phase 8 Stage C) runs natively under
    // `record_execute_native` — byte-identical to tier-0 across all 8 modes. The
    // rows start as dense f64 arrays (`0.0`) so inflation unifies the cell lane to
    // f64; the hot inner loop both reads and writes f64 cells.
    try expectProgram(
        \\local m = {}
        \\for i=1,8 do local r={} for j=1,8 do r[j]=0.0 end m[i]=r end
        \\for i=1,8 do for j=1,8 do m[i][j] = i*0.5 + j*0.25 end end  -- inflate → f64 grid
        \\local s = 0.0
        \\for rep=1,40 do
        \\  for i=1,8 do for j=1,8 do s = s + m[i][j] * 2.0 end end
        \\end
        \\for i=1,8 do m[i][i] = s end                                -- f64 cell stores
        \\print(string.format("%.2f %.2f %.2f", s, m[1][1], m[8][8]))
        \\
    ,
        "17280.00 17280.00 17280.00\n",
    );
}

test "grid e2e: a fused store past the stride grows the grid (reshape-on-overflow)" {
    try expectProgram(
        \\local m = { {1,2}, {3,4} }
        \\m[1][1] = 9          -- inflate
        \\m[1][3] = 7          -- column 3 outruns stride 2 → grow, stay flat
        \\m[2][4] = 8          -- column 4 fits the grown stride; still flat
        \\print(m[1][1], m[1][2], m[1][3], m[2][4], m[1][4])
        \\
    ,
        "9\t2\t7\t8\tnil\n",
    );
}

test "grid e2e: a native fused store within the stride raises the row length" {
    // Row 101 is 200 wide, so the stride covers column 100 and every store in
    // the loop lands in-capacity — on the native path, too. Each one-cell row
    // must still grow to length 100, or `m[80][100]` reads past the row's end
    // as nil (Codex review of doc 61 Phase K).
    try expectProgram(
        \\local b = {}
        \\for j = 1, 200 do b[j] = j end
        \\local m = {}
        \\for i = 1, 100 do m[i] = {1} end
        \\m[101] = b
        \\m[1][1] = 1
        \\for i = 1, 100 do m[i][100] = i end
        \\local r = m[80]
        \\print(r[100], r[99], r[1])
        \\
    ,
        "80\tnil\t1\n",
    );
}

test "grid e2e: an emptied _G never inflates, so a later global store still lands" {
    // Global stores write `_G` raw, which a grid cannot take: the fused store
    // below must leave `_G` nested (Codex review of doc 61 Phase K).
    try expectProgram(
        \\local g = _G
        \\local p = print
        \\local keys = {}
        \\for k in pairs(g) do keys[#keys + 1] = k end
        \\for i = 1, #keys do g[keys[i]] = nil end
        \\g[1] = {1, 2}
        \\g[2] = {3, 4}
        \\g[1][1] = 5
        \\newglobal = 7
        \\p(newglobal, g[1][1], g[2][2])
        \\
    ,
        "7\t5\t4\n",
    );
}

test "grid e2e: require into a grid package.loaded deflates it first" {
    try expectProgram(
        \\local m = { {1,2}, {3,4} }
        \\m[1][1] = 5
        \\package.loaded = m
        \\package.preload.foo = function() return 42 end
        \\print(require("foo"), m[1][1], m.foo)
        \\
    ,
        "42\t5\t42\n",
    );
}

test "grid e2e: a wider int store climbs the cell lane in place" {
    try expectProgram(
        \\local m = { {1,2}, {3,4} }
        \\m[1][1] = 1          -- inflate at a tiny lane
        \\m[2][2] = 1000000    -- past the lane → widen, stay flat
        \\print(m[2][2], m[1][1], m[2][1])
        \\
    ,
        "1000000\t1\t3\n",
    );
}

test "grid e2e: a float into an int grid deflates, and the value still lands" {
    try expectProgram(
        \\local m = { {1,2}, {3,4} }
        \\m[1][1] = 9          -- inflate (int grid)
        \\m[2][2] = 1.5        -- type change → deflate, store nested
        \\print(m[1][1], m[2][2], m[1][2], m[2][1])
        \\
    ,
        "9\t1.5\t2\t3\n",
    );
}

test "grid e2e: bare row access deflates yet stays correct (pairs, escape, equality)" {
    try expectProgram(
        \\local m = { {10,20}, {30,40} }
        \\m[1][1] = 11                 -- inflate
        \\local row = m[1]             -- bare access ⇒ deflate; row is a real table
        \\row[2] = 22                  -- mutating the escaped row is visible in m
        \\local sum = 0
        \\for _,v in ipairs(m[1]) do sum = sum + v end
        \\print(m[1][1], m[1][2], sum, m[1] == m[1], m[2][2])
        \\
    ,
        "11\t22\t33\ttrue\t40\n",
    );
}

test "grid e2e: table.insert on the matrix deflates and appends a whole row" {
    try expectProgram(
        \\local m = { {1,2}, {3,4} }
        \\m[1][1] = 9                  -- inflate
        \\table.insert(m, {5,6})       -- bare op on the matrix ⇒ deflate
        \\print(#m, m[3][1], m[3][2], m[1][1])
        \\
    ,
        "3\t5\t6\t9\n",
    );
}

test "grid e2e: an in-place row swap (the motivating counterexample) stays correct" {
    // `tmp = a[i]` is a bare access ⇒ the grid deflates and `tmp` is a real row
    // table, so the stale-alias hazard the gate was designed to avoid cannot arise.
    try expectProgram(
        \\local a = { {1,2,3}, {4,5,6} }
        \\a[1][1] = 10                 -- inflate
        \\local tmp = a[1]             -- bare access ⇒ deflate; tmp aliases the real row
        \\a[1] = a[2]
        \\a[2] = tmp
        \\print(a[1][1], a[1][3], a[2][1], a[2][3])
        \\
    ,
        "4\t6\t10\t3\n",
    );
}

test "grid e2e: table.sort over rows by a key deflates and orders correctly" {
    try expectProgram(
        \\local a = { {3,30}, {1,10}, {2,20} }
        \\a[1][1] = 3                  -- inflate (no-op value, just to flatten)
        \\table.sort(a, function(x,y) return x[1] < y[1] end)
        \\print(a[1][1], a[2][1], a[3][1], a[1][2], a[3][2])
        \\
    ,
        "1\t2\t3\t10\t30\n",
    );
}

// ---------------------------------------------------------------------------
// Doc 22 §B.6 (Phase B-v): the seeded-seam e2e battery — structural upvalue-
// seed chaining, the ten-leg upvalue-builtin nest, and hash-drift decline
// determinism. Output identity alone cannot prove these paths fired, so the
// native leg additionally asserts the B-iv/B-v internal witnesses.
// ---------------------------------------------------------------------------

fn assertSeededChainExercised(vm: *Vm, mode: TraceMode) anyerror!void {
    // Only the native leg compiles pages; the other legs carry the oracle.
    if (mode != .record_execute_native) return;

    // The inner loop's trace carries the upvalue seed (`A` reached through
    // `get_upval`) and must have compiled as a SEEDED page — the §B.4
    // "seeds_at_entry" invariant: plan non-empty ⇔ prologue present.
    var seeded_compiled: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        if (t.code.inputs.len == 0) continue;
        if (t.native != .compiled) continue;
        const c = &t.native.compiled;
        try testing.expectEqual(c.seed_plan.nonEmpty(), c.seed_prologue);
        if (!c.seed_plan.nonEmpty()) continue;
        var has_upvalue = false;
        for (t.code.inputs) |seed| {
            if (seed.kind == .upvalue) has_upvalue = true;
        }
        try testing.expect(has_upvalue);
        seeded_compiled += 1;
    }
    try testing.expect(seeded_compiled >= 1);

    // The chain seams armed AROUND the seeded page (B-iv.3: seeded traces are
    // admitted at `findLinkTrace`/`armNativeLink`/loop-done selection), and
    // native entry really happened.
    try testing.expect(vm.trace.native_entries >= 1);
    const arms = vm.trace.native_link_arms + vm.trace.native_loopdone_link_arms +
        vm.trace.native_source_link_arms + vm.trace.sibling_handoff_arms;
    try testing.expect(arms >= 1);
    // Upvalue seeds have no hash cell to drift — nothing may have declined.
    try testing.expectEqual(@as(u64, 0), vm.trace.seed_hash_declines);
    try testing.expectEqual(@as(u64, 0), vm.trace.seed_capacity_declines);
}

test "B-v (doc 22 §B.6): structural — an upvalue-seeded inner loop chains through its .link continuation (all legs byte-identical)" {
    // The §B.6 structural row: `run`'s inner numeric-for calls `A` through an
    // upvalue, so its trace records exactly the upvalue InputSeed shape
    // (interp_trace_test "callee reached through an upvalue"); the outer
    // back-edge (`acc = acc + 1`) is its `.link` continuation. Before B-iv the
    // chain seams skipped every seeded trace; the inspect hook pins that the
    // seeded page compiles WITH its prologue (§B.4), enters natively, and the
    // link/loop-done arms actually fire around it.
    try expectProgramTuned(
        \\local function A(i, j) return i * 3 + j end
        \\local function run()
        \\  local acc = 0
        \\  for j = 1, 8 do
        \\    for i = 1, 40 do acc = acc + A(i, j) end
        \\    acc = acc + 1
        \\  end
        \\  return acc
        \\end
        \\print(run())
    // The loop-done arm under test belongs to entry replay, not F1's exit side.
    , "21128\n", .{ .hotguard = 3, .committed_exits = false, .inspect = &assertSeededChainExercised });
}

test "B-v (doc 22 §B.6): e2e ten-leg — a nest whose inner loop calls an upvalue builtin stays byte-identical with chaining live" {
    // The §B.6 e2e row: the `local sqrt = math.sqrt` shape from the doc —
    // an upvalue BUILTIN in the hot inner loop of a nest, across the full
    // stress × mode matrix. Output identity is the whole contract here (the
    // structural test above owns the internal witnesses).
    try expectProgramTuned(
        \\local sqrt = math.sqrt
        \\local function run()
        \\  local acc = 0
        \\  for j = 1, 6 do
        \\    for i = 1, 40 do acc = acc + sqrt(i * i) end
        \\    acc = acc + 1
        \\  end
        \\  return acc
        \\end
        \\print(run())
    , "4926\n", .{ .hotguard = 3 });
}

fn assertHashDriftDeclined(vm: *Vm, mode: TraceMode) anyerror!void {
    // Only the native leg has a seed prologue to decline; the tier-1a legs
    // take the pre-B-ii `native_eligible = false` downgrade instead.
    if (mode != .record_execute_native) return;
    // Round 2 re-enters the round-1 page after `t.w = 5` drifted the hash
    // count (1 → 2), so the entry seed validation MUST have declined at least
    // once — the B-v diagnostic is the only witness (output stays identical
    // by construction, the H1 tier-1a rerun).
    try testing.expect(vm.trace.seed_hash_declines >= 1);
    try testing.expectEqual(@as(u64, 0), vm.trace.seed_capacity_declines);
}

test "B-v (doc 22 §B.6): decline determinism — a hash-cell seed invalidated between activations declines and stays byte-identical" {
    // The §B.6 decline-determinism row, e2e half (the ledger-grammar halves
    // are unit-pinned in trace_replay_test): round 1 compiles the inner loop
    // with a hash_cell seed (`t.v`, expected_count 1); `t.w = 5` drifts the
    // count; round 2's native entry fails seed validation → seed_hash_decline
    // → the dispatcher reruns THE DECLINER on tier-1a → tier-0, output
    // byte-identical across all ten legs, no strike charged.
    try expectProgramTuned(
        \\local t = { v = 3 }
        \\local acc = 0
        \\for round = 1, 2 do
        \\  for i = 1, 40 do acc = acc + t.v end
        \\  if round == 1 then t.w = 5 end
        \\end
        \\print(acc)
    , "240\n", .{ .hotguard = 3, .inspect = &assertHashDriftDeclined });
}

test "executor: doc 31 ratchet regression — fixed short gmatch instances never gate the anchor" {
    // The str_gmatch pathology (doc 31 §1): each for-in instance yields a
    // FIXED token count below min_useful (5 here < 8), ending in a designed
    // exhaustion exit (a completed=0 receipt). Under the pre-doc-31 clear
    // threshold those zeros ratcheted the penalty to a gate the productive
    // receipts could never un-earn (2.6% native residency on a healthy trace
    // at bench scale); under clear-on-productive the anchor stays ungated
    // across arbitrarily many instances, receipts keep flowing, and output
    // is byte-identical to tier-0.
    const source =
        \\local n = 0
        \\for j = 1, 300 do
        \\  for w in string.gmatch("a b c d e", "%a") do n = n + 1 end
        \\end
        \\print(n)
    ;
    try expectTier0Equiv(source);

    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runExecForTrace(&vm, gpa, source, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("1500\n", sink.buffered());
    // Probe (2026-08-29): gate=0 record_gate=1 entries=300 penalty=0 cache=1.
    // The one record_gate entry is the OUTER j-loop's recording abort (its
    // body contains the untraceable generic-for header) — correctly a record
    // gate now, leaving the gmatch anchor's dispatch untouched.
    try testing.expectEqual(@as(usize, 0), vm.trace.gate.count());
    try testing.expectEqual(@as(usize, 0), vm.trace.penalty.count());
    try testing.expect(vm.trace.entries > 100);
}

// ---------------------------------------------------------------------------
// Doc 39 — numeric φ widening via a type-stabilizing peel. A plain-while root
// whose carried slot enters int at the recording trip but leaves it float
// commits as a PEELED trace: iteration 1 is a verbatim run-once region behind
// the preheader marker (int semantics preserved), iteration 2 records the
// float steady state against internal φs, and nativegen homes the split
// (entry load int/GP, steady value in the internal φ's XMM home, deopt flush
// from the steady home — skipped entirely at zero local completions).

/// The peel must actually have fired: some cached trace is `peeled`, carries
/// the mid-stream preheader marker, at least one internal φ, and a slot-bound
/// φ with a steady-φ association. On the native leg it must also have lowered
/// to machine code (the RV-3 relaxation is the whole point of Phase 3).
fn assertPeelCommitted(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return; // no recorder, no cache — output oracle only
    var peeled: ?*const trace.Trace = null;
    for (vm.trace.registry.cache.items) |tr| {
        if (tr.code.peeled) peeled = tr;
    }
    try testing.expect(peeled != null);
    const tr = peeled.?;
    var saw_marker = false;
    var saw_internal_phi = false;
    var saw_steady_assoc = false;
    for (tr.code.instrs) |ins| {
        switch (ins.op) {
            .preheader => saw_marker = true,
            .phi => {
                if (ins.aux == trace.PHI_INTERNAL) saw_internal_phi = true;
                if (ins.aux >= 0 and ins.a != 0) saw_steady_assoc = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_marker);
    try testing.expect(saw_internal_phi);
    try testing.expect(saw_steady_assoc);
    if (mode == .record_execute_native) try testing.expect(tr.native == .compiled);
}

/// Doc 39 negative probes: whatever traces the program minted, NONE of them
/// peeled (the shape is out of the peel's v1 scope) — the output oracle in the
/// surrounding matrix run carries the correctness claim.
fn assertNoPeel(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return;
    for (vm.trace.registry.cache.items) |tr| {
        try testing.expect(!tr.code.peeled);
    }
}

test "doc 39: recurring int-entry/float-body while root peels, compiles, and stays byte-identical" {
    // Each kernel() instance re-arrives at the while anchor with `x` int; the
    // body forces it float at trip >= 5. The root must record ON the transition
    // trip, so that the recording sees the int entry AND the float body: the
    // doc-39 peel shape. Every later instance re-enters the peeled trace at ITS
    // trip-5 arrival and runs the float steady state to completion inside the
    // trace.
    //
    // Doc 58: `hotloop = 5`, not 4. The `loop` marker counts the iteration on
    // trip 1 (a `while` root is entered at its body now), where the old
    // condition anchor only counted from trip 2 — so every trip-aligned peel
    // threshold in this family moves up by exactly one. That the peel can now
    // see trip 1 at all is the point of §4.6.
    try expectProgramTuned(
        \\local function kernel()
        \\  local x = 0
        \\  local i = 1
        \\  while i < 30 do
        \\    if i >= 5 then x = x + 0.5 else x = x + 1 end
        \\    i = i + 1
        \\  end
        \\  return x
        \\end
        \\local s = 0
        \\for m = 1, 8 do s = s + kernel() end
        \\print(s)
    , "132\n", .{ .hotloop = 5, .inspect = &assertPeelCommittedExits });
}

/// Doc 89 §6.14: `assertPeelCommitted`, plus the peeled trace runs with
/// committed exits — its records survived `finishPeel` and every exit site
/// passed `commitVerdict`.
fn assertPeelCommittedExits(vm: *Vm, mode: TraceMode) anyerror!void {
    try assertPeelCommitted(vm, mode);
    if (mode == .off) return;
    for (vm.trace.registry.cache.items) |tr| {
        if (tr.code.peeled) try testing.expect(tr.code.deopt_mode == .committed);
    }
}

test "doc 39: zero-completion deopt leaves the boxes untouched (tier-0 replays iterations 1-2)" {
    // Instance m == 4 diverges INSIDE the run-once region (the iteration-1
    // branch guard fails before the first back-edge), so the peeled trace
    // exits with zero local completions: the deopt flush must be skipped and
    // tier-0 must replay both partial iterations from the int header state.
    try expectProgramTuned(
        \\local function kernel(skew)
        \\  local x = 0
        \\  local i = 1
        \\  while i < 30 do
        \\    if i >= 5 + skew then x = x + 0.5 else x = x + 1 end
        \\    i = i + 1
        \\  end
        \\  return x
        \\end
        \\local s = 0
        \\for m = 1, 8 do s = s + kernel(m == 4 and 3 or 0) end
        \\print(s)
    , "133.5\n", .{ .hotloop = 5, .inspect = &assertPeelCommitted });
}

test "doc 39: run-once region keeps exact int semantics above 2^53" {
    // The int adds ride above 2^53 where float arithmetic rounds: if anything
    // widened iteration 1 early (the rejected eager-coercion design), the odd
    // increments would round and the printed difference would drift. The
    // outer loop re-runs the kernel so the peeled trace's run-once region
    // executes natively on later instances.
    try expectProgramTuned(
        \\local function kernel()
        \\  local y = 9007199254740993
        \\  local i = 1
        \\  while i < 30 do
        \\    if i >= 5 then y = y + 0.5 else y = y + 3 end
        \\    i = i + 1
        \\  end
        \\  return y - 9007199254740992
        \\end
        \\local r = 0
        \\for m = 1, 8 do r = kernel() end
        \\print(r)
    , "12\n", .{ .hotloop = 5, .inspect = &assertPeelCommitted });
}

test "doc 40: the F1 reverse shape (float entry, int store) peels organically at a root anchor" {
    // Doc 39 pinned this shape as "does not peel" (the sweep was int-entry
    // only); doc 40's bidirectional sweep lifts that defer. The root must
    // record at trip 5 — the FIRST of five consecutive reset trips
    // (i % 10 >= 5), where the carried `x` enters FLOAT (the div run floated
    // it), is READ (`t = t + x + u`, so the entry is guard_float-proven — a
    // write-only reset leaves `entry_kind` unstamped and the sweep blind, by
    // design), and is stored an int konst: the recording enters the REVERSE
    // peel, and trip 6 is another reset, so `finishPeel`'s type re-check
    // passes and the peel COMMITS on the first attempt — deterministically,
    // in every leg including record-only (no retry needed). The same peel is
    // also the doc-40 MIXED case: `u` (int on every div trip, floated by the
    // reset arm's `u * 1.5`) WIDENS in the very recording where `x` narrows
    // — one peel, both directions, per-slot. Every slot's arrival state is
    // periodic (t starts float; u re-enters int after each div run), so the
    // entry fingerprint matches every later reset-window arrival and the
    // lazy native codegen actually runs — an accumulator that is int only on
    // the first arrival would commit a one-shot trace that never re-enters
    // and never compiles. The matrix asserts the peel committed (and
    // lowered, on the native leg) plus output parity.
    try expectProgramTuned(
        \\local x = 8
        \\local t = 0.5
        \\local u = 3
        \\local i = 1
        \\while i < 400 do
        \\  if i % 10 >= 5 then t = t + x + u; x = 8; u = u * 1.5 else x = x / 2; u = 3 end
        \\  i = i + 1
        \\end
        \\print(x)
        \\print(t)
        \\print(u)
    , "8\n2873.25\n22.78125\n", .{ .hotloop = 5, .inspect = &assertPeelCommitted });
}

test "doc 40 phase 0: a peeled while root exiting at zero completions replays its run-once work" {
    // Codex finding 3 on the landed doc-39 code, kept as a correctness pin.
    // Instances with bound == 14 commit the peel. (It was 30; doc 56 G6-Q1(d)
    // bounds a root's `innerloopleft` unrolling at `loopunroll` = 15 like
    // LuaJIT, so a 29-trip inner while now aborts the outer root and the m == 7
    // instance no longer reached the peeled trace at trip 5. 13 trips stay
    // under the bound and keep the original formation order.) The m == 7 instance passes
    // bound == 7: it arrives at trip 5 with x == 4 (int, so the peeled trace's
    // fingerprint matches), the run-once region executes iteration 5
    // (x -> 4.5, i -> 6) and passes its condition, the STEADY region executes
    // iteration 6 (x -> 5, i -> 7), and its condition fails before the first
    // `.loop` — an exit with ZERO local completions whose work is real but
    // unflushed. The instance must still contribute 5, not a stale 4.
    //
    // Doc 58: the hazard used to be the `.while_done` chain resuming at the
    // post-loop pc from those untouched boxes, and doc 40 answered it with the
    // peel-aware `whileDoneCoherentAtZero` gate. That chain is deleted: the
    // condition guard is now an ORDINARY exit at the END of each region, so a
    // zero-completion exit takes the coarse deopt, which for a peeled trace
    // replays from the entry state (`rbx == entry_rbx`). B2 review: the bound
    // was 6, which with the condition at the end fails in the RUN-ONCE region
    // instead; `assertPeeledFirstSteadyExit` now pins that the steady-region
    // exit is really taken.
    //
    // Doc 89 §6.14: this run has committed exits off, so it pins the
    // entry-replay path above. The committed twin below covers the default.
    try expectProgramTuned(PEEL_FIRST_STEADY_EXIT, "98.5\n", .{
        .hotloop = 5,
        .committed_exits = false,
        .inspect = &assertPeeledFirstSteadyExit,
    });
}

test "doc 89 §6.14: a committed peeled trace's first steady-region exit restores its record" {
    // The doc 40 phase 0 program with committed exits (the default). The
    // m == 7 instance's steady-region condition exit no longer replays both
    // iterations: it restores its own record (x == 5, i == 7, resuming at
    // the post-loop pc) and reports the run-once iteration as completed.
    // The witness counts only an exit reporting exactly that one completion,
    // and it must fire on the tier-1a leg and the native leg alike.
    try expectProgramTuned(PEEL_FIRST_STEADY_EXIT, "98.5\n", .{
        .hotloop = 5,
        .inspect = &assertPeeledFirstSteadyExitCommitted,
    });
}

const PEEL_FIRST_STEADY_EXIT =
    \\local s = 0
    \\for m = 1, 12 do
    \\  local bound = (m == 7) and 7 or 14
    \\  local x = 0
    \\  local i = 1
    \\  while i < bound do
    \\    if i >= 5 then x = x + 0.5 else x = x + 1 end
    \\    i = i + 1
    \\  end
    \\  s = s + x
    \\end
    \\print(s)
;

/// `assertPeelCommitted`, plus: every executing leg took at least one exit
/// from the peeled trace's STEADY region before its first back-edge (the
/// dispatcher's `peeled_first_steady_exits` witness).
fn assertPeeledFirstSteadyExit(vm: *Vm, mode: TraceMode) anyerror!void {
    try assertPeelCommitted(vm, mode);
    if (mode == .off or mode == .record_only) return;
    try testing.expect(vm.trace.peeled_first_steady_exits > 0);
}

/// `assertPeeledFirstSteadyExit` on a trace that commits its exits.
fn assertPeeledFirstSteadyExitCommitted(vm: *Vm, mode: TraceMode) anyerror!void {
    try assertPeelCommittedExits(vm, mode);
    try assertPeeledFirstSteadyExit(vm, mode);
}

/// Doc 40 Phase 1: no cached trace may be a native `.unsupported` verdict.
/// The self-defeating F1-reverse commits were exactly the traces RV-3 kept
/// off native; with the commit preflight they must never enter the cache, so
/// every trace the program DID cache either compiled or was never dispatched
/// natively. Also demands the cache is non-empty (vacuity guard).
fn assertNoUnsupportedTraces(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return;
    try testing.expect(vm.trace.registry.cache.items.len > 0);
    for (vm.trace.registry.cache.items) |tr| {
        try testing.expect(tr.native != .unsupported);
    }
}

test "doc 40 phase 1: the reset-to-int glue shape no longer commits self-defeating loop traces" {
    // The fft_bitreverse reduction: `k = n` stores an int into a slot the
    // while body floats (`k = k / 2`), so the glue/wrap recordings (prime-side
    // + continuation channels) close with a float entry fingerprint and an
    // int back-edge store — DOA as `.loop` traces (they can never take their
    // own back-edge) and the exact traces RV-3 kept off native. The commit
    // preflight must refuse them: post-run, NO cached trace carries a native
    // `.unsupported` verdict, and the ten-leg output oracle holds.
    try expectProgramTuned(
        \\local n = 16
        \\local total = 0
        \\for outer = 1, 60 do
        \\  local j = 0
        \\  for i = 0, 2 * n - 4, 2 do
        \\    if i < j then total = total + 1 end
        \\    local k = n
        \\    while k <= j do j = j - k; k = k / 2 end
        \\    j = j + k
        \\  end
        \\end
        \\print(total)
    , "360\n", .{ .inspect = &assertNoUnsupportedTraces });
}

/// Doc 40 phases 2-4 combined witness: the glue-channel recording actually
/// PEELED (committed with marker + internal φ + steady association, lowered
/// on the native leg) and nothing else in the cache regressed to
/// `.unsupported`. The peel witness applies to the EXECUTING modes only: the
/// glue channels (hot-exit wants, continuation arming) are driven by trace
/// execution, so a record-only VM never arms the glue recording at all.
fn assertGluePeelCompiled(vm: *Vm, mode: TraceMode) anyerror!void {
    if (mode == .off) return;
    try assertNoUnsupportedTraces(vm, mode);
    if (mode == .record_only) return;
    try assertPeelCommitted(vm, mode);
}

test "doc 40 phases 2-4: the reset-to-int shape peels at the while root and compiles" {
    // The same fft_bitreverse reduction as the phase 1 test, but now the
    // refusal is only the fallback: the recording is peel-ELIGIBLE (Phase 2),
    // the bidirectional sweep detects the float-entry/int-store slot `k`
    // (Phase 3), and the committed peel lowers to native.
    //
    // Doc 58: the peel now commits at the inner `while`'s own ROOT anchor (its
    // body start), where doc 40 could only reach this shape through the GLUE
    // side channel (a `.side`/`.continuation` recording closing as `.loop` at
    // the plain-while anchor). Two reasons, both from §4.6: a root can record
    // on trip 1 now, which is when `k` is still float; and the glue channel
    // itself is gone with the doc 38 while-done hotness it grew from. This is
    // the peel's original motivation, reached directly.
    //
    // `proveKinds` hoists the steady body's `guard_int`
    // on the internal φ through to its unguarded `slot_load` init, the
    // reset-to-int `k = n` (Phase 4). The run-once region swallows the float
    // `k`; the steady loop carries the int; every value the φ delivers is
    // proven (init by the hoisted prologue check, update by kind equality).
    try expectProgramTuned(
        \\local n = 16
        \\local total = 0
        \\for outer = 1, 60 do
        \\  local j = 0
        \\  for i = 0, 2 * n - 4, 2 do
        \\    if i < j then total = total + 1 end
        \\    local k = n
        \\    while k <= j do j = j - k; k = k / 2 end
        \\    j = j + k
        \\  end
        \\end
        \\print(total)
    , "360\n", .{ .hotloop = 5, .inspect = &assertGluePeelCompiled });
}

test "doc 39: a numeric-for anchor with the same transition does not peel" {
    // Same int->float transition, but the anchor is a numeric `for` back-edge,
    // not a plain while — `maybeEnterPeel`'s `isPlainWhileAnchor` gate
    // declines and the close takes the ordinary path.
    try expectProgramTuned(
        \\local x = 0
        \\for i = 1, 30 do
        \\  if i >= 5 then x = x + 0.5 else x = x + 1 end
        \\end
        \\print(x)
    , "17\n", .{ .inspect = &assertNoPeel });
}

test "doc 51 F1: aliased-table RMW loop (two SSA paths to one table) runs correctly across all tiers" {
    // The flat alias_doa repro: `t[1]` and `t[2]` hold the SAME table, so the
    // store via one path and the load via the other genuinely alias. Pre-fix
    // the recorder emitted an alias-disambiguation guard contrary to the
    // record-time state — a trace that completed 0 iterations forever (doc 51
    // F1). The full matrix (incl. .record_execute_native) pins that the
    // observed-equal forwarding path produces byte-identical output.
    // acc = sum_{i=1..40} i = 820 (the load sees the just-stored value).
    try expectProgram(
        \\local a = { v = 0 }
        \\local t = { a, a }
        \\local acc = 0
        \\for i = 1, 40 do
        \\  t[1].v = t[1].v + 1
        \\  acc = acc + t[2].v
        \\end
        \\print(acc)
    , "820\n");
}

test "doc 51 F1: variable-trip numeric nest with cross-iteration table aliasing stays tier-equivalent" {
    // A reduced bench/nest_probe.lua: outer `i`, inner `j = i+1..n`, where
    // `bodies[j]` of one outer iteration IS `bodies[i]` of a later one — the
    // cross-outer-iteration alias the unrolled driver trace must forward
    // (observed-equal) or honestly guard (observed-distinct). Float output is
    // tedious to spell; tier-0 equivalence is the oracle.
    try expectTier0Equiv(
        \\local n = 4
        \\local bodies = {}
        \\for i = 1, n do bodies[i] = { x = i * 1.0, v = 0.0 } end
        \\local function advance(dt)
        \\  for i = 1, n do
        \\    local bi = bodies[i]
        \\    local bx, bv = bi.x, bi.v
        \\    for j = i + 1, n do
        \\      local bj = bodies[j]
        \\      local d = bx - bj.x
        \\      bv = bv - d * dt
        \\      bj.v = bj.v + d * dt
        \\    end
        \\    bi.v = bv
        \\    bi.x = bx + dt * bv
        \\  end
        \\end
        \\for k = 1, 30 do advance(0.001) end
        \\local s = 0
        \\for i = 1, n do s = s + i * bodies[i].x + (i * i) * bodies[i].v end
        \\print(string.format("%0.9f", s))
    );
}

/// The root trace anchored at the one numeric `for` in `tr`'s program, and
/// whether native analysis gives its visible variable `SlotClass.alias`.
fn forAliasClass(gpa: std.mem.Allocator, tr: *const trace.Trace) !?nativegen.SlotClass {
    const fa = tr.code.for_alias orelse return null;
    const n = tr.code.instrs.len;
    const kinds = try gpa.alloc(nativegen.Kind, n);
    defer gpa.free(kinds);
    const slot_of = try gpa.alloc(i32, n);
    defer gpa.free(slot_of);
    if (!nativegen.proveKinds(gpa, &tr.code, kinds, slot_of)) return error.ProveFailed;
    var al = nativegen.analyze(gpa, &tr.code, kinds, slot_of) orelse return error.AnalyzeBailed;
    defer al.deinit(gpa);
    for (al.slots) |s| {
        if (s.slot == fa.visible) return s.class;
    }
    return error.VisibleSlotMissing;
}
const nativegen = @import("nativegen.zig");

/// `forBodyKeepsAlias` for the one numeric `for` in `source`'s main chunk.
fn forBodyKeeps(gpa: std.mem.Allocator, source: [:0]const u8) !bool {
    const parser = @import("parser.zig");
    const diag = @import("diag.zig");
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compile(gpa, &heap, source, tree.root, &diags);
    defer chunk.deinit();
    const code = chunk.proto.code;
    for (code, 0..) |ins, pc| {
        if (ins.op == .for_prep) return @import("trace_recorder.zig").RecordingSession.forBodyKeepsAlias(code, @intCast(pc));
    }
    return error.NoNumericFor;
}

test "for alias: the visible variable shares the index's home and every exit writes it the index" {
    // `i` is read only after a side exit (`hit + i` runs on tier-0 once the
    // branch guard fails), so a stale visible slot shows up in `hit`.
    if (comptime !nativegen.is_x64_linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const sources = [_][:0]const u8{
        \\local acc, hit = 0, 0
        \\for i = 1, 3000 do
        \\  if i % 1000 == 0 then hit = hit + i end
        \\  acc = acc + i
        \\end
        \\print(acc, hit)
        ,
        \\local acc, hit = 0, 0
        \\for x = 0.5, 300.5 do
        \\  if x == 150.5 then hit = hit + x end
        \\  acc = acc + x
        \\end
        \\print(acc, hit)
    };
    const expected = [_][]const u8{ "4501500\t6000\n", "45300.5\t150.5\n" };
    for (sources, expected) |src, want| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [64]u8 = undefined;
        var sink = io.Writer.fixed(&buf);
        var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
        defer chunk.deinit();
        try testing.expectEqualStrings(want, sink.buffered());
        var aliased = false;
        for (vm.trace.registry.cache.items) |tr| {
            const class = try forAliasClass(gpa, tr) orelse continue;
            try testing.expectEqual(nativegen.SlotClass.alias, class);
            try testing.expect(tr.native == .compiled);
            aliased = true;
        }
        try testing.expect(aliased);
        try expectProgram(src, want);
    }
}

test "for alias: a body that starts with a loop jumping back to it still binds" {
    // The `while` header is the `for` body's first instruction, so its
    // back-edge arrives at the `for` anchor too. Nothing in the body writes
    // `i` (doc 76 D6 makes it read-only), so the visible variable is the
    // index there as well.
    const src =
        \\local s = 0
        \\for i = 1, 20000 do
        \\  while s % 7 ~= 0 do s = s + 1 end
        \\  s = s + i
        \\end
        \\print(s)
    ;
    const gpa = testing.allocator;
    try testing.expect(try forBodyKeeps(gpa, src));
    try testing.expect(try forBodyKeeps(gpa, "local s = 0 for i = 1, 9 do s = s + i end"));
    try expectProgram(src, "200069997\n");
    if (comptime !nativegen.is_x64_linux) return;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("200069997\n", sink.buffered());
    var bound = false;
    for (vm.trace.registry.cache.items) |tr| bound = bound or tr.code.for_alias != null;
    try testing.expect(bound);
}

test "closure memo: a call once images exist fills its closure's memo with the live image" {
    // The hot loop's entry patch makes the first image, so the calls after
    // it take the memo path (`Vm.closureCode`) rather than the no-image
    // shortcut: `f` from a `.call`, `h` from the host (`callValue`).
    if (comptime !nativegen.is_x64_linux) return error.SkipZigTest;
    const src =
        \\local s = 0
        \\for i = 1, 1000 do s = s + i end
        \\function f(x) return x + s end
        \\function h(x) return x * 2 end
        \\g = f(1) + f(2)
    ;
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [16]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runNativeForTrace(&vm, gpa, src, &sink);
    defer chunk.deinit();
    try testing.expectEqual(@as(i64, 1001003), vm.globals.get(try vm.heap.internValue("g")).asInt());
    const reg = &vm.trace.registry.entry_registry;
    try testing.expect(reg.code_images.count() > 0);
    const cl = function.Closure.fromHeader(vm.globals.get(try vm.heap.internValue("f")).asHeap());
    try testing.expectEqual(reg.image_gen, cl.code_memo_gen);
    try testing.expectEqual(reg.codeFor(cl.proto).ptr, cl.code_memo);
    const hv = vm.globals.get(try vm.heap.internValue("h"));
    const hc = function.Closure.fromHeader(hv.asHeap());
    try testing.expectEqual(function.Closure.code_memo_none, hc.code_memo_gen);
    var res: [1]Value = undefined;
    _ = try vm.callValue(hv, &.{Value.int(21)}, &res);
    try testing.expectEqual(@as(i64, 42), res[0].asInt());
    try testing.expectEqual(reg.image_gen, hc.code_memo_gen);
    try testing.expectEqual(reg.codeFor(hc.proto).ptr, hc.code_memo);
}

test "for alias: a body that may write the index or the visible variable binds nothing" {
    // The compiler emits no such body (doc 76 D6), so it is built by hand:
    // R[0..3] the control block, R[3] the visible variable.
    const RS = @import("trace_recorder.zig").RecordingSession;
    const writes = [_]Instr{
        .{ .op = .move, .a = 3, .b = 5 }, // the visible variable
        .{ .op = .move, .a = 0, .b = 5 }, // the index
        .{ .op = .call, .a = 2, .b = 1, .c = 1 }, // a call based below it
    };
    for (writes) |w| {
        const code = [_]Instr{
            .{ .op = .for_prep, .a = 0, .aux = 1 },
            w,
            .{ .op = .for_loop, .a = 0, .aux = -2 },
        };
        try testing.expect(!RS.forBodyKeepsAlias(&code, 0));
    }
    // Writes above it, a call based past it included, keep the binding.
    const keeps = [_]Instr{
        .{ .op = .move, .a = 4, .b = 3 },
        .{ .op = .call, .a = 4, .b = 1, .c = 1 },
    };
    for (keeps) |w| {
        const code = [_]Instr{
            .{ .op = .for_prep, .a = 0, .aux = 1 },
            w,
            .{ .op = .for_loop, .a = 0, .aux = -2 },
        };
        try testing.expect(RS.forBodyKeepsAlias(&code, 0));
    }
}

const fm_fib =
    \\local function fib(n)
    \\  if n < 2 then return n end
    \\  return fib(n - 1) + fib(n - 2)
    \\end
    \\
;

/// Run `source` natively with head traces on a low threshold and leave `vm`
/// inspectable, as `runNativeForTrace` does.
fn runFrameMotion(vm: *Vm, source: [:0]const u8, sink: *io.Writer) !compiler.Chunk {
    vm.trace.config.hotcall = 4;
    return runNativeForTrace(vm, testing.allocator, source, sink);
}

test "frame motion: recursion after a linked loop nest still pushes and pops natively" {
    // An admitted region keeps the two receipt maps populated for as long
    // as its traces live. The descent gate used to ask for those maps to be
    // empty (`receiptsInert`), so one nest that linked anywhere in a program
    // left every later recursion with `descent_ok = 0`: no push, so no pop,
    // so no ret-cont link ever armed, and each call paid a dispatcher entry
    // (fib(30) after a 300x300 nest: 10,092 M instructions against 1,016 M).
    // The gate now asks only that no activation is open. Output equality
    // cannot tell the two apart, so the witnesses are asserted.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runFrameMotion(&vm, fm_fib ++
        \\local acc = 0
        \\for i = 1, 60 do
        \\  for j = 1, 60 do acc = acc + (i ~ j) % 7 end
        \\end
        \\print(acc)
        \\print(fib(20))
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("10618\n6765\n", sink.buffered());
    // The premise: the nest's region is admitted and still in the maps, and
    // its activation closed when the loop ended.
    const pol = &vm.trace.region_policy;
    try testing.expect(!pol.receiptsInert());
    try testing.expect(pol.noOpenActivation());
    try testing.expect(vm.trace.self_call_pushes >= 100);
    try testing.expect(vm.trace.self_ret_pops >= 100);
    try testing.expect(vm.trace.ret_cont_link_hits >= 100);
}

test "frame motion: a recursion's ret_close runs its closes on trace and pops natively" {
    // Doc 77 §8: each activation's `ret_close` closes `h` on trace, then
    // returns through the native pop (`return_closed_interp`). A close
    // run twice, or none, shows in the count; output cannot tell a native
    // pop from tier 0's return, so the witness is asserted.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runFrameMotion(&vm,
        \\local function mk()
        \\  local c = { n = 0 }
        \\  return c, setmetatable({}, { __close = function() c.n = c.n + 1 end })
        \\end
        \\local c, g = mk()
        \\local function f(n)
        \\  local h <close> = g
        \\  if n == 0 then return 0 end
        \\  return f(n - 1) + 1
        \\end
        \\local s = 0
        \\for i = 1, 30 do s = s + f(20) end
        \\print(s, c.n)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("600\t630\n", sink.buffered());
    try testing.expect(vm.trace.self_call_pushes >= 100);
    try testing.expect(vm.trace.self_ret_pops >= 100);
}

test "frame motion: recursion between the rounds of a nest that reopens its region each round" {
    // The same premise, alternating: the region opens for each round's nest
    // and closes when that nest ends, and the recursion after it runs with
    // the region admitted and no activation open. Once a later round
    // shows pressure again, the set publishes resident (from its parked
    // proof, doc 88 §3.5, or from a streak spanning the rounds' episodes,
    // §3.1) and the region leaves the receipt maps — the recursion must keep
    // frame motion in both states.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runFrameMotion(&vm, fm_fib ++
        \\local total = 0
        \\for round = 1, 8 do
        \\  local acc = 0
        \\  for i = 1, 40 do
        \\    for j = 1, 40 do acc = acc + (i ~ j) % 7 end
        \\  end
        \\  total = total + acc + fib(12 + round % 3)
        \\end
        \\print(total)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("39190\n", sink.buffered());
    try testing.expect(vm.trace.silent_parked_residents + vm.trace.silent_spanning_residents >= 1);
    try testing.expect(vm.trace.registry.native_physical.resident_set_count >= 1);
    try testing.expect(vm.trace.self_call_pushes >= 100);
    try testing.expect(vm.trace.self_ret_pops >= 100);
}

test "frame motion: recursion and loop nests in one program print the same on every leg" {
    // Recursion from a nest's outer body, from its inner body, in a function
    // that runs a nest in every activation, and around a function that runs
    // one. The jit-debug gate runs the pop's region asserts on all of them.
    try expectProgram(fm_fib ++
        \\local total = 0
        \\for round = 1, 8 do
        \\  local acc = 0
        \\  for i = 1, 40 do
        \\    for j = 1, 40 do acc = acc + (i ~ j) % 7 end
        \\  end
        \\  total = total + acc + fib(12 + round % 3)
        \\end
        \\print(total)
    , "39190\n");
    try expectProgram(fm_fib ++
        \\local acc = 0
        \\for i = 1, 60 do
        \\  for j = 1, 60 do acc = acc + (i ~ j) % 7 end
        \\  acc = acc + fib(10)
        \\end
        \\print(acc)
    , "13918\n");
    try expectProgram(fm_fib ++
        \\local acc = 0
        \\for i = 1, 40 do
        \\  for j = 1, 40 do
        \\    acc = acc + (i ~ j) % 7
        \\    if j == i then acc = acc + fib(8) end
        \\  end
        \\  acc = acc + fib(6)
        \\end
        \\print(acc)
    , "5794\n");
    try expectProgram(
        \\local function walk(n)
        \\  local s = 0
        \\  for i = 1, 12 do
        \\    for j = 1, 12 do s = s + (i ~ j) % 5 end
        \\  end
        \\  if n == 0 then return s end
        \\  return s + walk(n - 1) + walk(n - 1)
        \\end
        \\print(walk(6))
    , "33782\n");
    try expectProgram(
        \\local function nest(k)
        \\  local s = 0
        \\  for i = 1, 20 do
        \\    for j = 1, 20 do s = s + (i ~ j) % 5 end
        \\  end
        \\  return s + k
        \\end
        \\local function rec(n)
        \\  if n == 0 then return nest(0) end
        \\  return rec(n - 1) + rec(n - 1) + nest(n)
        \\end
        \\print(rec(6))
    , "95116\n");
}

test "one-shot lane: a small call still takes the lane after a loop nest has linked" {
    // The quiet predicate asked `receiptsInert()` too, so an admitted
    // region anywhere sent every head entry in the program down the long
    // form. It now asks whether THIS trace's receipt can touch the region
    // machine. The loop around the call cannot trace (its `a ~= b` is the
    // program's only `jeq`, which `refuse_op` makes the recorder refuse), so
    // `f` is entered from tier 0 on every round; the lane's own counter is
    // the witness, as in the doc 84 §4.2 test.
    if (comptime !@import("nativegen.zig").is_x64_linux) return error.SkipZigTest;
    var vm = try Vm.init(testing.allocator);
    defer vm.deinit();
    vm.trace.config.refuse_op = .jeq;
    var buf: [64]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    var chunk = try runFrameMotion(&vm,
        \\local function f(n)
        \\  local x = (n * 16809) % 2147483647
        \\  return x % 7
        \\end
        \\local nest = 0
        \\for i = 1, 60 do
        \\  for j = 1, 60 do nest = nest + (i ~ j) % 7 end
        \\end
        \\local a, b = {}, {}
        \\local acc = 0
        \\for i = 1, 400 do
        \\  if a ~= b then acc = acc + f(i) end
        \\end
        \\print(nest, acc)
    , &sink);
    defer chunk.deinit();
    try testing.expectEqualStrings("10618\t1199\n", sink.buffered());
    try testing.expect(!vm.trace.region_policy.receiptsInert());
    try testing.expect(vm.trace.region_policy.noOpenActivation());
    if (std.debug.runtime_safety) try testing.expect(vm.trace.one_shot_lane_entries >= 350);
}
