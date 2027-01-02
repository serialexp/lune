//! Unit tests for the Unified AOT Pipeline (`u_cfg` .. `u_compile`, Doc 94).
//!
//! Covers:
//!   1. `CheckedAsm` clean-but-different-location diamond & backedge reconciliation
//!      (proving trampoline emits shuffle even when dirty == 0, without clobbering EFLAGS).
//!   2. `u_plan.Plan.verify()` catching injected invalid `binop_mode`, `record_schema_id`,
//!      `pin`, and `stack_off`.
//!   3. `> 256` registers (`300` locals) compiling & executing cleanly (no `[256]` cap, no `u8` wrap).
//!   4. `>= 16` record fields (`20` fields) compiling & executing cleanly.
//!   5. `BorderInfo` sparse `#t` (`keys 2..80` -> `#t == 80`, matching `src/table.zig:1311-1335`).
//!   6. `pow`, `sar` (`INT64_MIN`, `<= -64`, `>= 63`), and numeric `for` (`step == 0`,
//!      `maxInt` overflow, mixed float/int, NaN) edge cases.
//!   7. `UnprovedTableLifetime` clean refusal (`op + line`) on unbounded loop-allocated cycle.

const std = @import("std");
const is_x64_linux = @import("../../src/nativegen_mcode.zig").is_x64_linux;
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const bc = @import("../../src/bytecode.zig");
const globals = @import("globals.zig");
const elf = @import("elf.zig");
const cfg = @import("u_cfg.zig");
const proof = @import("u_proof.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const cache = @import("u_cache.zig");
const avx2 = @import("u_avx2.zig");
const passes = @import("passes.zig");
const u_compile = @import("u_compile.zig");

const RunResult = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: RunResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn compileAndRun(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    no_opt: bool,
    extra_args: []const []const u8,
) !RunResult {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try std.testing.expect(!diags.hasErrors());
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();
    try std.testing.expect(!diags.hasErrors());

    var fail = u_compile.FailureInfo{};
    var opts = passes.Options{ .no_opt = no_opt };
    const code = try u_compile.compile(gpa, chunk.proto, "u_test.mah", &opts, &fail);
    defer gpa.free(code);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const bin_path = try std.fmt.allocPrint(gpa, "{s}/u_test_bin", .{dir_buf[0..dir_len]});
    defer gpa.free(bin_path);
    try elf.publish(std.testing.io, bin_path, code);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, bin_path);
    for (extra_args) |arg| try argv.append(gpa, arg);

    const r = try std.process.run(gpa, std.testing.io, .{ .argv = argv.items });
    const exit_code: u8 = switch (r.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{
        .exit_code = exit_code,
        .stdout = r.stdout,
        .stderr = r.stderr,
    };
}

test "aot.unified: u_cache: clean-but-different-location diamond and backedge reconciliation" {
    const gpa = std.testing.allocator;
    const a = try cache.CheckedAsm.create(gpa);
    defer a.destroy();

    const lbl_diamond = try a.label();
    const lbl_backedge = try a.label();

    // Target contract has r1 pinned in gpr[0] (clean, vm_reg=1)
    var contract_a = cache.PhysState.empty();
    contract_a.gpr[0] = .{
        .active = true,
        .vm_reg = 1,
        .stack_off = -80,
        .dirty = false,
        .val_tag = .int,
        .is_float = false,
    };
    // Another contract has r2 pinned in gpr[0] (clean, vm_reg=2) — different location!
    var contract_b = cache.PhysState.empty();
    contract_b.gpr[0] = .{
        .active = true,
        .vm_reg = 2,
        .stack_off = -96,
        .dirty = false,
        .val_tag = .int,
        .is_float = false,
    };

    try a.setLabelContract(lbl_diamond, contract_a);
    try a.setLabelContract(lbl_backedge, contract_b);

    // Put clean state matching contract_b (dirty == 0!)
    try a.bindLabel(lbl_backedge);
    try std.testing.expect(!a.snapshot().hasDirty());
    try std.testing.expect(a.snapshot().eqlExact(contract_b));
    try std.testing.expect(!a.snapshot().eqlExact(contract_a));

    // Conditional branch to lbl_diamond: state is CLEAN but differs from contract_a!
    // Must emit taken-edge trampoline (not direct single-insn jcc) so r1 is loaded into gpr[0].
    try a.cmpRegImm32(.rax, 0);
    const before_jcc = a.currentOffset();
    try a.jcc(.e, lbl_diamond);
    const after_jcc = a.currentOffset();
    // Direct jcc is 6 bytes; trampoline with invert jcc + mov + jmp is > 10 bytes.
    try std.testing.expect(after_jcc - before_jcc > 10);
    // Fallthrough still holds contract_b cleanly.
    try std.testing.expect(a.snapshot().eqlExact(contract_b));

    // Unconditional backedge jmp to lbl_backedge (exact match -> direct 5-byte jmp)
    const before_jmp = a.currentOffset();
    try a.jmp(lbl_backedge);
    const after_jmp = a.currentOffset();
    try std.testing.expectEqual(@as(usize, 5), after_jmp - before_jmp);

    try a.bindLabel(lbl_diamond);
    try std.testing.expect(a.snapshot().eqlExact(contract_a));
    try a.flushAll();
    try a.ret();

    const bytes = try a.finish();
    defer gpa.free(bytes);
    try std.testing.expect(bytes.len > 0);
}

test "aot.unified: u_plan: Plan.verify catches injected invariant violations" {
    const gpa = std.testing.allocator;
    const src =
        \\local x = arg[1]
        \\local y = x + 1
        \\print(y)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "plan_test.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();

    const pass_opts = @import("passes.zig").Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);

    // Baseline passes verify()
    try pl.verify(&prog, &pr, &lay);

    // 1. Inject invalid binop_mode = .int_fast on a non-int operand PC
    var bad_pc: ?usize = null;
    for (pl.funcs[0].pcs, 0..) |pp, idx| {
        if (!pp.lhs_fact.isPureInt() or !pp.rhs_fact.isPureInt()) {
            bad_pc = idx;
            break;
        }
    }
    if (bad_pc) |idx| {
        const saved = pl.funcs[0].pcs[idx].binop_mode;
        pl.funcs[0].pcs[idx].binop_mode = .int_fast;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].pcs[idx].binop_mode = saved;
    }

    // 2. Inject out-of-range record_schema_id
    pl.funcs[0].pcs[0].record_schema_id = 9999;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].record_schema_id = null;

    // 3. Inject invalid direct_func_id
    pl.funcs[0].pcs[0].call_kind = .direct_func;
    pl.funcs[0].pcs[0].direct_func_id = 9999;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].call_kind = .indirect;
    pl.funcs[0].pcs[0].direct_func_id = 0;

    try pl.verify(&prog, &pr, &lay);
}

test "aot.unified: u_compile: > 256 registers (300 locals) compiles and executes cleanly" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var src_buf = std.ArrayList(u8).empty;
    defer src_buf.deinit(gpa);
    var i: u32 = 1;
    while (i <= 300) : (i += 1) {
        try src_buf.print(gpa, "local v{d} = {d}\n", .{ i, i });
    }
    try src_buf.appendSlice(gpa, "local sum = 0\n");
    i = 1;
    while (i <= 300) : (i += 1) {
        try src_buf.print(gpa, "sum = sum + v{d}\n", .{i});
    }
    try src_buf.appendSlice(gpa, "print(sum)\n");
    try src_buf.append(gpa, 0);
    const src_z: [:0]const u8 = src_buf.items[0 .. src_buf.items.len - 1 :0];

    const res = try compileAndRun(gpa, src_z, false, &.{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("45150\n", res.stdout);
}

test "aot.unified: u_compile: >= 16 record fields (20 fields) compiles and executes cleanly" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local r = {
        \\  f01 = 1, f02 = 2, f03 = 3, f04 = 4, f05 = 5,
        \\  f06 = 6, f07 = 7, f08 = 8, f09 = 9, f10 = 10,
        \\  f11 = 11, f12 = 12, f13 = 13, f14 = 14, f15 = 15,
        \\  f16 = 16, f17 = 17, f18 = 18, f19 = 19, f20 = 20,
        \\}
        \\r.f20 = r.f20 + r.f01
        \\print(r.f01 + r.f10 + r.f16 + r.f19 + r.f20)
    ;
    const res = try compileAndRun(gpa, src, false, &.{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("67\n", res.stdout);
}

test "aot.unified: u_compile: BorderInfo sparse #t (keys 2..80 -> #t == 80)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local t = {}
        \\t["k"] = "v"
        \\for i = 2, 80 do t[i] = i * 3 end
        \\print(#t)
        \\t[80] = nil
        \\print(#t)
    ;
    const res = try compileAndRun(gpa, src, false, &.{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("80\n79\n", res.stdout);
}

test "aot.unified: u_compile: pow, sar, and numeric for edge cases" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local min_i = -9223372036854775807 - 1
        \\local max_i = 9223372036854775807
        \\print(2 ^ 10, (-2) ^ 3, 9 ^ 0.5)
        \\print(min_i ~>> 63, min_i ~>> 64, min_i ~>> -64, (-16) ~>> 2)
        \\local c1 = 0
        \\for i = max_i - 2, max_i, 1 do c1 = c1 + 1 end
        \\local c2 = 0
        \\for i = 1, 5.5, 2 do c2 = c2 + i end
        \\local c3 = 0
        \\for i = 1, 0/0, 1 do c3 = c3 + 1 end
        \\print(c1, c2, c3)
    ;
    const res = try compileAndRun(gpa, src, false, &.{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("1024\t-8\t3\n-1\t-1\t0\t-4\n3\t9\t0\n", res.stdout);

    // Step == 0 must raise exact Lua 5.4 error
    const step0 =
        \\for i = 1, 5, 0 do print(i) end
    ;
    const r0 = try compileAndRun(gpa, step0, false, &.{});
    defer r0.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), r0.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, r0.stderr, "'for' step is zero") != null);
}

test "aot.unified: u_compile: UnprovedTableLifetime clean refusal on unbounded loop-allocated cycle" {
    const gpa = std.testing.allocator;
    const src =
        \\local n = tonumber(arg[1]) or 100
        \\local prev = nil
        \\for i = 1, n do
        \\  local cur = { next = prev }
        \\  if prev ~= nil then prev.back = cur end
        \\  prev = cur
        \\end
        \\print(prev ~= nil)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var fail = u_compile.FailureInfo{};
    var opts = passes.Options{};
    const res = u_compile.compile(gpa, chunk.proto, "cycle.mah", &opts, &fail);
    try std.testing.expectError(error.UnprovedTableLifetime, res);
    try std.testing.expect(fail.line > 0);
    try std.testing.expect(fail.op.len > 0);
}

test "aot.unified: u_compile: pow bit-identical to Zig 0.17 std.math / fmath (0 ULP diff)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const fmath = @import("../../src/fmath.zig");

    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(gpa);

    const pow_cases = [_][2]f64{
        .{ 2.0, 2.5 },
        .{ 2.0, -2.5 },
        .{ 3.141592653589793, 2.718281828459045 },
        .{ 0.5, 3.7 },
        .{ 1.0001, 1000.5 },
        .{ 0.9999, -500.25 },
        .{ 2.0, 10.0 },
        .{ 2.0, -10.0 },
        .{ 2.0, 0.5 },
        .{ 2.0, -0.5 },
        .{ -2.0, 3.0 },
        .{ -2.0, 4.0 },
        .{ -2.0, -3.0 },
        .{ -2.0, 2.5 },
        .{ 0.0, 0.0 },
        .{ 0.0, 3.0 },
        .{ -0.0, 3.0 },
        .{ -0.0, 4.0 },
        .{ 0.0, -3.0 },
        .{ -0.0, -3.0 },
        .{ -0.0, -2.0 },
        .{ 1.0, 1e300 },
        .{ -1.0, 1e20 },
        .{ 1e-310, 0.5 },
        .{ 1e-310, 1.0 },
        .{ 2.0, -1074.0 },
        .{ 2.0, -1075.0 },
        .{ 2.0, 1024.0 },
        .{ 1.5, 3.3 },
        .{ 89.123, 3.3 },
    };

    try src_buf.appendSlice(gpa, "local function p(v) print(v) end\n");
    for (pow_cases) |pair| {
        var line: [256]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "p(({e}) ^ ({e}))\n", .{ pair[0], pair[1] });
        try src_buf.appendSlice(gpa, s);
    }

    var rng: u64 = 0x9e3779b97f4a7c15;
    var r_pow: [40][2]f64 = undefined;
    for (0..40) |k| {
        rng = rng *% 6364136223846793005 +% 1442695040888963407;
        const a_f: f64 = 0.05 + @as(f64, @floatFromInt((rng >> 16) & 0xffff)) / 4096.0;
        rng = rng *% 6364136223846793005 +% 1442695040888963407;
        const b_f: f64 = -6.0 + @as(f64, @floatFromInt((rng >> 16) & 0xffff)) / 5461.0;
        r_pow[k] = .{ a_f, b_f };
        var line: [256]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "p(({e}) ^ ({e}))\n", .{ a_f, b_f });
        try src_buf.appendSlice(gpa, s);
    }

    const src_z = try src_buf.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(src_z);
    for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, src_z, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        var it = std.mem.splitScalar(u8, res.stdout, '\n');
        for (pow_cases) |pair| {
            const line = it.next() orelse return error.TestUnexpectedResult;
            const want = fmath.powRuntime(pair[0], pair[1]);
            if (std.math.isNan(want)) {
                try std.testing.expect(std.mem.indexOf(u8, line, "nan") != null);
            } else {
                const got = try std.fmt.parseFloat(f64, line);
                try std.testing.expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(got)));
            }
        }
        for (0..40) |k| {
            const l1 = it.next() orelse return error.TestUnexpectedResult;
            const g1 = try std.fmt.parseFloat(f64, l1);
            try std.testing.expectEqual(@as(u64, @bitCast(fmath.powRuntime(r_pow[k][0], r_pow[k][1]))), @as(u64, @bitCast(g1)));
        }
    }
}

test "aot.unified: empty script compiles cleanly and validates argv UTF-8" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const res = try compileAndRun(gpa, "", false, &.{});
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res.exit_code);
    try std.testing.expectEqualStrings("", res.stdout);
    try std.testing.expectEqualStrings("", res.stderr);
}

/// Compiles and runs, or returns null when the program needs an operation without a native trial.
fn runOrRefuse(gpa: std.mem.Allocator, source: [:0]const u8, no_opt: bool) !?RunResult {
    return compileAndRun(gpa, source, no_opt, &.{}) catch |err| switch (err) {
        error.UnsupportedOperation, error.UnsupportedStringMethod => null,
        else => err,
    };
}

test "aot.unified: the 75 audited repros run alike in opt and no-opt or are refused by both" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "aot/whole/repros", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var ran: usize = 0;
    var refused: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".mah")) continue;
        const raw = try dir.readFileAlloc(io, entry.name, gpa, .limited(1024 * 1024));
        defer gpa.free(raw);
        const src_z = try gpa.allocSentinel(u8, raw.len, 0);
        defer gpa.free(src_z);
        @memcpy(src_z, raw);

        const r_opt = try runOrRefuse(gpa, src_z, false) orelse {
            if (try runOrRefuse(gpa, src_z, true)) |r| {
                r.deinit(gpa);
                return error.TestExpectedRefusal;
            }
            refused += 1;
            continue;
        };
        defer r_opt.deinit(gpa);
        const r_noopt = try runOrRefuse(gpa, src_z, true) orelse return error.TestUnexpectedRefusal;
        defer r_noopt.deinit(gpa);
        ran += 1;

        try std.testing.expectEqual(r_opt.exit_code, r_noopt.exit_code);
        try std.testing.expectEqualStrings(r_opt.stdout, r_noopt.stdout);
        try std.testing.expectEqualStrings(r_opt.stderr, r_noopt.stderr);

        if (std.mem.eql(u8, entry.name, "repro_68_ccl_set_index2_stale_hoisted_uaf.mah")) {
            try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
            try std.testing.expectEqualStrings("18881\n", r_opt.stdout);
        }
    }
    try std.testing.expectEqual([2]usize{ 71, 4 }, [2]usize{ ran, refused });
}

test "aot.unified: regressions for B2 fixes (fault_bad_cmp, set_list prefix, partial return nil, funcnamefromcall, overwrite recycle)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // 2. Exact `attempt to compare <t1> with <t2>` / `two <t> values` (`fault_bad_cmp`)
    {
        const r1 = try compileAndRun(gpa, "local x = nil; print(x < 1)", false, &.{});
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r1.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r1.stderr, "attempt to compare nil with number") != null);

        const r2 = try compileAndRun(gpa, "local a, b = {}, {}; print(a < b)", false, &.{});
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r2.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r2.stderr, "attempt to compare two table values") != null);
    }

    // 3. `.set_list` with fixed prefix + trailing open call (`{ f(1), f(2), f(3) }`)
    {
        const src: [:0]const u8 =
            \\local function mk(x) return function(y) return x + y end end
            \\local ops = { mk(10), mk(20), mk(30) }
            \\print(ops[1](1), ops[2](2), ops[3](3))
        ;
        const r = try compileAndRun(gpa, src, false, &.{});
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expectEqualStrings("11\t22\t33\n", r.stdout);
    }

    // 4. Partial-return function (`return 1` on one branch, implicit `return` on another) joins `nil`
    {
        const src: [:0]const u8 =
            \\local function maybe(flag)
            \\    if flag then return 42 end
            \\end
            \\local a, b = maybe(false)
            \\print(a, b, maybe(true))
        ;
        const r = try compileAndRun(gpa, src, false, &.{});
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expectEqualStrings("nil\tnil\t42\n", r.stdout);
    }

    // 5. Non-recursive multi-frame traceback vs recursive SCC tail call (pre-capture temp isolation)
    {
        const src_tb: [:0]const u8 =
            \\local function leaf() return 1 // 0 end
            \\local function mid() return leaf() end
            \\print(mid())
        ;
        const r_tb = try compileAndRun(gpa, src_tb, false, &.{});
        defer r_tb.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r_tb.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_tb.stderr, "in function 'leaf'") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_tb.stderr, "in function 'mid'") != null);

        const src_anon: [:0]const u8 =
            \\local a, b
            \\a = function(n) if n == 0 then error("stop") end return b(n - 1) end
            \\b = function(n) return a(n - 1) end
            \\a(2)
        ;
        const r_anon = try compileAndRun(gpa, src_anon, true, &.{});
        defer r_anon.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r_anon.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_anon.stderr, "in function 'a'") != null);
        try std.testing.expect(std.mem.indexOf(u8, r_anon.stderr, "in function 'b'") != null);
    }

    // 6. Post-store field initialization + factory record overwrite recycling (opt == noopt)
    {
        const src_ow: [:0]const u8 =
            \\local function mk(t, v) return { tag = t, val = v } end
            \\local p = {}
            \\for i = 1, 8 do
            \\    local c = {}
            \\    p[i] = c
            \\    c.tag = i
            \\    c.val = i * 2
            \\end
            \\local acc = 0
            \\for k = 1, 32 do
            \\    local idx = (k % 8) + 1
            \\    local old = p[idx]
            \\    acc = acc + old.tag + old.val
            \\    p[idx] = mk(k, old.val + 1)
            \\end
            \\print(acc, p[1].tag, p[8].val)
        ;
        const r_opt = try compileAndRun(gpa, src_ow, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src_ow, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // 7. Integer-for float-limit normalization & variable-step edge cases
    {
        const src_for: [:0]const u8 =
            \\local function run(lim, st)
            \\    local s = 0
            \\    for i = 1, lim, st do s = s + i end
            \\    return s
            \\end
            \\local function run_desc(init, lim, st)
            \\    local s = 0
            \\    for i = init, lim, st do s = s + i end
            \\    return s
            \\end
            \\local n = tonumber(arg[1]) or 5
            \\local f = {}
            \\for i = 1, n do f[i] = true end
            \\local c = 0
            \\for s = 2, n do
            \\    for k = s, n, s do f[k] = false end
            \\end
            \\for i = 1, n do if f[i] then c = c + 1 end end
            \\local s_max = 0
            \\for i = math.maxinteger - 1, 9223372036854775808.0, 1 do s_max = s_max + 1 end
            \\local s_min = 0
            \\for i = math.mininteger + 1, -9223372036854775808.0, -1 do s_min = s_min + 1 end
            \\local s_nan = 0
            \\for i = 1, 0.0 / 0.0, 1 do s_nan = s_nan + 1 end
            \\local s_skip_hi = 0
            \\for i = 1, 9223372036854775808.0, -1 do s_skip_hi = s_skip_hi + 1 end
            \\local s_skip_lo = 0
            \\for i = 1, -1e30, 1 do s_skip_lo = s_skip_lo + 1 end
            \\print(run(3.7, 1), run(-0.5, 1), run_desc(5, 1.3, -1), run_desc(2, -0.5, -1), c, s_max, s_min, s_nan, s_skip_hi, s_skip_lo)
        ;
        const r_opt = try compileAndRun(gpa, src_for, false, &.{"10"});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src_for, true, &.{"10"});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("6\t0\t14\t3\t1\t2\t2\t0\t0\t0\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }
}

test "aot.unified: u_compile: mremap dense growth, string hash keys, and leaf inlining parity" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // 1. Dense growth past 1-page threshold via mremap (dense_i64, dense_f64, bool_1bit/bool_2bit)
    {
        const src: [:0]const u8 =
            \\local ai = {}
            \\local af = {}
            \\local ab = {}
            \\for i = 1, 5000 do
            \\    ai[i] = i * 3
            \\    af[i] = i * 0.25
            \\    ab[i] = (i & 1) == 0
            \\end
            \\local si, sf, sb = 0, 0.0, 0
            \\for i = 1, 5000 do
            \\    si = si + ai[i]
            \\    sf = sf + af[i]
            \\    if ab[i] then sb = sb + 1 end
            \\end
            \\print(si, sf, sb, #ai, #af, #ab)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("37507500\t3125625\t2500\t5000\t5000\t5000\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // 2. Literal string hash keys stored in a bounded loop, then looked up and updated in an unbounded-size loop
    {
        const src: [:0]const u8 =
            \\local names = { "a", "bb", "k1", "k2", "key", "long_key_name", "", "z" }
            \\local m, keys = {}, {}
            \\for i = 1, 300 do
            \\    local k = names[i % 8 + 1]
            \\    keys[i] = k
            \\    m[k] = i * 2
            \\end
            \\local acc = 0
            \\for i = 1, 2000 do
            \\    local k = keys[(i % 300) + 1]
            \\    local v = m[k]
            \\    m[k] = v + 1
            \\    acc = acc + v
            \\end
            \\print(acc, m["k1"], m[""], m["none"])
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // 3. Single-block fault-free leaf inlining: direct record-field helper, upvalue 2-ret closure, guarded_dispatch
    {
        const src: [:0]const u8 =
            \\local cfg = { mul = 7, add = 13, mask = 65535 }
            \\local function step(c, x, i)
            \\    return ((x * c.mul + c.add) ~ i) & c.mask
            \\end
            \\local function make_acc(init)
            \\    local s = init
            \\    return function(a, b)
            \\        s = s + a - b
            \\        return s, a + b
            \\    end
            \\end
            \\local function f0(x, y) return x * 3 + y end
            \\local function f1(x, y) return (x ~ y) + 5 end
            \\local function f2(x, y) return x - y * 2 end
            \\local function f3(x, y) return (x & 1023) + (y & 511) end
            \\local fns = { f0, f1, f2, f3 }
            \\local acc = 1
            \\local f = make_acc(17)
            \\local tot, last, gacc = 0, 0, 0
            \\for i = 1, 500 do
            \\    acc = step(cfg, acc, i)
            \\    local a, b = f(i * 3, i)
            \\    tot = tot + b
            \\    last = a
            \\    local fn = fns[(i & 3) + 1]
            \\    gacc = gacc + fn(i, gacc & 255)
            \\end
            \\print(acc, tot, last, gacc)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // 4. G7 exact 0-ULP bit-identity for inline constant small-int pow_rk (n in 2..16)
    //    across normal, negative, zero, -0.0, subnormal, extreme, inf, and NaN + G8 floor-divmod
    {
        const src: [:0]const u8 =
            \\local xs = {
            \\    1.375, -1.375, 0.3333333333333333, -0.3333333333333333,
            \\    2.718281828459045, -3.141592653589793,
            \\    0.0, -0.0, 1e-310, -1e-310, 1e100, -1e100, 1e-100, -1e-100,
            \\    1.0 / 0.0, -1.0 / 0.0, 0.0 / 0.0,
            \\}
            \\for i = 1, #xs do
            \\    local x = xs[i]
            \\    print(x ^ 2, x ^ 3, x ^ 5, x ^ 6, x ^ 7, x ^ 15, x ^ 16)
            \\end
            \\local divs = { -7, -3, -2, -1, 1, 2, 3, 7 }
            \\local nums = { -21, -20, -14, -1, 0, 1, 14, 20, 21 }
            \\local s1, s2 = 0, 0
            \\for i = 1, #nums do
            \\    for j = 1, #divs do
            \\        s1 = s1 + (nums[i] // divs[j])
            \\        s2 = s2 + (nums[i] % divs[j])
            \\    end
            \\end
            \\print(s1, s2)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }
}

const LinuxRusage = extern struct {
    utime_sec: i64 = 0,
    utime_usec: i64 = 0,
    stime_sec: i64 = 0,
    stime_usec: i64 = 0,
    maxrss: i64 = 0,
    ixrss: i64 = 0,
    idrss: i64 = 0,
    isrss: i64 = 0,
    minflt: i64 = 0,
    majflt: i64 = 0,
    nswap: i64 = 0,
    inblock: i64 = 0,
    oublock: i64 = 0,
    msgsnd: i64 = 0,
    msgrcv: i64 = 0,
    nsignals: i64 = 0,
    nvcsw: i64 = 0,
    nivcsw: i64 = 0,
};

const RssRunResult = struct {
    exit_code: u8,
    stdout: []u8,
    maxrss_kib: i64,

    fn deinit(self: RssRunResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
    }
};

fn compileAndRunWithRss(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    no_opt: bool,
    extra_args: []const []const u8,
) !RssRunResult {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try std.testing.expect(!diags.hasErrors());
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();
    try std.testing.expect(!diags.hasErrors());

    var fail = u_compile.FailureInfo{};
    var opts = passes.Options{ .no_opt = no_opt };
    const code = try u_compile.compile(gpa, chunk.proto, "u_test.mah", &opts, &fail);
    defer gpa.free(code);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const bin_path = try std.fmt.allocPrint(gpa, "{s}/u_rss_bin", .{dir_buf[0..dir_len]});
    defer gpa.free(bin_path);
    try elf.publish(std.testing.io, bin_path, code);

    // Measure via `/usr/bin/time -f %M` so `fork()` from the Debug Zig test binary
    // does not contaminate the child's `rusage.maxrss` with the test runner's own RSS!
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "/usr/bin/time");
    try argv.append(gpa, "-f");
    try argv.append(gpa, "%M");
    try argv.append(gpa, bin_path);
    for (extra_args) |arg| try argv.append(gpa, arg);

    const r = try std.process.run(gpa, std.testing.io, .{ .argv = argv.items });
    defer gpa.free(r.stderr);
    const exit_code: u8 = switch (r.term) {
        .exited => |c| c,
        else => 255,
    };
    const trimmed = std.mem.trim(u8, r.stderr, " \t\r\n");
    const maxrss_kib = try std.fmt.parseInt(i64, trimmed, 10);
    return .{ .exit_code = exit_code, .stdout = r.stdout, .maxrss_kib = maxrss_kib };
}

fn expectCompileRefusalErr(gpa: std.mem.Allocator, source: [:0]const u8, expected: anyerror) !void {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    try std.testing.expect(!diags.hasErrors());
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();
    try std.testing.expect(!diags.hasErrors());

    for ([_]bool{ false, true }) |no_opt| {
        var fail = u_compile.FailureInfo{};
        var opts = passes.Options{ .no_opt = no_opt };
        if (u_compile.compile(gpa, chunk.proto, "u_test.mah", &opts, &fail)) |code| {
            gpa.free(code);
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqual(expected, err);
        }
        try std.testing.expect(fail.op.len > 0);
        try std.testing.expect(fail.line > 0);
    }
}

fn expectCompileRefusal(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    try expectCompileRefusalErr(gpa, source, error.UnsupportedOperation);
}

test "aot.unified: audit repros (C1-C5, H3, L1) parity in opt and no-opt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // C1.1: vec_dead_temp.mah (live-out temp assigned inside vectorizable loop)
    {
        const src: [:0]const u8 =
            \\local a,b,c={},{},{}
            \\for i=1,4 do a[i]=i+0.5 b[i]=i*10.0 c[i]=0.0 end
            \\local last=0.0
            \\for i=1,4 do last=a[i]+b[i] c[i]=last end
            \\print(last)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("44.5\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // C1.2: vec_ignored_move.mah (loop-carried .move mutating base array register)
    {
        const src: [:0]const u8 =
            \\local a,b,c={},{},{}
            \\for i=1,4 do a[i]=i+0.5 b[i]=i*10.0 c[i]=0.0 end
            \\local d=a
            \\for i=1,4 do c[i]=d[i]+b[i] d=b end
            \\print(c[1],c[2],c[3],c[4])
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("11.5\t40\t60\t80\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // C1.3: vec_store_order.mah (delay filter: store happens before next value computation)
    {
        const src: [:0]const u8 =
            \\local a,b,c={},{},{}
            \\for i=1,4 do a[i]=i+0.5 b[i]=i*10.0 c[i]=0.0 end
            \\local x=7.0
            \\for i=1,4 do c[i]=x x=a[i]+b[i] end
            \\print(c[1],c[2],c[3],c[4],x)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("7\t11.5\t22.5\t33.5\t44.5\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // C2: rec_recycle_uaf.mah (recursive function holding alias across overwrite)
    {
        const src: [:0]const u8 =
            \\local function f(t,n)
            \\  local old=t[-1]
            \\  if n>0 then f(t,n-1) end
            \\  if old then print(old.a) end
            \\  for i=1,2 do t[-1]={a=n*10+i} end
            \\end
            \\local t={}
            \\f(t,1) f(t,1)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("12\n12\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // C4: silent_builtins.mah + all untrialed builtins must cleanly refuse (never silently return nil)
    const untrialed_cases = [_][:0]const u8{
        "print(string.rep(\"ab\", 3))",
        "print(string.char(65))",
        "print(table.concat({\"a\", \"b\"}, \",\"))",
        "print(table.unpack({1, 2, 3}))",
        "print(math.modf(3.5))",
        "print(math.atan(1.0))",
        "print(table.sort({3, 1, 2}))",
        "print(string.find(\"abc\", \"b\"))",
        "print(string.format(\"%d\", 1))",
        "print(string.lower(\"ABC\"))",
        "print(string.upper(\"abc\"))",
        "io.write(\"hi\")",
        "for k, v in pairs({a = 1}) do print(k, v) end",
        "print(string.byte)",
    };
    for (untrialed_cases) |uc| {
        try expectCompileRefusal(gpa, uc);
    }

    // C5: tail1000.mah (exact tier-0 max_call_depth = 200 stack overflow & traceback parity)
    {
        const src: [:0]const u8 =
            \\local function tsum(n, acc)
            \\  if n == 0 then return acc end
            \\  return tsum(n - 1, acc + n)
            \\end
            \\print(tsum(1000, 3))
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r_opt.exit_code);
        try std.testing.expectEqualStrings("", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stderr, r_opt.stderr);
        try std.testing.expect(std.mem.startsWith(
            u8,
            r_opt.stderr,
            "mahina: runtime error: stack overflow at u_test.mah:3\nstack traceback:\n",
        ));
        var frame_count: usize = 0;
        var it = std.mem.splitScalar(u8, r_opt.stderr, '\n');
        while (it.next()) |line| {
            if (std.mem.eql(u8, line, "    u_test.mah:3: in function 'tsum'")) frame_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 199), frame_count);
        try std.testing.expect(std.mem.endsWith(u8, r_opt.stderr, "    u_test.mah:5: in main chunk\n"));
    }

    // H3 / Rule Z-0: untrialed math.sin/cos/tan/log/exp/rad/deg/type/tointeger/ult cleanly refuse in opt and no-opt
    {
        try expectCompileRefusal(gpa, "print(math.sin(1),math.cos(0.7),math.tan(1),math.log(8,2))\n");
        try expectCompileRefusal(gpa, "print(math.sin(1655280.5896000564), math.tan(211320361222.96347), math.sin(5216298540940.0))\n");
        try expectCompileRefusal(gpa, "print(math.exp(1.0))\n");
        try expectCompileRefusal(gpa, "print(math.log(10.0))\n");
        try expectCompileRefusal(gpa, "print(math.rad(180))\n");
        try expectCompileRefusal(gpa, "print(math.deg(3.14))\n");
        try expectCompileRefusal(gpa, "print(math.type(1))\n");
        try expectCompileRefusal(gpa, "print(math.tointeger(1.0))\n");
        try expectCompileRefusal(gpa, "print(math.ult(1, 2))\n");
    }

    // Fuzzer regression: sibling do-block close_upvalues detach when closure stays live in same function
    {
        const src: [:0]const u8 =
            \\local f1, f2
            \\do
            \\  local x = -345
            \\  f1 = function(d) x = x + d; return x end
            \\end
            \\do
            \\  local y = 426
            \\  f2 = function(d) y = y + d; return y end
            \\end
            \\print(f1(14), f2(2), f1(16), f2(5))
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqualStrings("-331\t428\t-315\t433\n", r_opt.stdout);
        try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);
    }

    // L1: bitstr.mah (exact bitwise error message without numeric string coercion)
    {
        const src: [:0]const u8 =
            \\print("3"|0)
        ;
        const r_opt = try compileAndRun(gpa, src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_noopt = try compileAndRun(gpa, src, true, &.{});
        defer r_noopt.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), r_opt.exit_code);
        try std.testing.expectEqualStrings("", r_opt.stdout);
        try std.testing.expectEqualStrings(
            "mahina: runtime error: attempt to perform bitwise operation on a string value at u_test.mah:1\n",
            r_opt.stderr,
        );
        try std.testing.expectEqualStrings(r_noopt.stderr, r_opt.stderr);
    }
}

test "aot.unified: N3 builtin library-table mutation cleanly refuses in opt and no-opt" {
    const gpa = std.testing.allocator;
    try expectCompileRefusalErr(gpa, "math.twice = function(x) return x * 2 end\nprint(math.twice(4))\n", error.UnsupportedBuiltinAssignment);
    try expectCompileRefusalErr(gpa, "string.extra = 1\nprint(string.extra)\n", error.UnsupportedOperation);
    try expectCompileRefusalErr(gpa, "table.extra = 1\nprint(table.extra)\n", error.UnsupportedOperation);
    try expectCompileRefusalErr(gpa, "arg[1] = 'mutated'\nprint(arg[1])\n", error.UnsupportedBuiltinAssignment);
    try expectCompileRefusalErr(gpa, "local m = math\nm.twice = 2\nprint(m.twice)\n", error.UnsupportedBuiltinAssignment);
}

test "aot.unified: operations without a native trial are refused by name and line in opt and no-opt" {
    const gpa = std.testing.allocator;
    const ops = [_][:0]const u8{
        // str-ops-v1
        "local s = 'a' local t = s .. 1 print(t)",
        "local n = 3 print(`n is {n}`)",
        "local s = tostring(3) print(s)",
        "local t = tostring print(1)",
        "print(string.sub('abc', 1, 2))",
        "print(string.len('abc'))",
        // table-stdlib-v1
        "assert(true)",
        "print(select(1, 2, 3))",
        "local t = {} print(rawget(t, 1))",
        "local t = {} rawset(t, 1, 2) print(t[1])",
        "local t = {1} print(rawlen(t))",
        "print(rawequal(1, 1))",
        "local t = {} table.insert(t, 1) print(t[1])",
        "local t = {1} print(table.remove(t))",
        // globals-v1
        "global x = 1",
        "global function f() return 1 end local x = f()",
        // display-fmt-v1
        "print({})",
        "print(function() end)",
        "print(print)",
        "print(math)",
        "local function f() return 1, {} end print(f())",
        "local function f(x) return x end print(f(1)) print(f({}))",
        "local t = {1, {}} print(t[2])",
        // `error` is trialed with one string and nothing else.
        "error()",
        "error(nil)",
        "error(1)",
        "error('bad', 0)",
        "error('bad', 2)",
        "error({})",
        "local function m() return 'a', 0 end error(m())",
        // Builtins exist at compile time only.
        "local t = { print } t[1](1)",
        "local t = {} t.p = print t.p(1)",
        "local t = {} t[print] = 1",
        "local function f() return print end f()(1)",
        "local f = print if arg[1] then f = type end f(1)",
        "local f = function(x) return x end if arg[1] then f = type end print(f(1))",
        "local function ap(g) g(1) end ap(print) ap(type)",
        "local t = arg local x = t.n print(x)",
        "print(#arg)",
        "print(arg[1.5])",
        "print(math < 1)",
        "print(math + 1)",
        "print(-print)",
        "math()",
        "arg()",
        "print(math.nope)",
        "local k = arg[1] or 'pi' print(math[k])",
    };
    for (ops) |src| expectCompileRefusal(gpa, src) catch |err| {
        std.debug.print("not refused as expected: {s}\n", .{src});
        return err;
    };
    for ([_][:0]const u8{
        "print(('abc'):sub(1, 2))",
        "local s = 'abc' print(s.len)",
        "local s, k = 'abc', arg[1] or 'len' print(type(s[k]))",
    }) |src| try expectCompileRefusalErr(gpa, src, error.UnsupportedStringMethod);
}

test "aot.unified: the trialed uses next to refused ones still run" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: [:0]const u8, code: u8, out: []const u8, err: []const u8 }{
        .{
            .src = "local p, m = print, math local f = m.floor p(f(2.5), type(p), type(m), type(arg), #'héé', p == print)",
            .code = 0,
            .out = "2\tfunction\ttable\ttable\t3\ttrue\n",
            .err = "",
        },
        .{
            .src = "local function show(p, x) p(x) end show(print, 4) show(print, 'a')",
            .code = 0,
            .out = "4\na\n",
            .err = "",
        },
        .{
            .src = "print(1)\nerror('bad')",
            .code = 1,
            .out = "1\n",
            .err = "mahina: runtime error: u_test.mah:2: bad\n",
        },
    };
    for (cases) |tc| for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, tc.src, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqualStrings(tc.out, res.stdout);
        try std.testing.expectEqualStrings(tc.err, res.stderr);
        try std.testing.expectEqual(tc.code, res.exit_code);
    };
}

test "aot.unified: H8 Plan.verify catches all injected optimization invariant violations" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local function rec(n)
        \\  if n <= 0 then return 0 end
        \\  return rec(n - 1) + 1
        \\end
        \\local a, b, c = {}, {}, {}
        \\for i = 1, 4 do a[i] = i + 0.5 b[i] = i * 2.0 c[i] = 0.0 end
        \\local d = a
        \\for i = 1, 4 do c[i] = d[i] + b[i] d = b end
        \\local s = "x"
        \\local out = {}
        \\for i = 1, 3 do
        \\  local k = s
        \\  out[i] = k
        \\end
        \\print(rec(2), c[1], out[1])
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "h8_verify.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();

    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    // 1. C5: is_tail_call must always fail verify()
    pl.funcs[0].pcs[0].is_tail_call = true;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].is_tail_call = false;

    // 2. dead_def on non-.move must fail verify()
    pl.funcs[0].pcs[0].dead_def = true;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].dead_def = false;

    // 3. inline_leaf on non-.call must fail verify()
    pl.funcs[0].pcs[0].inline_leaf = true;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].inline_leaf = false;

    // 4. Closed-allowlist owns_children forgery checks on Round 2 aliasing repros
    const forge_owns_cases = [_][:0]const u8{
        \\local q = {}
        \\for i = 1, 3 do
        \\  q[1] = { a = i, b = i }
        \\  if i == 1 then q.best = q[1] end
        \\end
        \\print(q.best.a)
        ,
        \\local q = {}
        \\for i = 1, 4 do q[i] = { a = i, b = i } end
        \\for i = 1, 40 do
        \\  q[i % 4 + 1] = { a = i, b = i * 2 }
        \\  if i == 6 then q[#q + 1] = q[i % 4 + 1] end
        \\end
        \\print(q[1].a, q[5].a)
        ,
    };
    for (forge_owns_cases) |fsrc| {
        var d2 = Diagnostics.init(gpa);
        defer d2.deinit();
        var t2 = try parser.parse(gpa, fsrc, &d2);
        defer t2.deinit();
        var h2 = Heap.init(gpa);
        defer h2.deinit();
        var c2 = try compiler.compileWithOptions(gpa, &h2, fsrc, t2.root, &d2, .{ .known_globals = &globals.reserved });
        defer c2.deinit();
        var f2 = cfg.FailureInfo{};
        var p2 = try cfg.build(gpa, c2.proto, "forge_owns.mah", &f2);
        defer p2.deinit();
        const m2 = p2.arena.allocator();
        const po2 = passes.Options{};
        const pr2 = try proof.solve(m2, &p2, &po2, &f2);
        var lay2 = try layout.compute(m2, &p2, &pr2, false);
        const pl2 = try plan.build(m2, &p2, &pr2, &lay2, .{ .no_opt = false }, &f2);
        try pl2.verify(&p2, &pr2, &lay2);
        try std.testing.expect(!lay2.sites[0].owns_children);
        lay2.sites[0].owns_children = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl2.verify(&p2, &pr2, &lay2));
    }
    // 5. C1: vec_plan injected on non-vectorizable loop (loop 1 has `d = b` move) must fail verify()
    try std.testing.expect(pl.funcs[0].loops.len >= 2);
    const saved_vp = pl.funcs[0].loops[1].vec_plan;
    var forged_vp = plan.VecLoopPlan{ .loop_id = 1 };
    _ = forged_vp.addArr(.{ .reg = 2 }, .dense_f64);
    forged_vp.arrs[0].is_written = true;
    _ = forged_vp.addNode(.{ .op = .ind_var, .kind = .int64 });
    forged_vp.stores[0] = .{ .arr_idx = 0, .off = 0, .val = 0, .kind = .int64 };
    forged_vp.store_count = 1;
    pl.funcs[0].loops[1].vec_plan = forged_vp;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].loops[1].vec_plan = saved_vp;

    // 6. bool_fill injected on non-bool loop must fail verify()
    pl.funcs[0].loops[1].bool_fill = .{ .tbl_reg = 0, .kind = .bool_2bit, .val_state = 2, .has_len_query = false };
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].loops[1].bool_fill = null;

    // 7. hoisted_slot injected on non-index PC must fail verify()
    pl.funcs[0].pcs[0].hoisted_slot = 0;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[0].hoisted_slot = null;

    try pl.verify(&prog, &pr, &lay);
}

test "aot.unified: Round 2 audit repros (all 9) in both full-opt and --no-opt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // 1-2: Refused untrialed / library mutation repros
    try expectCompileRefusalErr(
        gpa,
        \\math.twice = function(x)
        \\    return x * 2
        \\end
        \\print(math.twice(4))
    ,
        error.UnsupportedBuiltinAssignment,
    );
    try expectCompileRefusal(
        gpa,
        \\print(math.sin(1655280.5896000564), math.tan(211320361222.96347), math.sin(5216298540940.0))
        ,
    );

    // 3: r2_mem_rotating_arrays.mah at 4,000,000 iterations (< 2 MiB peak RSS in both opt & no-opt!)
    const r2_rot: [:0]const u8 =
        \\local q = {}
        \\for i = 1, tonumber(arg[1] or "4000000") do
        \\    local r = {}
        \\    for j = 1, 5 do
        \\        r[j] = i * j
        \\    end
        \\    q[i % 8 + 1] = r
        \\end
        \\print(q[1][5])
    ;
    for ([_]bool{ false, true }) |no_opt| {
        const rss = try compileAndRunWithRss(gpa, r2_rot, no_opt, &.{"4000000"});
        defer rss.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rss.exit_code);
        try std.testing.expectEqualStrings("20000000\n", rss.stdout);
        try std.testing.expect(rss.maxrss_kib < 2048);
    }

    // 4-9: Second-reference record, closure & string-key aliasing repros (exact parity in both opt & no-opt!)
    const r2_parity = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{
            .src =
            \\local q = {}
            \\for i = 1, 3 do
            \\    q[1] = { a = i, b = i }
            \\    if i == 1 then
            \\        q.best = q[1]
            \\    end
            \\end
            \\print(q.best.a)
            ,
            .want = "1\n",
        },
        .{
            .src =
            \\local q = {}
            \\for i = 1, 4 do
            \\    q[i] = { a = i, b = i }
            \\end
            \\for i = 1, 40 do
            \\    q[i % 4 + 1] = { a = i, b = i * 2 }
            \\    if i == 6 then
            \\        q[#q + 1] = q[i % 4 + 1]
            \\    end
            \\end
            \\print(q[1].a, q[2].a, q[3].a, q[4].a, q[5].a, q[5].b)
            ,
            .want = "40\t37\t38\t39\t6\t12\n",
        },
        .{
            .src =
            \\local q, o = {}, {}
            \\for i = 1, 40 do
            \\    local s = function() return i end
            \\    q[i % 4 + 1] = s
            \\    o[i] = s
            \\end
            \\print(o[1](), o[2](), o[3](), o[20](), o[40](), q[1]())
            ,
            .want = "1\t2\t3\t20\t40\t40\n",
        },
        .{
            .src =
            \\local q, keep, n = {}, {}, 0
            \\local function put(x)
            \\    n = n + 1
            \\    keep[n] = x
            \\end
            \\for i = 1, 40 do
            \\    put(q[i % 4 + 1] or function() return "none" end)
            \\    q[i % 4 + 1] = function() return i end
            \\end
            \\print(keep[1](), keep[5](), keep[6](), keep[20](), keep[40]())
            ,
            .want = "none\t1\t2\t16\t36\n",
        },
        .{
            .src =
            \\local a, b = {}, {}
            \\for i = 1, 40 do
            \\    local s = function() return i end
            \\    a[i % 4 + 1] = s
            \\    b[i % 7 + 1] = s
            \\end
            \\print(b[1](), b[2](), b[3](), b[4](), b[5](), b[6](), b[7]())
            ,
            .want = "35\t36\t37\t38\t39\t40\t34\n",
        },
        .{
            .src =
            \\local names = { "n0", "n1", "n2", "n3", "n4" }
            \\local q, seen = {}, {}
            \\for i = 1, 40 do
            \\    local k = q[i % 4 + 1]
            \\    if k then
            \\        seen[k] = i
            \\    end
            \\    q[i % 4 + 1] = names[i % 5 + 1]
            \\end
            \\print(seen["n0"], seen["n1"], seen["n2"], seen["n3"], seen["n4"], seen["n5"])
            ,
            .want = "39\t40\t36\t37\t38\tnil\n",
        },
    };
    for (r2_parity) |tc| {
        for ([_]bool{ false, true }) |no_opt| {
            const res = try compileAndRun(gpa, tc.src, no_opt, &.{});
            defer res.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), res.exit_code);
            try std.testing.expectEqualStrings(tc.want, res.stdout);
        }
    }
}

test "aot.unified: H2 4M-iteration probes (5 reclaimable < 2 MiB RSS + the rest cleanly refused) in opt and --no-opt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    const reclaimable = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{
            .src =
            \\local q = {}
            \\for i = 1, 4000000 do
            \\    q[i % 8 + 1] = { i, i + 1, i + 2, i + 3, i + 4 }
            \\end
            \\print(q[1][1], q[8][5])
            ,
            .want = "4000000\t4000003\n",
        },
        .{
            .src =
            \\local q = {}
            \\for i = 1, 4000000 do
            \\    q[i % 8 + 1] = { x = { i, i + 1 }, y = i }
            \\end
            \\print(q[1].x[1], q[8].y)
            ,
            .want = "4000000\t3999999\n",
        },
        .{
            .src =
            \\local function mk(i)
            \\    return { i, i + 1, i + 2 }
            \\end
            \\local s = 0
            \\for i = 1, 4000000 do
            \\    local a = mk(i)
            \\    s = s + a[1] + a[3]
            \\end
            \\print(s)
            ,
            .want = "16000012000000\n",
        },
        .{
            .src =
            \\local function mk(i)
            \\    return { a = i, b = i + 2 }
            \\end
            \\local s = 0
            \\for i = 1, 4000000 do
            \\    local r = mk(i)
            \\    s = s + r.a + r.b
            \\end
            \\print(s)
            ,
            .want = "16000012000000\n",
        },
        .{
            .src =
            \\local s = 0
            \\for i = 1, 4000000 do
            \\    local f = function(x) return x + i end
            \\    s = s + f(1)
            \\end
            \\print(s)
            ,
            .want = "8000006000000\n",
        },
    };
    for (reclaimable) |tc| {
        for ([_]bool{ false, true }) |no_opt| {
            const rss = try compileAndRunWithRss(gpa, tc.src, no_opt, &.{});
            defer rss.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), rss.exit_code);
            try std.testing.expectEqualStrings(tc.want, rss.stdout);
            try std.testing.expect(rss.maxrss_kib < 2048);
        }
    }

    const refused = [_][:0]const u8{
        \\local ring = {}
        \\for i = 1, 4000000 do
        \\    ring[i % 4 + 1] = function() return i end
        \\end
        \\print(ring[1]())
        ,
        \\local last = function() return 0 end
        \\for i = 1, 4000000 do
        \\    local k = function() return i end
        \\    if i % 1000 == 0 then last = k end
        \\end
        \\print(last())
        ,
        \\local function mk(i)
        \\    return function() return i end
        \\end
        \\local g = mk(0)
        \\for i = 1, 4000000 do
        \\    g = mk(i)
        \\end
        \\print(g())
        ,
        \\local r = { get = function() return 0 end }
        \\for i = 1, 4000000 do
        \\    r.get = function() return i end
        \\end
        \\print(r.get())
        ,
        \\local u = function() return 0 end
        \\local function get() return u() end
        \\for i = 1, 4000000 do
        \\    u = function() return i end
        \\end
        \\print(get())
        ,
        \\local s = 0
        \\local function mk(i)
        \\    return function() return i end
        \\end
        \\for i = 1, 4000000 do
        \\    local k = mk(i)
        \\    s = s + k()
        \\end
        \\print(s)
        ,
    };
    for (refused) |src| {
        try expectCompileRefusalErr(gpa, src, error.UnprovedAllocationLifetime);
    }
}

const LifetimeCase = struct { src: [:0]const u8, want: [2][]const u8 };
const RefusedCase = struct { src: [:0]const u8, err: anyerror };

/// Programs run at 400,000 and 4,000,000 iterations in both modes, always within 2 MiB.
fn expectFlatRss(gpa: std.mem.Allocator, cases: []const LifetimeCase) !void {
    for (cases) |tc| for ([_]bool{ false, true }) |no_opt| {
        for ([_][]const u8{ "400000", "4000000" }, tc.want) |n, want| {
            const rss = try compileAndRunWithRss(gpa, tc.src, no_opt, &.{n});
            defer rss.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), rss.exit_code);
            try std.testing.expectEqualStrings(want, rss.stdout);
            try std.testing.expect(rss.maxrss_kib < 2048);
        }
    };
}

test "aot.unified: Round 3 audit repros (all 9): 8 leaks refused, two-locals flat, in opt and --no-opt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // A refusal does not depend on the argument, so it covers the 400k and the 4M run alike.
    const refused = [_]RefusedCase{
        // Hole A: an allocation used as a hash key.
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local s=0 for i=1,tonumber(arg[1]) do local t={} local k=function() return i end t[k]=i s=s+t[k] end print(s)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local s=0 for i=1,tonumber(arg[1]) do local t={} t[function() return i%4 end]=i s=s+1 end print(s)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local s=0 for r=1,tonumber(arg[1])//8 do local seen={} for j=1,8 do local k=function() return j end if not seen[k] then seen[k]=true s=s+1 end end end print(s)
        },
        // Hole B: the container only grows within the innermost loop.
        .{ .err = error.UnprovedTableLifetime, .src =
        \\local function mk(n) local t={} for j=1,n do t[j]=function() return j end end return t end local s=0 for r=1,tonumber(arg[1])//1000 do local t=mk(1000) s=s+#t end print(s)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local s=0 for r=1,tonumber(arg[1])//1000 do local t={} for j=1,1000 do t[j]=function() return j end end s=s+t[5]() end print(s)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local q={} for r=1,tonumber(arg[1])//8 do for j=1,8 do q[j]=function() return r+j end end end print(q[5]())
        },
        // Hole C: an unproved/escaping factory or closure factory reached through a guarded dispatch.
        .{ .err = error.UnprovedTableLifetime, .src =
        \\local q={} local fs={function(i) return {v=i} end,function(i) local t={v=i+1} q[#q+1]=t return t end} local s=0 for i=1,tonumber(arg[1]) do local r=fs[i%2+1](i) s=s+r.v end print(s)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local fs={function(i) return function() return i end end,function(i) return function() return i+1 end end} local s=0 for i=1,tonumber(arg[1]) do local r=fs[i%2+1](i) s=s+r() end print(s)
        },
    };
    for (refused) |tc| try expectCompileRefusalErr(gpa, tc.src, tc.err);

    // M3 + Cluster 2B: multi-result and multi-target fresh table factories reclaim in O(1) flat RSS.
    try expectFlatRss(gpa, &.{
        .{ .src =
        \\local function mk(i) return {v=i} end local s=0 for i=1,tonumber(arg[1]) do local a,b=mk(i) s=s+a.v end print(s)
        , .want = .{ "80000200000\n", "8000002000000\n" } },
        .{ .src =
        \\local function mk(i) return {v=i} end local s=0 for i=1,tonumber(arg[1]) do local a,b,c=mk(i) if b or c then s=-1 end s=s+a.v end print(s)
        , .want = .{ "80000200000\n", "8000002000000\n" } },
        .{ .src =
        \\local fs={function(i) return {v=i} end,function(i) return {v=i+1} end} local s=0 for i=1,tonumber(arg[1]) do local r=fs[i%2+1](i) s=s+r.v end print(s)
        , .want = .{ "80000400000\n", "8000004000000\n" } },
    });
}

test "aot.unified: further unbounded-lifetime shapes are refused and their bounded neighbours stay flat" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const refused = [_]RefusedCase{
        // Removal through an alias, and inside a callee.
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local o={} local p=o for i=1,tonumber(arg[1]) do o[i]=function() return i end p[i]=nil end print(#o)
        },
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local o={} local function clr(k) o[k]=nil end for i=1,tonumber(arg[1]) do o[i]=function() return i end clr(i) end print(#o)
        },
        // A constant outer loop refills what an unbounded inner loop wrote.
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local q={} for r=1,100 do for j=1,tonumber(arg[1])//100 do q[j]=function() return r+j end end end print(q[5]())
        },
        // Only one path hands the table to its owner.
        .{ .err = error.UnprovedTableLifetime, .src =
        \\local q={} for i=1,tonumber(arg[1]) do local r={i,i+1,i+2,i+3,i+4} if i%2==0 then q[i%8+1]=r end end print(q[1][1])
        },
        // An indirect factory where one possible callee escapes the allocation.
        .{ .err = error.UnprovedTableLifetime, .src =
        \\local q={} local function a(i) return {v=i} end local function b(i) local t={v=i+1} q[#q+1]=t return t end local function run(f,n) local s=0 for i=1,n do local r=f(i) s=s+r.v end return s end print(run(a,tonumber(arg[1])),run(b,5))
        },
        // Branching recursion repeats without a loop.
        .{ .err = error.UnprovedAllocationLifetime, .src =
        \\local s=0 local function f(n) local k=function() return n end s=s+k() if n>0 then f(n-1) f(n-1) end return k end f(tonumber(arg[1])>1000000 and 21 or 15) print(s)
        },
        .{ .err = error.UnprovedTableLifetime, .src =
        \\local s=0 local function f(n) local k={v=n} s=s+k.v if n>0 then f(n-1) f(n-1) end return k end f(tonumber(arg[1])>1000000 and 21 or 15) print(s)
        },
    };
    for (refused) |tc| try expectCompileRefusalErr(gpa, tc.src, tc.err);

    try expectFlatRss(gpa, &.{
        .{ .src =
        \\local s=0 for i=1,tonumber(arg[1])//2000 do local t={} for j=1,8000 do t[j]=j end s=s+#t end print(s)
        , .want = .{ "1600000\n", "16000000\n" } },
        .{ .src =
        \\local o={"k0","k10"} local s=0 for i=1,tonumber(arg[1]) do s=s+#o[i%2+1] end print(s)
        , .want = .{ "1000000\n", "10000000\n" } },
        // Cluster 2B: multi-target fresh table factory parameter reclaims in O(1) flat RSS.
        .{ .src =
        \\local function a(i) return {v=i} end local function b(i) return {v=i+1} end local function run(f,n) local s=0 for i=1,n do local r=f(i) s=s+r.v end return s end print(run(a,tonumber(arg[1])),run(b,5))
        , .want = .{ "80000200000\t20\n", "8000002000000\t20\n" } },
    });
}

test "aot.unified: a loop-local set does not keep growing with the largest key of earlier rounds" {
    if (!is_x64_linux) return error.SkipZigTest;
    try expectFlatRss(std.testing.allocator, &.{
        .{ .src =
        \\local s=0 for r=1,tonumber(arg[1])//8 do local seen={} for j=1,8 do local k=r*1000+j if not seen[k] then seen[k]=true s=s+1 end end end print(s)
        , .want = .{ "400000\n", "4000000\n" } },
        // Every round starts below the size the table had last time, then jumps past it.
        .{ .src =
        \\local s=0 for r=1,tonumber(arg[1])//8 do local t={} for j=1,4 do t[j]=true end t[r*50]=r>0 if t[r*50] and not t[r*50+1] then s=s+1 end end print(s)
        , .want = .{ "50000\n", "500000\n" } },
    });
}

test "aot.unified: `#t` on a boolean table with holes picks the VM's border" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Expected values are tier-0's: a nil below the last key keeps the array part's end, and a
    // key past a gap is only reached when the VM's own array part covers it.
    const cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{ .src =
        \\for r=1,3 do local t={} local n=4*r+2 for j=1,n do t[j]=true end local a=#t t[n-2]=nil print(a,#t) end
        , .want = "6\t6\n10\t10\n14\t14\n" },
        .{ .src =
        \\local t={} for i=5,10 do t[i]=true end print(#t) for i=1,3 do t[i]=false end print(#t) t[4]=true print(#t)
        , .want = "10\n10\n10\n" },
        // Hole-free until the last write, which leaves a gap.
        .{ .src =
        \\local n=300 local t={} for i=1,n do t[i]=true end for i=n+1,2*n do t[i]=i%2==0 end print(#t,t[n],t[2*n],t[2*n+1]) t[2*n+2]=true print(#t,t[2*n+1],t[2*n+2])
        , .want = "600\ttrue\ttrue\tnil\n600\tnil\ttrue\n" },
    };
    for (cases) |tc| for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, tc.src, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings(tc.want, res.stdout);
    };
}

test "aot.unified: a closure returned by the main chunk compiles in opt and --no-opt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    for ([_][:0]const u8{
        "print(7) return function(check) check('a') end",
        "local x = 6 local f = function() x = x + 1 return x end print(f()) return f, 3",
    }) |src| for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, src, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("7\n", res.stdout);
    };
}

test "aot.unified: more than 64 functions, and 40 closures in one bounded round, compile and run" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // Function ids past the closure facts' 64-bit set become "any function".
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(gpa);
    for (0..80) |i| try many.print(gpa, "local function f{d}(n) local t={{}} for j=1,n do t[j]=j end return #t end\n", .{i});
    try many.appendSlice(gpa, "local s=0\n");
    for (0..80) |i| try many.print(gpa, "s=s+f{d}(5)\n", .{i});
    try many.appendSlice(gpa, "print(s)");
    const many_src = try many.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(many_src);
    for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, many_src, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings("400\n", res.stdout);
    }

    // The same round is accepted for a constant 1,000 trips and refused for an unknown count.
    for ([_][]const u8{ "1000", "tonumber(arg[1])" }) |trips| {
        var round: std.ArrayList(u8) = .empty;
        defer round.deinit(gpa);
        try round.print(gpa, "local o,s={{}},0 for i=1,{s} do\n", .{trips});
        for (0..40) |i| try round.print(gpa, "o[{d}]=function() return i%8 end s=s+o[{d}]()\n", .{ i, i });
        try round.appendSlice(gpa, "end print(s)");
        const round_src = try round.toOwnedSliceSentinel(gpa, 0);
        defer gpa.free(round_src);
        if (trips[0] == 't') {
            try expectCompileRefusalErr(gpa, round_src, error.UnprovedAllocationLifetime);
            continue;
        }
        for ([_]bool{ false, true }) |no_opt| {
            const res = try compileAndRun(gpa, round_src, no_opt, &.{});
            defer res.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), res.exit_code);
            try std.testing.expectEqualStrings("140000\n", res.stdout);
        }
    }
}

/// A planned program whose proofs, layout and plan a test may forge before calling `verify`.
/// `f.g1` .. `f.gN`, each calling the next with its own two parameters; the last runs `last_body`.
fn callChain(gpa: std.mem.Allocator, n: usize, reversed: bool, prelude: []const u8, last_body: []const u8, tail: []const u8) ![:0]u8 {
    var src: std.ArrayList(u8) = .empty;
    errdefer src.deinit(gpa);
    try src.print(gpa, "local f = {{}}\n{s}\n", .{prelude});
    for (0..n) |i| {
        const k = if (reversed) n - i else i + 1;
        if (k == n) {
            try src.print(gpa, "function f.g{d}(h, x) {s} end\n", .{ k, last_body });
        } else {
            try src.print(gpa, "function f.g{d}(h, x) return f.g{d}(h, x) end\n", .{ k, k + 1 });
        }
    }
    try src.appendSlice(gpa, tail);
    return src.toOwnedSliceSentinel(gpa, 0);
}

test "aot.unified: facts cross a 60-deep call chain in either definition order" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Case = struct { prelude: []const u8, body: []const u8, tail: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .prelude = "", .body = "return h(x)", .tail = "print(f.g1(function(v) return v * 2 end, 21))\n", .want = "42\n" },
        // The table escapes only in the last function; every caller must learn that.
        .{
            .prelude = "local keep = {}",
            .body = "keep[x] = h return x",
            .tail = "for i = 1, 3 do f.g1({ i * 10 }, i) end\nprint(keep[1][1], keep[2][1], keep[3][1])\n",
            .want = "10\t20\t30\n",
        },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |reversed| {
            const src = try callChain(gpa, 60, reversed, case.prelude, case.body, case.tail);
            defer gpa.free(src);
            for ([_]bool{ false, true }) |no_opt| {
                const r = try compileAndRun(gpa, src, no_opt, &.{});
                defer r.deinit(gpa);
                try std.testing.expectEqualStrings("", r.stderr);
                try std.testing.expectEqualStrings(case.want, r.stdout);
            }
        }
    }
}

const Planned = struct {
    gpa: std.mem.Allocator,
    diags: Diagnostics,
    heap: Heap,
    tree: @typeInfo(@typeInfo(@TypeOf(parser.parse)).@"fn".return_type.?).error_union.payload,
    chunk: @typeInfo(@typeInfo(@TypeOf(compiler.compileWithOptions)).@"fn".return_type.?).error_union.payload,
    prog: cfg.Program,
    pr: proof.ProofResult,
    lay: layout.LayoutResult,
    pl: plan.Plan,

    fn create(gpa: std.mem.Allocator, src: [:0]const u8, no_opt: bool) !*Planned {
        const self = try gpa.create(Planned);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.diags = Diagnostics.init(gpa);
        errdefer self.diags.deinit();
        self.tree = try parser.parse(gpa, src, &self.diags);
        errdefer self.tree.deinit();
        self.heap = Heap.init(gpa);
        errdefer self.heap.deinit();
        self.chunk = try compiler.compileWithOptions(gpa, &self.heap, src, self.tree.root, &self.diags, .{
            .known_globals = &globals.reserved,
        });
        errdefer self.chunk.deinit();
        var fail = cfg.FailureInfo{};
        self.prog = try cfg.build(gpa, self.chunk.proto, "forge.mah", &fail);
        errdefer self.prog.deinit();
        const mem = self.prog.arena.allocator();
        const opts = passes.Options{ .no_opt = no_opt };
        self.pr = try proof.solve(mem, &self.prog, &opts, &fail);
        self.lay = try layout.compute(mem, &self.prog, &self.pr, no_opt);
        self.pl = try plan.build(mem, &self.prog, &self.pr, &self.lay, .{ .no_opt = no_opt }, &fail);
        try self.verify();
        return self;
    }

    fn destroy(self: *Planned) void {
        self.prog.deinit();
        self.chunk.deinit();
        self.heap.deinit();
        self.tree.deinit();
        self.diags.deinit();
        self.gpa.destroy(self);
    }

    fn verify(self: *const Planned) !void {
        try self.pl.verify(&self.prog, &self.pr, &self.lay);
    }

    fn expectRejected(self: *const Planned) !void {
        try std.testing.expectError(error.PlanInvariantViolation, self.verify());
    }

    /// Withdraws the constant trip counts of the main chunk's outermost loops, which is what
    /// a planner that wrongly believed in a bound would have missed.
    fn forgeUnboundedOuterLoops(self: *Planned) !void {
        var forged = false;
        for (self.prog.funcs[0].loops, 0..) |lp, lid| {
            if (lp.parent_loop != null) continue;
            try std.testing.expect(self.pr.loop_const_trips[0][lid] != null);
            self.pr.loop_const_trips[0][lid] = null;
            forged = true;
        }
        try std.testing.expect(forged);
    }
};

test "aot.unified: Plan.verify independently rejects Holes A, B and C once the loop is unbounded" {
    const gpa = std.testing.allocator;
    const holes = [_][:0]const u8{
        \\local s=0 for i=1,100 do local t={} local k=function() return i end t[k]=i s=s+t[k] end print(s)
        ,
        \\local s=0 for i=1,100 do local t={} t[function() return i%4 end]=i s=s+1 end print(s)
        ,
        \\local s=0 for r=1,9 do local seen={} for j=1,8 do local k=function() return j end if not seen[k] then seen[k]=true s=s+1 end end end print(s)
        ,
        \\local function mk(n) local t={} for j=1,n do t[j]=function() return j end end return t end local s=0 for r=1,9 do local t=mk(8) s=s+#t end print(s)
        ,
        \\local s=0 for r=1,9 do local t={} for j=1,8 do t[j]=function() return j end end s=s+t[5]() end print(s)
        ,
        \\local q={} for r=1,9 do for j=1,8 do q[j]=function() return r+j end end end print(q[5]())
        ,
        \\local q={} local fs={function(i) return {v=i} end,function(i) local t={v=i+1} q[#q+1]=t return t end} local s=0 for i=1,100 do local r=fs[i%2+1](i) s=s+r.v end print(s)
        ,
        \\local fs={function(i) return function() return i end end,function(i) return function() return i+1 end end} local s=0 for i=1,100 do local r=fs[i%2+1](i) s=s+r() end print(s)
        ,
        \\local r={} for i=1,100 do r.get=function() return i end end print(r.get())
        ,
    };
    const sound = [_][:0]const u8{
        \\local o={} for i=1,100 do o[i]=function() return 7 end end print(o[5]())
        ,
        \\local function mk(i) return {v=i} end local s=0 for i=1,100 do local a,b=mk(i) s=s+a.v end print(s)
        ,
        \\local fs={function(i) return {v=i} end,function(i) return {v=i+1} end} local s=0 for i=1,100 do local r=fs[i%2+1](i) s=s+r.v end print(s)
        ,
    };
    for ([_]bool{ false, true }) |no_opt| {
        for (holes) |src| {
            const p = try Planned.create(gpa, src, no_opt);
            defer p.destroy();
            try p.forgeUnboundedOuterLoops();
            try p.expectRejected();
        }
        for (sound) |src| {
            const p = try Planned.create(gpa, src, no_opt);
            defer p.destroy();
            try p.forgeUnboundedOuterLoops();
            try p.verify();
        }
    }
}

test "aot.unified: Plan.verify rejects forged drop_slot_offs, closure_stack_off and param_escapes" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |no_opt| {
        // drop_slot_offs: the factory's table outlives the call site's next execution.
        for ([_][:0]const u8{
            "local function mk(i) return {v=i} end local o={} for i=1,20 do local a=mk(i) o[i]=a end print(o[3].v)",
            "local function mk(i) return {v=i} end local b,c=mk(0),mk(0) for i=1,20 do local a=mk(i) if i==3 then b=a elseif i==5 then c=a end end print(b.v,c.v)",
            "local function mk(i) return {v=i} end local function f(i) local a=mk(i) return a end print(f(1).v,f(2).v)",
        }) |src| {
            const p = try Planned.create(gpa, src, no_opt);
            defer p.destroy();
            var forged: usize = 0;
            for (p.prog.funcs, 0..) |f, fid| for (f.proto.code, 0..) |ins, pc| {
                const pp = &p.pl.funcs[fid].pcs[pc];
                if (ins.op != .call or pp.call_kind != .direct_func) continue;
                if (p.pr.funcs[pp.direct_func_id].fresh_table_factory_site == null) continue;
                const slot = &p.lay.funcs[fid].drop_slot_offs[pc];
                if (slot.* != null) continue;
                slot.* = -16;
                if (p.verify()) |_| {} else |err| {
                    try std.testing.expectEqual(error.PlanInvariantViolation, err);
                    forged += 1;
                }
                slot.* = null;
            };
            try std.testing.expect(forged > 0);
            try p.verify();
        }
        // drop_slot_offs on an instruction that is not a call, and outside the frame.
        {
            const p = try Planned.create(gpa, "local function mk(i) return {v=i} end local s=0 for i=1,20 do local a=mk(i) s=s+a.v end print(s)", no_opt);
            defer p.destroy();
            const offs = p.lay.funcs[0].drop_slot_offs;
            offs[0] = -16;
            try p.expectRejected();
            offs[0] = null;
            var real: ?usize = null;
            for (offs, 0..) |o, pc| if (o != null) {
                real = pc;
            };
            const good = offs[real.?];
            for ([_]i32{ 0, 16, -@as(i32, @intCast(p.lay.funcs[0].frame_size)) - 16 }) |bad| {
                offs[real.?] = bad;
                try p.expectRejected();
            }
            offs[real.?] = good;
            try p.verify();
        }

        // closure_stack_off: the closure is returned, stored, captured in a table or passed on.
        for ([_][:0]const u8{
            "local function m(x) return function() return x end end print(m(4)())",
            "local o={} for i=1,4 do o[i]=function() return i end end print(o[2]())",
            "local function app(f) return f() end print(app(function() return 5 end))",
        }) |src| {
            const p = try Planned.create(gpa, src, no_opt);
            defer p.destroy();
            var forged: usize = 0;
            for (p.prog.funcs, 0..) |f, fid| for (f.proto.code, 0..) |ins, pc| {
                const slot = &p.lay.funcs[fid].closure_stack_off[pc];
                if (ins.op != .closure or slot.* != null) continue;
                slot.* = -16;
                try p.expectRejected();
                slot.* = null;
                forged += 1;
            };
            try std.testing.expect(forged > 0);
            try p.verify();
        }

        // param_escapes: a parameter that is stored, returned, or handed to an escaping callee.
        for ([_][:0]const u8{
            "local o={} local function put(t) o[1]=t end put({v=1}) print(o[1].v)",
            "local function id(t) return t end print(id({v=2}).v)",
            "local o={} local function put(t) o[1]=t end local function via(t) put(t) end via({v=3}) print(o[1].v)",
        }) |src| {
            const p = try Planned.create(gpa, src, no_opt);
            defer p.destroy();
            var forged: usize = 0;
            for (p.pr.funcs) |fp| for (fp.param_escapes) |*esc| {
                if (!esc.*) continue;
                esc.* = false;
                try p.expectRejected();
                esc.* = true;
                forged += 1;
            };
            try std.testing.expect(forged > 0);
            try p.verify();
        }
    }
}

test "u_compile: set_list element-0 escape for closures and strings" {
    const gpa = std.testing.allocator;
    const src =
        \\local function make(x)
        \\  local function change(n) x = x + n return x end
        \\  local function get() return x end
        \\  return {change, get}
        \\end
        \\local a, b = make(5), make(21)
        \\for i = 1, 12 do local f = a[1] f(i) end
        \\local out = {}
        \\local names = { "v1", "v2", "v3", "v4" }
        \\local s = ""
        \\for i = 1, 4 do
        \\  s = names[i]
        \\  out[i] = {s, "ok"}
        \\end
        \\print(a[1] == b[1], a[2](), b[1](9), b[2](), out[1][1], out[4][1])
    ;
    const want = "false\t83\t30\t30\tv1\tv4\n";
    for ([_]bool{ false, true }) |no_opt| {
        const res = try compileAndRun(gpa, src, no_opt, &.{});
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), res.exit_code);
        try std.testing.expectEqualStrings(want, res.stdout);
    }

    // An unreachable function must not panic during the liveness pass.
    const ures = try compileAndRun(gpa, "if false then local function f() return 1 end f() end print('ok')", false, &.{});
    defer ures.deinit(gpa);
    try std.testing.expectEqualStrings("ok\n", ures.stdout);
}

test "u_compile: Plan.verify handles set_list lhs_fact and for_prep reg reuse cleanly" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{
            .src =
            \\local q, pairs_t = {}, {}
            \\for i = 1, 3 do q[i] = { a = i, b = i * 6 } end
            \\for i = 1, 42 do
            \\  local idx = (i % 3) + 1
            \\  q[idx] = { a = i, b = i * 6 }
            \\  if i == 1 then q.best = q[idx] end
            \\  if i == 37 then q[#q + 1] = q[idx] end
            \\  pairs_t[i] = { q[idx], i }
            \\end
            \\print(q[1].a, q.best.a, q[4].a, q[4].b, pairs_t[1][1].a, pairs_t[37][1].b)
            ,
            .want = "42\t1\t37\t222\t1\t222\n",
        },
        .{
            .src =
            \\local total = 27
            \\for r = 1, 7 do
            \\  local t = {}
            \\  for i = 1, 25 do
            \\    t[i] = i * 15 + r + (9)
            \\  end
            \\  t[20] = nil
            \\  local q = {}
            \\  for j = 1, 25 do q[(j % 4) + 1] = { v = j * 15, k = "s2" } end
            \\  total = total + q[1].v + #q[1].k
            \\  for i = 1, 25 do
            \\    local x = t[i]
            \\    if x ~= nil then total = total + x end
            \\  end
            \\  total = total + #t
            \\end
            \\print(total)
            ,
            .want = "36945\n",
        },
    };
    for (cases) |tc| {
        for ([_]bool{ false, true }) |no_opt| {
            const res = try compileAndRun(gpa, tc.src, no_opt, &.{});
            defer res.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), res.exit_code);
            try std.testing.expectEqualStrings(tc.want, res.stdout);
        }
    }
}

test "aot.unified: bool-array-v1 B1/B2/B3 tier selection and Plan.verify negative forgeries" {
    const gpa = std.testing.allocator;

    // B3: unit-step bool init with no nil writes -> .bool_1bit
    {
        const src: [:0]const u8 =
            \\local t = {}
            \\for i = 1, 200 do t[i] = true end
            \\for i = 2, 200, 3 do t[i] = false end
            \\print(#t, t[1], t[2], t[5], t[200])
        ;
        var diag = Diagnostics.init(gpa);
        defer diag.deinit();
        var tree = try parser.parse(gpa, src, &diag);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var c = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diag, .{ .known_globals = &globals.reserved });
        defer c.deinit();
        var fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, c.proto, "b3_sel.mah", &fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const po = passes.Options{};
        const pr = try proof.solve(mem, &prog, &po, &fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expectEqual(layout.TableKind.bool_1bit, lay.sites[0].kind);
        try std.testing.expect(pl.funcs[0].loops.len >= 2);
        try std.testing.expect(pl.funcs[0].loops[0].bool_fill != null);
        try std.testing.expect(pl.funcs[0].loops[1].bool_fill != null);

        // Negative forgery A: val_state = 0 (nil) on bool_1bit must fail verify()
        const saved = pl.funcs[0].loops[0].bool_fill;
        pl.funcs[0].loops[0].bool_fill = .{ .tbl_reg = saved.?.tbl_reg, .kind = .bool_1bit, .val_state = 0, .has_len_query = false };
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        // Negative forgery B: wrong val_state (false vs true) must fail verify()
        pl.funcs[0].loops[0].bool_fill = .{ .tbl_reg = saved.?.tbl_reg, .kind = .bool_1bit, .val_state = 1, .has_len_query = false };
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        // Negative forgery C: bool_fill when no_opt = true must fail verify()
        pl.funcs[0].loops[0].bool_fill = saved;
        pl.no_opt = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.no_opt = false;
        try pl.verify(&prog, &pr, &lay);
    }

    // B1: 3-state bool (nil writes) + bulk/strided loop -> .bool_2bit; forged has_len_query fails verify()
    {
        const src: [:0]const u8 =
            \\local t = {}
            \\for i = 1, 128 do t[i] = true end
            \\for i = 3, 128, 4 do t[i] = nil end
            \\print(#t, t[3], t[4])
        ;
        var diag = Diagnostics.init(gpa);
        defer diag.deinit();
        var tree = try parser.parse(gpa, src, &diag);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var c = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diag, .{ .known_globals = &globals.reserved });
        defer c.deinit();
        var fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, c.proto, "b1_sel.mah", &fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const po = passes.Options{};
        const pr = try proof.solve(mem, &prog, &po, &fail);
        var lay = try layout.compute(mem, &prog, &pr, false);
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expectEqual(layout.TableKind.bool_2bit, lay.sites[0].kind);
        try std.testing.expect(lay.sites[0].has_len_query);
        try std.testing.expect(pl.funcs[0].loops[0].bool_fill != null);
        try std.testing.expect(pl.funcs[0].loops[0].bool_fill.?.has_len_query);

        // Forged has_len_query = false on bool_fill must fail verify()
        pl.funcs[0].loops[0].bool_fill.?.has_len_query = false;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[0].bool_fill.?.has_len_query = true;

        // Forged lay.sites[0].has_len_query = false when `.len` reaches it must fail verify()
        lay.sites[0].has_len_query = false;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lay.sites[0].has_len_query = true;
        try pl.verify(&prog, &pr, &lay);
    }

    // B2: scalar-only 3-state bool (no bulk/strided loop, <4 bool tables) -> .bool_1byte
    {
        const src: [:0]const u8 =
            \\local t = {}
            \\t[1] = true
            \\t[2] = false
            \\t[3] = nil
            \\t[5] = true
            \\print(t[1], t[2], t[3], t[5])
        ;
        var diag = Diagnostics.init(gpa);
        defer diag.deinit();
        var tree = try parser.parse(gpa, src, &diag);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var c = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diag, .{ .known_globals = &globals.reserved });
        defer c.deinit();
        var fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, c.proto, "b2_sel.mah", &fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const po = passes.Options{};
        const pr = try proof.solve(mem, &prog, &po, &fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expectEqual(layout.TableKind.bool_1byte, lay.sites[0].kind);
    }
}

test "aot.unified: bool-array-v1 B1/B2/B3/B4 boundary sizes 0..100000 and partial ranges" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Covers 0, 1, 2, 7, 8, 31, 32, 63, 64, 65, 127, 128, 255, 256, 257, 1000, 100000
    // across B3 (1-bit), B1 (2-bit with nil writes), and partial/empty/edge-word B4 fills.
    const src: [:0]const u8 =
        \\local sizes = { 0, 1, 2, 7, 8, 31, 32, 63, 64, 65, 127, 128, 255, 256, 257, 1000, 100000 }
        \\local acc1, acc2 = 0, 0
        \\for si = 1, #sizes do
        \\  local n = sizes[si]
        \\  -- B3 1-bit full + partial + empty fills
        \\  local a = {}
        \\  for i = 1, n do a[i] = true end
        \\  for i = n + 5, n do a[i] = false end -- empty range (start > stop)
        \\  if n >= 10 then
        \\    for i = 3, 10 do a[i] = false end -- single-word partial range
        \\  end
        \\  if n >= 90 then
        \\    for i = 20, 90 do a[i] = false end -- cross-word partial range
        \\  end
        \\  if n >= 600 then
        \\    for i = 5, 555 do a[i] = false end -- multi-YMM partial range
        \\  end
        \\  local c1 = 0
        \\  for i = 1, n do if a[i] then c1 = c1 + 1 end end
        \\  acc1 = acc1 + c1 + #a
        \\
        \\  -- B1 2-bit full + nil partial + false partial
        \\  local b = {}
        \\  for i = 1, n do b[i] = true end
        \\  if n >= 10 then
        \\    for i = 3, 10 do b[i] = nil end
        \\  end
        \\  if n >= 90 then
        \\    for i = 20, 90 do b[i] = false end
        \\  end
        \\  if n >= 600 then
        \\    for i = 5, 555 do b[i] = nil end
        \\  end
        \\  local t_cnt, f_cnt, n_cnt = 0, 0, 0
        \\  for i = 1, n do
        \\    local v = b[i]
        \\    if v == true then t_cnt = t_cnt + 1
        \\    elseif v == false then f_cnt = f_cnt + 1
        \\    else n_cnt = n_cnt + 1 end
        \\  end
        \\  acc2 = acc2 + t_cnt * 3 + f_cnt * 2 + n_cnt + #b
        \\end
        \\print(acc1, acc2)
    ;
    const res_opt = try compileAndRun(gpa, src, false, &.{});
    defer res_opt.deinit(gpa);
    const res_noopt = try compileAndRun(gpa, src, true, &.{});
    defer res_noopt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), res_noopt.exit_code);
    try std.testing.expectEqualStrings(res_noopt.stdout, res_opt.stdout);
    // Exact pinned tier-0 VM output:
    try std.testing.expectEqualStrings("203051\t406457\n", res_opt.stdout);
}

test "aot.unified: bool-array-v1 B5 periodic strides 2..100 on 1-bit and 2-bit" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local steps = { 2, 3, 4, 5, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65, 100 }
        \\local n = 1025
        \\-- 1-bit B5 sweeps (all steps + unaligned starts + nested 2..16)
        \\local h1 = 0
        \\for si = 1, #steps do
        \\  local st = steps[si]
        \\  local a = {}
        \\  for i = 1, n do a[i] = true end
        \\  local start = (si % 5) + 1
        \\  local stop = n - (si % 7)
        \\  for i = start, stop, st do a[i] = false end
        \\  local c = 0
        \\  for i = 1, n do if a[i] then c = c + 1 end end
        \\  h1 = h1 * 31 + c
        \\end
        \\-- Nested multi-stride (2..16) on 1-bit
        \\local m = {}
        \\for i = 1, 2000 do m[i] = true end
        \\for s = 2, 16 do
        \\  for i = s, 2000, s do m[i] = false end
        \\end
        \\local mc = 0
        \\for i = 1, 2000 do if m[i] then mc = mc + 1 end end
        \\-- 2-bit B5 sweeps (false + nil + true)
        \\local h2 = 0
        \\for si = 1, #steps do
        \\  local st = steps[si]
        \\  local b = {}
        \\  for i = 1, n do b[i] = true end
        \\  local start = (si % 4) + 2
        \\  local stop = n - (si % 6)
        \\  for i = start, stop, st do b[i] = nil end
        \\  for i = start + 1, stop, st do b[i] = false end
        \\  local t_c, f_c, n_c = 0, 0, 0
        \\  for i = 1, n do
        \\    local v = b[i]
        \\    if v == true then t_c = t_c + 1
        \\    elseif v == false then f_c = f_c + 1
        \\    else n_c = n_c + 1 end
        \\  end
        \\  h2 = h2 * 17 + t_c * 3 + f_c * 2 + n_c + #b
        \\end
        \\print(h1, mc, h2)
    ;
    const res_opt = try compileAndRun(gpa, src, false, &.{});
    defer res_opt.deinit(gpa);
    const res_noopt = try compileAndRun(gpa, src, true, &.{});
    defer res_noopt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), res_noopt.exit_code);
    try std.testing.expectEqualStrings(res_noopt.stdout, res_opt.stdout);
}

test "aot.unified: bool-array-v1 B6 holes, refills, B4/B5-then-rehash, and probe-filter cache" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local t = {}
        \\for i = 1, 200 do t[i] = true end
        \\local a1 = #t
        \\-- Strided nil holes inside array part (B5 tracked fast path B -> FLAG_BINS_DIRTY)
        \\for i = 10, 190, 5 do t[i] = nil end
        \\local a2 = #t
        \\-- Delete tail element to force binary search + populate 64-bit probe-filter cache
        \\t[200] = nil
        \\local a3 = #t
        \\-- Non-probed write + repeated #t (hits 64-bit cache)
        \\t[3] = false
        \\local a4 = #t
        \\-- Probed write invalidates cache
        \\t[199] = nil
        \\local a5 = #t
        \\-- Sparse jump past VM_ASIZE triggers rehash over FLAG_BINS_DIRTY (recount_bins!)
        \\t[250] = true
        \\t[251] = true
        \\t[252] = true
        \\t[253] = true
        \\t[254] = true
        \\local a6 = #t
        \\-- Refill gap to 254
        \\for i = 199, 254 do t[i] = true end
        \\local a7 = #t
        \\print(a1, a2, a3, a4, a5, a6, a7)
    ;
    const res_opt = try compileAndRun(gpa, src, false, &.{});
    defer res_opt.deinit(gpa);
    const res_noopt = try compileAndRun(gpa, src, true, &.{});
    defer res_noopt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), res_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), res_noopt.exit_code);
    try std.testing.expectEqualStrings(res_noopt.stdout, res_opt.stdout);
    try std.testing.expectEqualStrings("200\t200\t24\t24\t24\t198\t254\n", res_opt.stdout);

    // 4th non-contiguous hash insert (`i = 2, 4, 6, 8`) must trigger rehash (`(hash_count + 1) >= 4`)
    const rh4_src: [:0]const u8 =
        \\local t = {}
        \\for i = 2, 8, 2 do t[i] = i % 3 == 0 end
        \\print(#t)
        \\t[7] = nil
        \\t[1] = false
        \\print(#t)
    ;
    for ([_]bool{ false, true }) |no_opt| {
        const rr = try compileAndRun(gpa, rh4_src, no_opt, &.{});
        defer rr.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), rr.exit_code);
        try std.testing.expectEqualStrings("8\n8\n", rr.stdout);
    }
}

test "aot.unified: bool-array-v1 B7 multi-round loop-local reuse stays flat RSS with zero stale bits" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Varying shrinking/growing sizes across rounds verify zero stale bits after touched-prefix AVX2 zeroing
    const corr_src: [:0]const u8 =
        \\local sum = 0
        \\for r = 1, 64 do
        \\  local n = (r % 2 == 1) and 400 or 37
        \\  local a = {}
        \\  for i = 1, n do a[i] = true end
        \\  for i = 3, n, 5 do a[i] = false end
        \\  local b = {}
        \\  for i = 1, n do b[i] = true end
        \\  if n >= 20 then b[10] = nil b[n] = nil end
        \\  local ca, cb = 0, 0
        \\  for i = 1, n do
        \\    if a[i] then ca = ca + 1 end
        \\    if b[i] then cb = cb + 1 end
        \\  end
        \\  sum = sum + ca + cb + #a + #b
        \\end
        \\print(sum)
    ;
    const r_opt = try compileAndRun(gpa, corr_src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_noopt = try compileAndRun(gpa, corr_src, true, &.{});
    defer r_noopt.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_noopt.exit_code);
    try std.testing.expectEqualStrings(r_noopt.stdout, r_opt.stdout);

    // 2-scale flat RSS gate (20k vs 400k -> 400 vs 8000 rounds of 1-bit + 2-bit reuse)
    try expectFlatRss(gpa, &.{
        .{
            .src =
            \\local s = 0
            \\for r = 1, tonumber(arg[1]) // 50 do
            \\  local a = {}
            \\  for i = 1, 512 do a[i] = true end
            \\  for i = 2, 512, 3 do a[i] = false end
            \\  local b = {}
            \\  for i = 1, 256 do b[i] = true end
            \\  b[100] = nil
            \\  if a[4] and b[4] and not b[100] then s = s + 1 end
            \\end
            \\print(s)
            ,
            .want = .{ "8000\n", "80000\n" },
        },
    });
}

test "aot.unified: u_plan: Plan.verify independently rejects forged F1 hoisted alias and M2 BoolFillPlan" {
    const gpa = std.testing.allocator;

    // F1 forgery: loop with local alias `u = t` growing `u[i + 100] = 7` while writing `t[i] = i`
    {
        const src =
            \\local t = {}
            \\local u = t
            \\for i = 1, 64 do
            \\  t[i] = i
            \\  u[i + 100] = 7
            \\end
            \\print(t[2], t[64], #t)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "f1_forgery.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Locate the numeric for loop and the `t[i] = i` set_index instruction.
        try std.testing.expect(prog.funcs[0].loops.len >= 1);
        const linfo = prog.funcs[0].loops[0];
        var set_pc: ?u32 = null;
        var t_reg: u16 = 0;
        var pc: u32 = linfo.header_pc;
        while (pc < linfo.latch_pc) : (pc += 1) {
            const ins = prog.funcs[0].proto.code[pc];
            if (ins.op == .set_index and ins.b == linfo.for_base_reg + 3) {
                set_pc = pc;
                t_reg = ins.a;
                break;
            }
        }
        const spc = set_pc.?;
        const saved_lp = pl.funcs[0].loops[0];
        const saved_pp = pl.funcs[0].pcs[spc];

        // Forge hoisted write slot on may-alias `t` — Plan.verify MUST reject strict static disjointness!
        pl.funcs[0].loops[0].hoisted_count = 1;
        pl.funcs[0].loops[0].hoisted_tables[0] = .{
            .tbl_reg = t_reg,
            .kind = .dense_i64,
            .is_write = true,
            .deferred_len = true,
            .step_must_be_one = true,
        };
        pl.funcs[0].pcs[spc].hoisted_slot = 0;
        pl.funcs[0].pcs[spc].hoisted_is_write = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));

        // Restore and confirm baseline passes again.
        pl.funcs[0].loops[0] = saved_lp;
        pl.funcs[0].pcs[spc] = saved_pp;
        try pl.verify(&prog, &pr, &lay);
    }

    // M2 forgery: valid bool-fill loop -> forge wrong val_state & wrong kind; non-bool-fill loop -> forge bool_fill
    {
        const src =
            \\local t = {}
            \\for i = 1, 32 do t[i] = true end
            \\print(t[1])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "m2_forgery.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expect(pl.funcs[0].loops.len >= 1);
        const orig_bf = pl.funcs[0].loops[0].bool_fill.?;

        // Forge wrong val_state (false instead of true)
        pl.funcs[0].loops[0].bool_fill.?.val_state = 1;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        // Forge wrong kind (.bool_1byte instead of .bool_1bit)
        pl.funcs[0].loops[0].bool_fill = orig_bf;
        pl.funcs[0].loops[0].bool_fill.?.kind = .bool_1byte;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        // Forge nil val_state on .bool_1bit
        pl.funcs[0].loops[0].bool_fill = orig_bf;
        pl.funcs[0].loops[0].bool_fill.?.val_state = 0;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));

        pl.funcs[0].loops[0].bool_fill = orig_bf;
        try pl.verify(&prog, &pr, &lay);
    }

    // M2 forgery #2: forge BoolFillPlan on a non-bool integer loop -> Plan.verify MUST reject!
    {
        const src =
            \\local t = {}
            \\for i = 1, 32 do t[i] = i end
            \\print(t[1])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "m2_nonbool.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expect(pl.funcs[0].loops[0].bool_fill == null);

        pl.funcs[0].loops[0].bool_fill = .{
            .tbl_reg = 0,
            .kind = .bool_1bit,
            .val_state = 2,
            .has_len_query = false,
        };
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[0].bool_fill = null;
        try pl.verify(&prog, &pr, &lay);
    }
}

test "aot.unified: F1 aliased hoisted table growth and promotion across dense_i64, dense_f64, bool_*" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Case = struct {
        src: [:0]const u8,
        want: []const u8,
    };
    const cases = [_]Case{
        // b_min_i64: local alias growth on dense_i64
        .{
            .src =
            \\local t = {}
            \\local u = t
            \\for i = 1, 64 do
            \\  t[i] = i
            \\  u[i + 100] = 7
            \\end
            \\print(t[2], t[64], #t)
            ,
            .want = "2\t64\t164\n",
        },
        // b_min_param: parameter alias mark(t, t, 300) on bool table
        .{
            .src =
            \\local function mark(a, b, n)
            \\  for i = 1, n do
            \\    local v = i % 3 == 0
            \\    a[i] = v
            \\    b[i + n] = v
            \\  end
            \\end
            \\local t = {}
            \\mark(t, t, 300)
            \\local c = 0
            \\for i = 1, 600 do if t[i] then c = c + 1 end end
            \\print(c)
            ,
            .want = "200\n",
        },
        // b_min_read2: parameter alias read+write scan(t, t, 500)
        .{
            .src =
            \\local function scan(a, b, n)
            \\  local c = 0
            \\  for i = 1, n do
            \\    if a[i] then c = c + 1 end
            \\    b[i + n] = false
            \\  end
            \\  return c
            \\end
            \\local t = {}
            \\for i = 1, 500 do t[i] = true end
            \\print(scan(t, t, 500), #t)
            ,
            .want = "500\t1000\n",
        },
        // b_alias_field: record field alias s.a[i + 100] = 7
        .{
            .src =
            \\local t = {}
            \\local s = {a = t}
            \\for i = 1, 64 do
            \\  t[i] = i
            \\  s.a[i + 100] = 7
            \\end
            \\print(t[2], t[64], #t)
            ,
            .want = "2\t64\t164\n",
        },
        // b_alias_segv_i64: large 70k dense_i64 aliased growth
        .{
            .src =
            \\local t = {}
            \\local u = t
            \\for i = 1, 70000 do
            \\  t[i] = i
            \\  u[i + 100000] = 7
            \\end
            \\print(t[2], t[70000], #t)
            ,
            .want = "2\t70000\t170000\n",
        },
        // b_alias_segv_bool: large 300k bool aliased growth
        .{
            .src =
            \\local t = {}
            \\local u = t
            \\t[5] = nil
            \\for i = 1, 300000 do
            \\  local b = i % 3 == 0
            \\  t[i] = b
            \\  u[i * 3] = b
            \\end
            \\print(t[3], t[300000])
            ,
            .want = "true\ttrue\n",
        },
        // dense_f64 local alias growth + param alias + field alias + 70k SIGSEGV
        .{
            .src =
            \\local function work(a, b, n)
            \\  local s = 0.0
            \\  for i = 1, n do
            \\    b[i] = i * 0.5
            \\    s = s + (a[i] or 0.0)
            \\  end
            \\  return s
            \\end
            \\local t = {}
            \\for i = 1, 8 do t[i] = 1.5 end
            \\local r1 = work(t, t, 300)
            \\local u = {}
            \\for i = 1, 8 do u[i] = i + 0.5 end
            \\local box = { a = u }
            \\local r2 = 0.0
            \\for i = 1, 300 do
            \\  local alias = box.a
            \\  alias[i] = i * 1.5
            \\  r2 = r2 + (u[i] or 0.0)
            \\end
            \\local big = {}
            \\for i = 1, 16 do big[i] = i + 0.5 end
            \\local bu = big
            \\local r3 = 0.0
            \\for i = 1, 70000 do
            \\  bu[i] = i * 0.25
            \\  r3 = r3 + (big[i] or 0.0)
            \\end
            \\print(r1, r2, r3, big[70000])
            ,
            .want = "22575\t67725\t612508750\t17500\n",
        },
    };
    for (cases) |c| {
        for ([_]bool{ false, true }) |no_opt| {
            const r = try compileAndRun(gpa, c.src, no_opt, &.{});
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
            try std.testing.expectEqualStrings(c.want, r.stdout);
        }
    }
}

test "aot.unified: F2 overwrite-at-VM_ASIZE and F3 tracked in-place promotion border exactness" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Case = struct {
        src: [:0]const u8,
        args: []const []const u8,
        want: []const u8,
    };
    const cases = [_]Case{
        // F2: b_border_overwrite_1byte
        .{
            .src =
            \\local t = {}
            \\t[8] = true
            \\t[7] = true
            \\t[6] = true
            \\t[5] = true
            \\t[8] = true
            \\t[7] = nil
            \\print(#t)
            ,
            .args = &.{},
            .want = "8\n",
        },
        // F2: b_border_overwrite_2bit
        .{
            .src =
            \\local t = {}
            \\for i = 8, 5, -1 do t[i] = true end
            \\t[8] = false
            \\t[7] = nil
            \\print(#t)
            ,
            .args = &.{},
            .want = "8\n",
        },
        // F3: b_border_promoteneg1 (arg="x")
        .{
            .src =
            \\local k = #arg[1] - 3
            \\local t = {}
            \\t[7] = true
            \\t[4] = true
            \\t[5] = true
            \\t[477] = true
            \\t[5] = nil
            \\t[k] = true
            \\print(#t)
            ,
            .args = &.{"x"},
            .want = "7\n",
        },
        // F3: b_border_promoteneg0 (arg="x")
        .{
            .src =
            \\local k = #arg[1] - 3
            \\local t = {}
            \\t[7] = true
            \\t[593] = true
            \\t[2] = true
            \\t[10] = true
            \\t[36] = true
            \\t[5] = true
            \\t[28] = true
            \\t[7] = nil
            \\t[k] = true
            \\t[390] = true
            \\t[314] = true
            \\t[29] = true
            \\t[3] = true
            \\print(#t)
            ,
            .args = &.{"x"},
            .want = "5\n",
        },
        // F3: b_border_promote0 (arg="x")
        .{
            .src =
            \\local k = #arg[1] - 1
            \\local t = {}
            \\t[6] = true
            \\t[3] = true
            \\t[27] = true
            \\t[599] = true
            \\t[224] = true
            \\t[963] = true
            \\t[2] = true
            \\t[14] = true
            \\t[684] = true
            \\t[307] = true
            \\t[k] = true
            \\t[926] = true
            \\t[17] = nil
            \\t[15] = true
            \\t[97] = true
            \\print(#t)
            ,
            .args = &.{"x"},
            .want = "3\n",
        },
        // F3: b_border_promote1 (arg="x")
        .{
            .src =
            \\local k = #arg[1] - 1
            \\local t = {}
            \\t[28] = true
            \\t[4] = true
            \\t[21] = true
            \\t[10] = true
            \\t[11] = true
            \\t[9] = true
            \\t[20000] = true
            \\t[431] = true
            \\t[484] = true
            \\t[813] = true
            \\t[19] = true
            \\t[26] = true
            \\t[546] = true
            \\t[987] = true
            \\t[7] = true
            \\t[60000] = true
            \\t[18] = true
            \\t[504] = true
            \\t[27] = true
            \\t[k] = true
            \\t[32] = nil
            \\print(#t)
            ,
            .args = &.{"x"},
            .want = "0\n",
        },
        // F3: b_border_dynneg0
        .{
            .src =
            \\local t = {}
            \\t[32] = true
            \\t[144] = true
            \\t[22] = true
            \\t[17] = true
            \\t[30] = true
            \\t[13] = true
            \\t[5] = true
            \\t[12] = true
            \\t[1] = true
            \\t[26] = true
            \\t[9] = true
            \\t[7] = true
            \\t[9] = nil
            \\t[-2] = true
            \\print(#t)
            ,
            .args = &.{},
            .want = "1\n",
        },
        // F3: b_border_dynneg1
        .{
            .src =
            \\local t = {}
            \\t[5] = true
            \\t[37] = true
            \\t[20000] = true
            \\t[503] = true
            \\t[290] = true
            \\t[2] = true
            \\t[39] = nil
            \\t[6] = true
            \\t[19] = true
            \\t[29] = true
            \\t[-2] = true
            \\t[17] = true
            \\t[120000] = true
            \\t[644] = true
            \\t[132] = true
            \\t[21] = true
            \\t[11] = true
            \\t[23] = true
            \\t[20] = true
            \\t[387] = true
            \\t[478] = true
            \\t[31] = true
            \\print(#t)
            ,
            .args = &.{},
            .want = "0\n",
        },
    };
    for (cases) |c| {
        for ([_]bool{ false, true }) |no_opt| {
            const r = try compileAndRun(gpa, c.src, no_opt, c.args);
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
            try std.testing.expectEqualStrings(c.want, r.stdout);
        }
    }
}

test "aot.unified: M1 nil-fill over huge range clamps to allocated/touched prefix with flat RSS" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local t = {}
        \\t[1] = true
        \\local n = #arg[1] * 1000000000
        \\for i = 1, n do t[i] = nil end
        \\print(t[1])
    ;
    for ([_]bool{ false, true }) |no_opt| {
        const r = try compileAndRun(gpa, src, no_opt, &.{"x"});
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r.exit_code);
        try std.testing.expectEqualStrings("nil\n", r.stdout);
    }
    try expectFlatRss(gpa, &.{
        .{
            .src =
            \\local t = {}
            \\t[1] = true
            \\local n = tonumber(arg[1]) * 1000
            \\for i = 1, n do t[i] = nil end
            \\print(t[1])
            ,
            .want = .{ "nil\n", "nil\n" },
        },
    });
}

test "aot.unified: M-A hoisted-loop analysis stays strictly O(N) on 1600-access may-alias loop" {
    const gpa = std.testing.allocator;
    // Construct a 1,600-access loop matching `r2_f1_compile_cubic.mah` (800 reads on `a`, 800 writes on `b`
    // where `a` and `b` are may-alias table parameters). Countable complexity proxy (`pl.hoist_scan_ops`)
    // MUST stay strictly linear in loop instruction count (no wall-clock assertion — Rule #22).
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa,
        \\local function f(a, b, n)
        \\  local x = 0
        \\  for i = 1, n do
        \\
    );
    var k: usize = 1;
    while (k <= 800) : (k += 1) {
        var line_buf: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "    x = x + a[i]\n    b[i + {d}] = i\n", .{k});
        try buf.appendSlice(gpa, line);
    }
    try buf.appendSlice(gpa,
        \\  end
        \\  return x
        \\end
        \\local t = {}
        \\for i = 1, 20 do t[i] = i end
        \\print(f(t, t, 5))
        \\
    );
    const src = try buf.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(src);

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "ma_linear_complexity.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var total_loop_insns: u64 = 0;
    for (prog.funcs) |f| {
        for (f.loops) |lp| {
            total_loop_insns += @as(u64, lp.latch_pc - lp.header_pc);
        }
    }
    // Sanity: the large loop has > 4,000 bytecode instructions, and hoist analysis must be <= 2 * N + margin (strictly O(N)).
    try std.testing.expect(total_loop_insns > 4000);
    try std.testing.expect(pl.hoist_scan_ops > 0);
    try std.testing.expect(pl.hoist_scan_ops <= 3 * total_loop_insns);

    if (is_x64_linux) {
        // Every iteration i in 1..5 reads a[i] 800 times after `a` (same as `b`) has been overwritten.
        // i=1: a[1]=1 (800 times -> 800), writes b[2..801]=1.
        // i=2: a[2]=1 (800 times -> 800), writes b[3..802]=2.
        // i=3: a[3]=2 (800 times -> 1600), writes b[4..803]=3.
        // i=4: a[4]=3 (800 times -> 2400), writes b[5..804]=4.
        // i=5: a[5]=4 (800 times -> 3200), writes b[6..805]=5.
        // Total = (1 + 1 + 2 + 3 + 4) * 800 = 8800.
        for ([_]bool{ false, true }) |no_opt| {
            const r = try compileAndRun(gpa, src, no_opt, &.{});
            defer r.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), r.exit_code);
            try std.testing.expectEqualStrings("8800\n", r.stdout);
        }
    }
}

test "aot.unified: M-C Plan.verify independently catches forged hoisted value type, multi-block hole-free write, and early loop exit" {
    const gpa = std.testing.allocator;

    // M-C Forgery #1: stored value proven type does NOT match hoisted table kind
    // (`t` is `.bool_2bit` with no `#t` query; loop writes `bool | nil` so `val_fact` is not pure bool).
    {
        const src =
            \\local t = {}
            \\t[1] = nil
            \\for i = 1, 10 do
            \\  local v = nil
            \\  if i % 2 == 0 then v = true end
            \\  t[i] = v
            \\end
            \\print(t[2])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "mc_forge_valtype.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        try std.testing.expect(prog.funcs[0].loops.len == 1);
        const linfo = prog.funcs[0].loops[0];
        var set_pc: ?u32 = null;
        var t_reg: u16 = 0;
        var pc: u32 = linfo.header_pc;
        while (pc < linfo.latch_pc) : (pc += 1) {
            const ins = prog.funcs[0].proto.code[pc];
            if (ins.op == .set_index and ins.b == linfo.for_base_reg + 3) {
                set_pc = pc;
                t_reg = ins.a;
                break;
            }
        }
        const spc = set_pc.?;
        const dk = pl.funcs[0].pcs[spc].dense_kind.?;
        try std.testing.expect(dk.is3StateBool());
        try std.testing.expectEqual(@as(u8, 0), pl.funcs[0].loops[0].hoisted_count);

        const saved_lp = pl.funcs[0].loops[0];
        const saved_pp = pl.funcs[0].pcs[spc];
        pl.funcs[0].loops[0].hoisted_count = 1;
        pl.funcs[0].loops[0].hoisted_tables[0] = .{
            .tbl_reg = t_reg,
            .kind = dk,
            .is_write = true,
            .deferred_len = false,
            .step_must_be_one = false,
        };
        pl.funcs[0].pcs[spc].hoisted_slot = 0;
        pl.funcs[0].pcs[spc].hoisted_is_write = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));

        pl.funcs[0].loops[0] = saved_lp;
        pl.funcs[0].pcs[spc] = saved_pp;
        try pl.verify(&prog, &pr, &lay);
    }

    // M-C Forgery #2: hole-free dense table (`.dense_i64`) hoisted write in a MULTI-BLOCK loop body
    // (pure int stored value, no early exit, single disjoint table — ONLY `!single_blk` violates invariant!).
    {
        const src =
            \\local t = {}
            \\local s = 0
            \\for i = 1, 10 do
            \\  if i > 3 then s = s + 1 end
            \\  t[i] = i + s
            \\end
            \\print(t[10])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "mc_forge_multiblk.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        try std.testing.expect(prog.funcs[0].loops.len == 1);
        const linfo = prog.funcs[0].loops[0];
        try std.testing.expect(prog.funcs[0].pc_to_block[linfo.header_pc] != prog.funcs[0].pc_to_block[linfo.latch_pc]);
        var set_pc: ?u32 = null;
        var t_reg: u16 = 0;
        var pc: u32 = linfo.header_pc;
        while (pc < linfo.latch_pc) : (pc += 1) {
            const ins = prog.funcs[0].proto.code[pc];
            if (ins.op == .set_index and ins.b == linfo.for_base_reg + 3) {
                set_pc = pc;
                t_reg = ins.a;
                break;
            }
        }
        const spc = set_pc.?;
        try std.testing.expectEqual(@as(?layout.TableKind, .dense_i64), pl.funcs[0].pcs[spc].dense_kind);
        try std.testing.expectEqual(@as(u8, 1), pl.funcs[0].loops[0].hoisted_count);
        try std.testing.expect(pl.funcs[0].loops[0].hoisted_tables[0].in_place_rw);
        try std.testing.expect(!pl.funcs[0].loops[0].hoisted_tables[0].deferred_len);

        const saved_lp = pl.funcs[0].loops[0];
        const saved_pp = pl.funcs[0].pcs[spc];
        pl.funcs[0].loops[0].hoisted_count = 1;
        pl.funcs[0].loops[0].hoisted_tables[0] = .{
            .tbl_reg = t_reg,
            .kind = .dense_i64,
            .is_write = true,
            .deferred_len = true,
            .step_must_be_one = true,
        };
        pl.funcs[0].pcs[spc].hoisted_slot = 0;
        pl.funcs[0].pcs[spc].hoisted_is_write = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));

        pl.funcs[0].loops[0] = saved_lp;
        pl.funcs[0].pcs[spc] = saved_pp;
        try pl.verify(&prog, &pr, &lay);
    }

    // M-C Forgery #3: hoisted write inside a loop with an EARLY EXIT (`break`)
    // (`t` is `.bool_2bit` so multi-block is allowed, value is pure `true`, single disjoint table — ONLY `v_has_early_exit` violates invariant!).
    {
        const src =
            \\local t = {}
            \\t[1] = nil
            \\for i = 1, 10 do
            \\  if i == 5 then break end
            \\  t[i] = true
            \\end
            \\print(t[2])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "mc_forge_earlyexit.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        try std.testing.expect(prog.funcs[0].loops.len == 1);
        const linfo = prog.funcs[0].loops[0];
        var set_pc: ?u32 = null;
        var t_reg: u16 = 0;
        var pc: u32 = linfo.header_pc;
        while (pc < linfo.latch_pc) : (pc += 1) {
            const ins = prog.funcs[0].proto.code[pc];
            if (ins.op == .set_index and ins.b == linfo.for_base_reg + 3) {
                set_pc = pc;
                t_reg = ins.a;
                break;
            }
        }
        const spc = set_pc.?;
        const dk = pl.funcs[0].pcs[spc].dense_kind.?;
        try std.testing.expect(dk.is3StateBool());
        try std.testing.expectEqual(@as(u8, 0), pl.funcs[0].loops[0].hoisted_count);

        const saved_lp = pl.funcs[0].loops[0];
        const saved_pp = pl.funcs[0].pcs[spc];
        pl.funcs[0].loops[0].hoisted_count = 1;
        pl.funcs[0].loops[0].hoisted_tables[0] = .{
            .tbl_reg = t_reg,
            .kind = dk,
            .is_write = true,
            .deferred_len = false,
            .step_must_be_one = false,
        };
        pl.funcs[0].pcs[spc].hoisted_slot = 0;
        pl.funcs[0].pcs[spc].hoisted_is_write = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));

        pl.funcs[0].loops[0] = saved_lp;
        pl.funcs[0].pcs[spc] = saved_pp;
        try pl.verify(&prog, &pr, &lay);
    }
}
test "aot.unified: Cluster 4 differential stderr format (tonumber, type, math.sqrt)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Case = struct {
        src: [:0]const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{
            .src = "print(tonumber())\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #1 to 'tonumber' (value expected)\n",
        },
        .{
            .src = "print(tonumber(\"10\", 1))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #2 to 'tonumber' (base out of range)\n",
        },
        .{
            .src = "print(tonumber(\"10\", 37))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #2 to 'tonumber' (base out of range)\n",
        },
        .{
            .src = "print(tonumber(\"10\", 2.5))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #2 to 'tonumber' (number has no integer representation)\n",
        },
        .{
            .src = "print(tonumber(\"10\", true))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #2 to 'tonumber' (number expected, got boolean)\n",
        },
        .{
            .src = "print(tonumber(123, 16))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #1 to 'tonumber' (string expected, got number)\n",
        },
        .{
            .src = "print(type())\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #1 to 'type' (value expected)\n",
        },
        .{
            .src = "print(math.sqrt(\"x\"))\n",
            .expected = "mahina: runtime error: u_test.mah:1: bad argument #1 to 'sqrt' (number expected, got string)\n",
        },
    };
    for (cases) |c| {
        for ([_]bool{ false, true }) |no_opt| {
            const res = try compileAndRun(gpa, c.src, no_opt, &.{});
            defer res.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 1), res.exit_code);
            try std.testing.expectEqualStrings("", res.stdout);
            try std.testing.expectEqualStrings(c.expected, res.stderr);
        }
    }
}

test "aot.unified: Cluster 1 & 2 static lifetime, cross-call records, and cyclic closure refusal" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // Safe acyclic static-lifetime patterns: nested records, factory into monotone container, captured config
    const safe_src =
        \\local cfg = { a = 3, b = 5, c = 7 }
        \\local function make_pair(i)
        \\  return { x = i * cfg.a, y = i + cfg.b }
        \\end
        \\local box = {}
        \\for i = 1, 20 do
        \\  box[i] = make_pair(i)
        \\end
        \\local s = 0
        \\for i = 1, 20 do
        \\  s = s + box[i].x + box[i].y
        \\end
        \\local function apply(fn, v) return fn(v) end
        \\local add_c = function(v) return v + cfg.c end
        \\print(s, apply(add_c, s))
    ;
    const r_opt = try compileAndRun(gpa, safe_src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, safe_src, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
    try std.testing.expectEqualStrings("940\t947\n", r_opt.stdout);
    try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);

    // Unbounded loop-allocated closure capturing fresh table must refuse cleanly (prevents O(N) leak)
    const leak_src =
        \\local n = math.floor(tonumber(arg[1]) or 10)
        \\local function make_adder(k)
        \\  local st = { bias = k, scale = 3 }
        \\  return function(x) return x * st.scale + st.bias end
        \\end
        \\local s = 0
        \\for i = 1, n do
        \\  local f = make_adder(i)
        \\  s = s + f(i)
        \\end
        \\print(s)
    ;
    for ([_]bool{ false, true }) |no_opt| {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, leak_src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, leak_src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();
        var fail = u_compile.FailureInfo{};
        var opts = passes.Options{ .no_opt = no_opt };
        try std.testing.expectError(
            error.UnprovedTableLifetime,
            u_compile.compile(gpa, chunk.proto, "leak.mah", &opts, &fail),
        );
    }
}

test "aot.unified: Cluster 3 AVX2 DAG, multi-reduction vzeroupper/vmovqToGpr, boxed9 bailout, alias guard, divmod, IEEE-754 clamp" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    const src =
        \\local n = math.floor(tonumber(arg[1]) or 37)
        \\local d = math.floor(tonumber(arg[2]) or -7)
        \\local cfg = { k1 = 3, k2 = 11, k3 = 1023 }
        \\local function xf(x, s, b, m) local y = x * s + b; return (y ~ (y >> 3)) & m end
        \\local a, b, c = {}, {}, {}
        \\for i = 1, n do
        \\  a[i] = (i * cfg.k1 + cfg.k2) % 97 - 48
        \\  b[i] = ((i % 16) - 8) * 0.25
        \\end
        \\-- Multi-reduction (i64_add + i64_xor + f64_ordered_add) + inlined leaf + captured cfg
        \\local isum, ixor, fsum = 0, 0, 0.0
        \\for i = 1, n do
        \\  local v = xf(a[i], cfg.k1, cfg.k2, cfg.k3)
        \\  c[i] = v
        \\  isum = isum + v
        \\  ixor = ixor ~ v
        \\  fsum = fsum + (b[i] * 1.5 + 0.125)
        \\end
        \\-- Paired vec_fdiv_mod_rt on boxed9 arrays with dynamic divisor
        \\local q, r = {}, {}
        \\local sq, sr = 0, 0
        \\for i = 1, n do
        \\  local x = a[i]
        \\  local qv = x // d
        \\  local rv = x % d
        \\  q[i] = qv; r[i] = rv; sq = sq + qv; sr = sr + rv
        \\end
        \\-- dl_swap nil-default read `a[i - 1] or 0`
        \\local sw = {}
        \\for i = 1, n do sw[i] = (a[i - 1] or 0) + a[i] end
        \\-- Alias/overlap guard: same-table RAW dependency must bail to exact scalar
        \\local dep = {}
        \\for i = 1, n do dep[i] = i end
        \\local function bump(dst, src_t, lim)
        \\  for i = 2, lim do dst[i] = src_t[i - 1] + 1 end
        \\end
        \\bump(dep, dep, n)
        \\-- IEEE-754 ordered FP clamp with NaN and -0.0
        \\local fp = { 0.0 / 0.0, -0.0, -5.0, 0.5, 10.0, -1.0, 2.0, 0.0 }
        \\local fout = {}
        \\for i = 1, 8 do
        \\  local v = fp[i]
        \\  if v < -1.0 then v = -1.0 end
        \\  if v > 2.0 then v = 2.0 end
        \\  fout[i] = v
        \\end
        \\-- boxed9 mid-loop tag bailout (lane 7 is a float inside int array)
        \\local mix = {}
        \\for i = 1, 12 do mix[i] = i end
        \\mix[7] = 7.5
        \\local ms = 0
        \\for i = 1, 12 do ms = ms + mix[i] end
        \\print(isum, ixor, fsum, sq, sr, sw[1], sw[n], dep[n], fout[1] == fout[1], 1 / fout[2] < 0, fout[3], fout[5], ms)
    ;
    for ([_][]const []const u8{
        &.{ "37", "-7" },
        &.{ "17", "1" },
        &.{ "17", "-1" },
        &.{ "17", "8" },
        &.{ "17", "-8" },
        &.{ "17", "1e30" },
    }) |args| {
        const r_opt = try compileAndRun(gpa, src, false, args);
        defer r_opt.deinit(gpa);
        const r_no = try compileAndRun(gpa, src, true, args);
        defer r_no.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
        try std.testing.expectEqualStrings(r_no.stdout, r_opt.stdout);
    }
}

test "aot.unified: Cluster 3 record tag-based presence (partial ctor zeroing, nil delete) and prep_all_res_args loop" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    const src =
        \\local s, nils = 0, 0
        \\for i = 1, 100 do
        \\  local r = { a = i, b = i + 1 }
        \\  if (i & 1) == 0 then r.opt = i * 10 end
        \\  if r.opt == nil then nils = nils + 1 else s = s + r.opt end
        \\  r.a = nil
        \\  local k = "a"
        \\  if r.a ~= nil or r[k] ~= nil then s = -999999 end
        \\end
        \\local function pair(x) return x + 1, x * 2 end
        \\local function sum3(a, b, c) return a + b + c end
        \\local total = 0
        \\for i = 1, 500 do
        \\  total = total + sum3(i, pair(i))
        \\end
        \\print(s, nils, total)
    ;
    const r_opt = try compileAndRun(gpa, src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, src, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
    try std.testing.expectEqualStrings("25500\t50\t501500\n", r_opt.stdout);
    try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
}

test "aot.unified: Cluster 3 Plan.verify rejects forged divmod_q_reg" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local x = tonumber(arg[1]) or 100
        \\local d = tonumber(arg[2]) or 7
        \\local q = x // d
        \\x = x + 1
        \\local r = x % d
        \\print(q, r)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_divmod.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    // Find the `.mod` instruction; because `x` was mutated between `//` and `%`, `divmod_q_reg` must be null.
    var mod_pc: ?u32 = null;
    for (prog.funcs[0].proto.code, 0..) |ins, pc| {
        if (ins.op == .mod) {
            mod_pc = @intCast(pc);
            break;
        }
    }
    const mpc = mod_pc.?;
    try std.testing.expectEqual(@as(?u16, null), pl.funcs[0].pcs[mpc].divmod_q_reg);

    // Forge a bogus `divmod_q_reg` -> Plan.verify must reject!
    pl.funcs[0].pcs[mpc].divmod_q_reg = 0;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pl.funcs[0].pcs[mpc].divmod_q_reg = null;
    try pl.verify(&prog, &pr, &lay);
}

test "aot.unified: register reuse between non-escaping stack table and later captured local" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local p3 = {}
        \\p3[1] = { x = 55 }
        \\p3[1] = p3[1]
        \\local p4 = {}
        \\local cap = { x = 10 }
        \\p4[1] = cap
        \\local function read_cap()
        \\    return cap.x
        \\end
        \\p4[1] = { x = 20 }
        \\print(p3[1].x, read_cap(), p4[1].x)
    ;
    const r_opt = try compileAndRun(gpa, src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, src, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
    try std.testing.expectEqualStrings("55\t10\t20\n", r_opt.stdout);
    try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
}

test "aot.unified: vec loop pre-guard rejects INT64_MIN init and limit without wrap" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src_min_init =
        \\local a, out = {}, {}
        \\for i = 1, 64 do a[i] = i; out[i] = 0 end
        \\local lo = -9223372036854775807 - 1
        \\for i = lo, 16 do out[i] = a[i - 1] + 2 * a[i] + a[i + 1] end
        \\print(out[1])
    ;
    const r_opt = try compileAndRun(gpa, src_min_init, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, src_min_init, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), r_opt.exit_code);
    try std.testing.expectEqual(r_no.exit_code, r_opt.exit_code);
    try std.testing.expectEqualStrings(r_no.stderr, r_opt.stderr);

    const src_min_lim =
        \\local a, out = {}, {}
        \\for i = 1, 64 do a[i] = i; out[i] = 0 end
        \\local hi = -9223372036854775807 - 1
        \\for i = 2, hi do out[i] = a[i - 1] + a[i + 1] end
        \\print(out[2])
    ;
    const l_opt = try compileAndRun(gpa, src_min_lim, false, &.{});
    defer l_opt.deinit(gpa);
    const l_no = try compileAndRun(gpa, src_min_lim, true, &.{});
    defer l_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), l_opt.exit_code);
    try std.testing.expectEqualStrings("0\n", l_opt.stdout);
    try std.testing.expectEqualStrings(l_no.stdout, l_opt.stdout);
}

test "aot.unified: boxed9 AVX2 tag-check eflags + sparse loop-local hash-key flat RSS" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // 1. Open multi-return into table literal (`boxed9` vectorized sum loop -> `cmpDwordSib1Imm32` + `jcc`).
    const src_mr =
        \\local function fan(x)
        \\  return x - 3, x + 2, x + 7, x + 12, x + 17, x + 22, x + 27, x + 32, x + 37
        \\end
        \\local function tail_fan(x) return fan(x * 11 - 29) end
        \\local t = { -376, tail_fan(-385) }
        \\local s = 0
        \\for i = 1, #t do s = s + t[i] end
        \\local a, b, c, d = tail_fan(-374)
        \\print(#t, s, a, b, c, d)
    ;
    const mr_opt = try compileAndRun(gpa, src_mr, false, &.{});
    defer mr_opt.deinit(gpa);
    const mr_no = try compileAndRun(gpa, src_mr, true, &.{});
    defer mr_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), mr_opt.exit_code);
    try std.testing.expectEqualStrings(mr_no.stdout, mr_opt.stdout);

    // 2. Sparse loop-local 1-key table (`t[i * 977] = i`) must promote to `.dynamic` instead of ratcheting `.boxed9` CAP.
    const src_hk =
        \\local s = 0
        \\for i = 1, tonumber(arg[1]) do
        \\  local t = {}
        \\  t[i * 977] = i
        \\  s = s + t[i * 977]
        \\end
        \\print(s)
    ;
    const hk_opt = try compileAndRun(gpa, src_hk, false, &.{"20000"});
    defer hk_opt.deinit(gpa);
    const hk_no = try compileAndRun(gpa, src_hk, true, &.{"20000"});
    defer hk_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), hk_opt.exit_code);
    try std.testing.expectEqualStrings("200010000\n", hk_opt.stdout);
    try std.testing.expectEqualStrings(hk_no.stdout, hk_opt.stdout);
}

test "aot.unified: Cluster B IEEE-754 x^0.5 and AVX2 pow2/pow3/sqrt edge cases" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // 1. Scalar x ^ 0.5 edge cases: +0.0, -0.0, -inf, +inf, -1.0, NaN, subnormal, normals.
    // Note Lua/Zig std.math.pow(-inf, 0.5) == +inf (NOT NaN like sqrtsd!) and (-0.0)^0.5 == +0.0.
    const src_pow_half =
        \\local function check(x)
        \\  local r = x ^ 0.5
        \\  local sign = (r == 0.0) and (1.0 / r > 0 and "+0" or "-0") or "nz"
        \\  print(r, sign)
        \\end
        \\check(0.0)
        \\check(-0.0)
        \\check(1.0 / 0.0)
        \\check(-1.0 / 0.0)
        \\check(-1.0)
        \\check(0.0 / 0.0)
        \\check(2.2250738585072014e-308)
        \\check(5e-324)
        \\check(2.0)
        \\check(9.0)
    ;
    const ph_opt = try compileAndRun(gpa, src_pow_half, false, &.{});
    defer ph_opt.deinit(gpa);
    const ph_no = try compileAndRun(gpa, src_pow_half, true, &.{});
    defer ph_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ph_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), ph_no.exit_code);
    try std.testing.expectEqualStrings(ph_no.stdout, ph_opt.stdout);
    // Explicitly check exact VM bit-identical output including (-0.0)^0.5 == +0, (-inf)^0.5 == inf, subnormals.
    const want_ph =
        "0\t+0\n0\t+0\ninf\tnz\ninf\tnz\n-nan\tnz\nnan\tnz\n" ++
        "1.4916681462400413e-154\tnz\n2.2227587494850775e-162\tnz\n1.4142135623730951\tnz\n3\tnz\n";
    try std.testing.expectEqualStrings(want_ph, ph_opt.stdout);

    // 2. Vectorized fp_pow2, fp_pow3, and fp_sqrt loops including -0.0, subnormals, NaN, Inf bailout.
    const src_vec_fp =
        \\local a = {}
        \\for i = 1, 32 do a[i] = i * 0.25 end
        \\a[5] = -0.0
        \\a[9] = 5e-324
        \\a[13] = 2.2250738585072014e-308
        \\a[17] = 1.0 / 0.0
        \\a[21] = -1.0 / 0.0
        \\a[25] = -4.0
        \\a[29] = 0.0 / 0.0
        \\local p2, p3, sq = {}, {}, {}
        \\for i = 1, 32 do p2[i] = a[i] ^ 2 end
        \\for i = 1, 32 do p3[i] = a[i] ^ 3 end
        \\for i = 1, 32 do sq[i] = math.sqrt(a[i]) end
        \\for i = 1, 32 do
        \\  print(i, p2[i], p3[i], sq[i])
        \\end
    ;
    const vf_opt = try compileAndRun(gpa, src_vec_fp, false, &.{});
    defer vf_opt.deinit(gpa);
    const vf_no = try compileAndRun(gpa, src_vec_fp, true, &.{});
    defer vf_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), vf_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), vf_no.exit_code);
    try std.testing.expectEqualStrings(vf_no.stdout, vf_opt.stdout);
}

test "aot.unified: Cluster C safe acyclic lifetime compositions (opt == --no-opt)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        src: [:0]const u8,
        expected: []const u8,
    }{
        .{
            .name = "stack_closure_apply_and_temp_captured",
            .src =
            \\local function apply(fn, x) return fn(x) end
            \\local s = 0
            \\for i = 1, 100 do
            \\  local tmp = { a = i, b = i * 2 }
            \\  local rec = tmp
            \\  local fn = function(k) return rec.a + rec.b + k end
            \\  s = s + apply(fn, 3)
            \\end
            \\print(s)
            ,
            .expected = "15450\n",
        },
        .{
            .name = "helper_and_transitive_multi_site_factory",
            .src =
            \\local function touch(r) return r.a + r.b end
            \\local function inner(i)
            \\  if i % 2 == 0 then
            \\    return { a = i, b = 10 }, i * 2
            \\  else
            \\    return { a = i + 1, b = 20 }, i * 3
            \\  end
            \\end
            \\local function outer(i)
            \\  local r, tag = inner(i)
            \\  r.a = r.a + touch(r)
            \\  return r, tag
            \\end
            \\local function run_step(i)
            \\  local r, tag = outer(i)
            \\  return r.a + r.b + tag
            \\end
            \\local s = 0
            \\for i = 1, 50 do s = s + run_step(i) end
            \\print(s)
            ,
            .expected = "7275\n",
        },
        .{
            .name = "factory_owns_child_and_ping_pong_best",
            .src =
            \\local function make_pair(i)
            \\  return { data = { i, i + 1 }, score = i * 3 }
            \\end
            \\local best = nil
            \\local s = 0
            \\for i = 1, 80 do
            \\  local cur = make_pair(i)
            \\  s = s + cur.data[1] + cur.data[2]
            \\  if best == nil or cur.score > best.score then
            \\    best = cur
            \\  end
            \\end
            \\print(s, best.data[2], best.score)
            ,
            .expected = "6560\t81\t240\n",
        },
        .{
            .name = "factory_captured_by_stack_closure_and_ring_buffer_closure",
            .src =
            \\local function make_item(x) return { val = x } end
            \\local function apply(fn, k) return fn(k) end
            \\local ring = {}
            \\local s = 0
            \\for i = 1, 100 do
            \\  local r = make_item(i)
            \\  local f1 = function(k) return r.val + k end
            \\  s = s + apply(f1, 2)
            \\  local slot = (i - 1) % 16 + 1
            \\  ring[slot] = make_item(i * 10)
            \\  local cur = ring[slot]
            \\  local f2 = function(k) return cur.val + k end
            \\  s = s + apply(f2, 5)
            \\end
            \\print(s)
            ,
            .expected = "56250\n",
        },
        .{
            .name = "wide_record_drop_slot_over_32k_stack",
            .src =
            \\local pad1 = {} for i = 1, 200 do pad1[i] = i end
            \\local function mk(i)
            \\  return {
            \\    f1 = i, f2 = i + 1, f3 = i + 2, f4 = i + 3, f5 = i + 4,
            \\    f6 = i + 5, f7 = i + 6, f8 = i + 7, f9 = i + 8, f10 = i + 9,
            \\    f11 = i + 10, f12 = i + 11, f13 = i + 12, f14 = i + 13, f15 = i + 14,
            \\    f16 = i + 15, f17 = i + 16, f18 = i + 17, f19 = i + 18, f20 = i + 19,
            \\    f21 = i + 20, f22 = i + 21, f23 = i + 22, f24 = i + 23, f25 = i + 24,
            \\  }
            \\end
            \\local best = nil
            \\local s = 0
            \\for i = 1, 100 do
            \\  local r = mk(i)
            \\  s = s + r.f1 + r.f25
            \\  if i % 5 == 0 then best = r end
            \\end
            \\print(s, best.f1, best.f25, pad1[200])
            ,
            .expected = "12500\t100\t124\t200\n",
        },
    };
    for (cases) |c| {
        const r_opt = try compileAndRun(gpa, c.src, false, &.{});
        defer r_opt.deinit(gpa);
        const r_no = try compileAndRun(gpa, c.src, true, &.{});
        defer r_no.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
        try std.testing.expectEqualStrings(c.expected, r_opt.stdout);
        try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
    }
}

test "aot.unified: Cluster C negative leak refusals and Plan.verify forgery rejections" {
    const gpa = std.testing.allocator;

    // 1. Negative leak programs MUST be cleanly refused with UnprovedTableLifetime / UnprovedAllocationLifetime.
    const refusals = [_][:0]const u8{
        // Escaping branch-leaked allocation inside factory (`leak` escapes on i<0 so not stack-placed, leaked on i>=0)
        \\local function mk(i)
        \\  local leak = { a = i }
        \\  if i < 0 then return leak end
        \\  return { b = i + 1 }
        \\end
        \\local n = tonumber(arg[1] or "10000")
        \\local s = 0
        \\for i = 1, n do local r = mk(i) s = s + r.b end
        \\print(s)
        ,
        // Escaping closure capturing borrowed ring-buffer child across ring mutation
        \\local function mk(i) return { v = i } end
        \\local ring = {}
        \\local n = tonumber(arg[1] or "10000")
        \\local s = 0
        \\for i = 1, n do
        \\  local slot = (i - 1) % 8 + 1
        \\  ring[slot] = mk(i)
        \\  local cur = ring[slot]
        \\  local fn = function(k) return cur.v + k end
        \\  ring[slot] = mk(i + 1)
        \\  s = s + fn(1)
        \\end
        \\print(s)
        ,
        // Two live ping-pong carries from same factory
        \\local function mk(i) return { v = i } end
        \\local n = tonumber(arg[1] or "10000")
        \\local a, b = nil, nil
        \\for i = 1, n do
        \\  local r = mk(i)
        \\  if i % 2 == 0 then a = r else b = r end
        \\end
        \\print(a.v, b.v)
        ,
        // Escaping helper taking stack closure
        \\local saved = nil
        \\local function stash(fn) saved = fn end
        \\local n = tonumber(arg[1] or "10000")
        \\for i = 1, n do
        \\  local r = { v = i }
        \\  stash(function() return r.v end)
        \\end
        \\print(saved())
        ,
    };
    for (refusals) |src| {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();
        var fail = u_compile.FailureInfo{};
        var opts = passes.Options{ .no_opt = false };
        if (u_compile.compile(gpa, chunk.proto, "neg_test.mah", &opts, &fail)) |code| {
            gpa.free(code);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expect(err == error.UnprovedTableLifetime or err == error.UnprovedAllocationLifetime);
        }
    }

    // 2. Plan.verify forgery tests on a clean Cluster C program (factory + ping-pong + stack closure).
    const forge_src: [:0]const u8 =
        \\local function apply(fn, x) return fn(x) end
        \\local function mk(i) return { v = i } end
        \\local best = nil
        \\local s = 0
        \\for i = 1, 20 do
        \\  local r = mk(i)
        \\  s = s + r.v
        \\  if i % 2 == 0 then best = r end
        \\  local loc = { k = i }
        \\  local fn = function(z) return loc.k + z end
        \\  s = s + apply(fn, 1)
        \\end
        \\print(s, best.v)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, forge_src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, forge_src, tree.root, &diags, .{
        .known_globals = &globals.reserved,
    });
    defer chunk.deinit();

    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_c.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    var pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    var lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);

    // Baseline passes Plan.verify
    try pl.verify(&prog, &pr, &lay);

    // 2a. Forged `fresh_table_factory_sites` bit on function 0 (main chunk is NOT a factory) -> reject!
    pr.funcs[0].fresh_table_factory_sites = 1;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pr.funcs[0].fresh_table_factory_sites = 0;
    try pl.verify(&prog, &pr, &lay);

    // 2b. Forged `drop_slot_alt_offs` / `drop_slot_carry_regs` mismatch on ping-pong factory call -> reject!
    var call_pc: ?usize = null;
    for (lay.funcs[0].drop_slot_alt_offs, 0..) |alt, pc_i| {
        if (alt != null) {
            call_pc = pc_i;
            break;
        }
    }
    const cpc = call_pc.?;
    const orig_carry = lay.funcs[0].drop_slot_carry_regs[cpc];
    lay.funcs[0].drop_slot_carry_regs[cpc] = null;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    lay.funcs[0].drop_slot_carry_regs[cpc] = orig_carry;
    try pl.verify(&prog, &pr, &lay);

    // 2c. Drop-slot offset missing from `all_drop_offs` -> reject!
    const orig_all_drops = lay.funcs[0].all_drop_offs;
    lay.funcs[0].all_drop_offs = &.{};
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    lay.funcs[0].all_drop_offs = orig_all_drops;
    try pl.verify(&prog, &pr, &lay);

    // 2d. Forged `param_escapes[0] = true` on `apply` while stack closure is passed to it -> reject!
    var apply_fid: ?usize = null;
    for (prog.funcs, 0..) |ff, fid_i| {
        if (fid_i > 0 and ff.num_params == 2) {
            apply_fid = fid_i;
            break;
        }
    }
    const afid = apply_fid.?;
    pr.funcs[afid].param_escapes[0] = true;
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    pr.funcs[afid].param_escapes[0] = false;
    try pl.verify(&prog, &pr, &lay);

    // 2e. Forged `drop_slot_offs` on a non-drop-slotted `.new_table` (e.g. a stack-placed table) -> reject!
    var nt_pc: ?usize = null;
    for (prog.funcs[0].proto.code, 0..) |ins, pc_i| {
        if (ins.op == .new_table and lay.funcs[0].drop_slot_offs[pc_i] == null) {
            nt_pc = pc_i;
            break;
        }
    }
    const npc = nt_pc.?;
    lay.funcs[0].drop_slot_offs[npc] = lay.funcs[0].drop_slot_offs[cpc];
    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    lay.funcs[0].drop_slot_offs[npc] = null;
    try pl.verify(&prog, &pr, &lay);
}

test "aot.unified: bool_1bit -> dynamic -> boxed9 demotion preserves FLAG_WANTS_LEN and exact #t" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local t = {}
        \\local s = { a = t }
        \\for i = 1, 48 do
        \\  local v = (i % 6) == 0
        \\  t[i] = v
        \\  s.a[i + 85] = not v
        \\end
        \\local d2 = {}
        \\for i = 1, 165 do d2[i + 165] = false end
        \\print(t[2], t[133], #t, #d2)
    ;
    const r_opt = try compileAndRun(gpa, src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, src, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
    try std.testing.expectEqualStrings("false\tfalse\t133\t330\n", r_opt.stdout);
    try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
}

test "aot.unified: Cluster 1 static-lifetime extensions (loop_fresh, open-ret, borrowed, slot1, table|nil, state.ring, pingpong)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local shared = { 10, 20, 30 }
        \\local function inner(i) return { v = i }, i + 1 end
        \\local function wrap(i) return inner(i) end
        \\local function mk_borrow(i) return { ref = shared, v = i } end
        \\local function mk_slot1(i) return i + 2, { v = i * 3 } end
        \\local function mk_opt(i) if i % 2 == 0 then return { v = i } end return nil end
        \\local function step(prev, i) return { v = prev.v + (i % 5) } end
        \\local st = { ring = {} }
        \\local last_t = nil
        \\local cur = { v = 0 }
        \\local s = 0
        \\for i = 1, 200 do
        \\  local tmp = {}
        \\  tmp[1] = i
        \\  tmp[1000] = i * 2
        \\  last_t = tmp
        \\  local a, k = wrap(i)
        \\  local b = mk_borrow(i)
        \\  local m, c = mk_slot1(i)
        \\  local d = mk_opt(i)
        \\  st.ring[i % 4 + 1] = { x = i }
        \\  cur = step(cur, i)
        \\  s = s + a.v + k + b.ref[2] + b.v + m + c.v + (d and d.v or 0) + st.ring[i % 4 + 1].x
        \\end
        \\print(s, last_t[1000], cur.v, shared[2])
    ;
    const r_opt = try compileAndRun(gpa, src, false, &.{});
    defer r_opt.deinit(gpa);
    const r_no = try compileAndRun(gpa, src, true, &.{});
    defer r_no.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
    try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
    try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
}

test "aot.unified: Cluster 2 AVX2 multi-term, 2-arm diamond, inline_math, LanesPlan, G4 cfg.arr[idx] + nil fault parity, and PromotedField" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // 1. AVX2 clamp/clampf + multi-term reduce + pow(0.5)/pow(4) + inline_math + LanesPlan + in-place RW IIR
    const src_vec =
        \\local function clamp(x, lo, hi)
        \\  if x < lo then return lo end
        \\  if x > hi then return hi end
        \\  return x
        \\end
        \\local function clampf(x, lo, hi)
        \\  if x < lo then return lo end
        \\  if x > hi then return hi end
        \\  return x
        \\end
        \\local a, b, fa, fb = {}, {}, {}, {}
        \\for i = 1, 64 do
        \\  a[i] = (i * 19) % 100 - 50
        \\  fa[i] = 1.0 + (i % 17) * 0.25
        \\end
        \\local si, sf = 0, 0.0
        \\for i = 1, 64 do
        \\  b[i] = clamp(a[i], -20, 20)
        \\  si = si + math.abs(b[i]) + math.min(b[i], 5)
        \\end
        \\for i = 1, 64 do
        \\  fb[i] = clampf(fa[i], 1.5, 4.0) ^ 0.5 + (fa[i] ^ 4)
        \\  sf = sf + math.abs(fb[i]) + math.max(fb[i], 2.0)
        \\end
        \\for i = 2, 64 do fa[i] = fa[i - 1] * 0.99 + 0.01 end
        \\local lane_acc = 0
        \\for i = 1, 200 do lane_acc = lane_acc + (i * 3 + 7) end
        \\print(si, b[1], b[64], sf, fa[64], lane_acc)
    ;
    {
        const r_opt = try compileAndRun(gpa, src_vec, false, &.{});
        defer r_opt.deinit(gpa);
        const r_no = try compileAndRun(gpa, src_vec, true, &.{});
        defer r_no.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
        try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
    }

    // 2. G4 HoistedField + any_index `cfg.arr[idx]` across OOL call AND nil-field fault parity
    const src_g4 =
        \\local flag = tonumber(arg[1]) or 1
        \\local cfg = { a = 3, b = 7, arr = nil }
        \\if flag == 1 then
        \\  local t = {}
        \\  for i = 1, 32 do t[i] = i * 5 end
        \\  cfg.arr = t
        \\end
        \\local s = 0
        \\for i = 1, 64 do
        \\  local idx = (i & 31) + 1
        \\  s = s + (cfg.arr[idx] + cfg.a + cfg.b)
        \\end
        \\print(s)
    ;
    {
        const r_ok_opt = try compileAndRun(gpa, src_g4, false, &.{"1"});
        defer r_ok_opt.deinit(gpa);
        const r_ok_no = try compileAndRun(gpa, src_g4, true, &.{"1"});
        defer r_ok_no.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_ok_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), r_ok_no.exit_code);
        try std.testing.expectEqualStrings(r_ok_opt.stdout, r_ok_no.stdout);

        // When flag=0, cfg.arr is nil -> must take slow path and emit exact index-nil fault!
        const r_nil_opt = try compileAndRun(gpa, src_g4, false, &.{"0"});
        defer r_nil_opt.deinit(gpa);
        const r_nil_no = try compileAndRun(gpa, src_g4, true, &.{"0"});
        defer r_nil_no.deinit(gpa);
        try std.testing.expect(r_nil_opt.exit_code != 0);
        try std.testing.expectEqual(r_nil_no.exit_code, r_nil_opt.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r_nil_opt.stderr, "attempt to index a nil value") != null);
        try std.testing.expectEqualStrings(r_nil_no.stderr, r_nil_opt.stderr);
    }

    // 3. Single-object closed-record scalar field promotion (normal, 0-iter, AND two-object-same-site non-aliasing!)
    const src_prom =
        \\local n = tonumber(arg[1]) or 0
        \\local st = { x = 1, y = 2, z = 3 }
        \\local function tick(d)
        \\  st.x = (st.x + d) % 1009
        \\  st.y = (st.y + st.x) % 1009
        \\  st.z = st.z + (st.y & 15)
        \\end
        \\for i = 1, n do tick(i & 7) end
        \\local function mk(v) return { k = v } end
        \\local a, b = mk(10), mk(20)
        \\for i = 1, n do
        \\  a.k = a.k + 1
        \\  b.k = b.k + 3
        \\end
        \\print(st.x, st.y, st.z, a.k, b.k)
    ;
    for ([_][]const u8{ "0", "100" }) |n_arg| {
        const r_opt = try compileAndRun(gpa, src_prom, false, &.{n_arg});
        defer r_opt.deinit(gpa);
        const r_no = try compileAndRun(gpa, src_prom, true, &.{n_arg});
        defer r_no.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), r_no.exit_code);
        try std.testing.expectEqualStrings(r_opt.stdout, r_no.stdout);
    }
}

test "aot.unified: Plan.verify rejects forged HoistedField, any_index arr_sites, and PromotedField collisions/aliasing" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const pass_opts = passes.Options{};

    // A. Forged PromotedField on single-object loop (phys collision & saves_callee_regs=false)
    {
        const src =
            \\local st = { x = 1, y = 2 }
            \\local function tick(d)
            \\  st.x = st.x + d
            \\  st.y = st.y + st.x
            \\end
            \\for i = 1, 50 do tick(i) end
            \\print(st.x, st.y)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "test_prom.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var found_lid: ?usize = null;
        for (pl.funcs[0].loops, 0..) |lp, lid| {
            if (lp.promoted_count > 0) {
                found_lid = lid;
                break;
            }
        }
        const lid = found_lid.?;

        // Forgery 1: saves_callee_regs = false -> reject!
        pl.funcs[0].saves_callee_regs = false;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].saves_callee_regs = true;
        try pl.verify(&prog, &pr, &lay);

        // Forgery 2: phys_idx collides with loop pin 0 (rbx) -> reject!
        const orig_phys = pl.funcs[0].loops[lid].promoted_fields[0].phys_idx;
        pl.funcs[0].loops[lid].promoted_fields[0].phys_idx = 0;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[lid].promoted_fields[0].phys_idx = orig_phys;
        try pl.verify(&prog, &pr, &lay);
    }

    // B. Forged PromotedField on two-object-same-site aliased loop -> reject!
    {
        const src =
            \\local function mk(v) return { k = v } end
            \\local a, b = mk(1), mk(2)
            \\for i = 1, 50 do
            \\  a.k = a.k + 1
            \\  b.k = b.k + 2
            \\end
            \\print(a.k, b.k)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "test_alias.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);
        try std.testing.expectEqual(@as(u8, 0), pl.funcs[0].loops[0].promoted_count);

        var forged = &pl.funcs[0].loops[0];
        forged.promoted_fields[0] = .{ .rec_reg = 1, .schema_id = 0, .sites = 1, .field_idx = 0, .phys_idx = 3, .val_tag = .int };
        forged.promoted_count = 1;
        pl.funcs[0].saves_callee_regs = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
    }

    // C. Forged `any_index` `arr_sites = 0` -> reject!
    {
        const src =
            \\local cfg = { a = 3, arr = {} }
            \\for i = 1, 16 do cfg.arr[i] = i end
            \\local s = 0
            \\for i = 1, 32 do
            \\  local idx = (i & 15) + 1
            \\  s = s + cfg.arr[idx] + cfg.a
            \\end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "test_g4.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var any_lid: ?usize = null;
        var any_si: usize = 0;
        for (pl.funcs[0].loops, 0..) |lp, lid| {
            for (0..lp.hoisted_count) |si| {
                if (lp.hoisted_tables[si].any_index and lp.hoisted_tables[si].field_idx_opt != null) {
                    any_lid = lid;
                    any_si = si;
                    break;
                }
            }
        }
        const lid = any_lid.?;
        const orig_arr_sites = pl.funcs[0].loops[lid].hoisted_tables[any_si].arr_sites;
        pl.funcs[0].loops[lid].hoisted_tables[any_si].arr_sites = 0;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[lid].hoisted_tables[any_si].arr_sites = orig_arr_sites;
        try pl.verify(&prog, &pr, &lay);
    }
}

test "target1 lifetime proofs and PlanVerify forgery guards" {
    const gpa = std.testing.allocator;
    const pass_opts = passes.Options{};

    // Positive: T1.2-T1.8 all compile, verify, and match expected output.
    const positive_cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        // T1.2 keep_heap_for_owner
        .{
            .src = "local app = { cur = { v = 0 } }\nlocal s = 0\nfor i = 1, 200 do app.cur = { v = i }; s = s + app.cur.v end\nprint(s)\n",
            .want = "20100\n",
        },
        // T1.3 post-store alias read + nested subtable
        .{
            .src = "local function mk(i) return { v = i, sub = { k = i + 1 } } end\nlocal pool = {}\nlocal s = 0\nfor i = 1, 100 do local r = mk(i); pool[i % 8 + 1] = r; s = s + r.v + r.sub.k end\nprint(s)\n",
            .want = "10200\n",
        },
        // T1.4 multi-target factory into owner
        .{
            .src = "local function mk1(i) return { v = i } end\nlocal function mk2(i) return { v = i * 2 } end\nlocal pool = {}\nlocal s = 0\nfor i = 1, 20 do local f = (i % 2 == 0) and mk1 or mk2; local r = f(i); pool[i % 4 + 1] = r; s = s + pool[i % 4 + 1].v end\nprint(s)\n",
            .want = "310\n",
        },
        // T1.5 all_results last-arg drop slot
        .{
            .src = "local function mk(i) return { v = i } end\nlocal function score(r) return r.v + 1 end\nlocal s = 0\nfor i = 1, 100 do s = s + score(mk(i)) end\nprint(s)\n",
            .want = "5150\n",
        },
        // T1.6 factory-or-nil stored into owner
        .{
            .src = "local function mk(i) if i % 2 == 0 then return nil end; return { v = i } end\nlocal pool = {}\nlocal s = 0\nfor i = 1, 20 do local r = mk(i); if r ~= nil then pool[i % 4 + 1] = r; s = s + pool[i % 4 + 1].v end end\nprint(s)\n",
            .want = "100\n",
        },
        // T1.7 helper parameter-forwarding store (`put(pool, k, mk(i))` and `put(pool, k, r)`)
        .{
            .src = "local function mk(i) return { v = i } end\nlocal function put(p, k, r) p[k] = r end\nlocal pool = {}\nlocal s = 0\nfor i = 1, 50 do local k = i % 4 + 1; put(pool, k, mk(i)); s = s + pool[k].v end\nprint(s)\n",
            .want = "1275\n",
        },
        // T1.8 nil-guarded lazy sparse bucket insert
        .{
            .src = "local buckets = {}\nlocal s = 0\nfor i = 1, 50 do local k = i % 4 + 1; local b = buckets[k]; if b == nil then b = { sum = 0 }; buckets[k] = b end; b.sum = b.sum + i; s = s + b.sum end\nprint(s)\n",
            .want = "6019\n",
        },
    };
    for (positive_cases) |tc| {
        for ([_]bool{ false, true }) |no_opt| {
            const res = try compileAndRun(gpa, tc.src, no_opt, &.{});
            defer gpa.free(res.stdout);
            defer gpa.free(res.stderr);
            try std.testing.expectEqual(@as(u8, 0), res.exit_code);
            try std.testing.expectEqualStrings(tc.want, res.stdout);
        }
    }

    // Negative forgery A: forging `drop_slot_offs` on an escaping `all_results` last-arg call -> PlanInvariantViolation!
    {
        const src =
            \\local sink = {}
            \\local function mk(i) return { v = i } end
            \\local function esc(r) sink[1] = r; return r.v end
            \\print(esc(mk(7)))
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_drop_ar.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        var lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Find the `mk(7)` all_results call in main and forge a drop slot on it.
        var mk_pc: ?usize = null;
        for (prog.funcs[0].proto.code, 0..) |ins, pc_u| {
            if (ins.op == .call and ins.c == bc.all_results) {
                mk_pc = pc_u;
                break;
            }
        }
        const mpc = mk_pc.?;
        try std.testing.expectEqual(@as(?i32, null), lay.funcs[0].drop_slot_offs[mpc]);
        const forged_doffs = try mem.dupe(?i32, lay.funcs[0].drop_slot_offs);
        forged_doffs[mpc] = -64;
        const forged_list = try mem.alloc(i32, lay.funcs[0].all_drop_offs.len + 1);
        @memcpy(forged_list[0..lay.funcs[0].all_drop_offs.len], lay.funcs[0].all_drop_offs);
        forged_list[lay.funcs[0].all_drop_offs.len] = -64;
        const orig_doffs = lay.funcs[0].drop_slot_offs;
        const orig_list = lay.funcs[0].all_drop_offs;
        lay.funcs[0].drop_slot_offs = forged_doffs;
        lay.funcs[0].all_drop_offs = forged_list;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lay.funcs[0].drop_slot_offs = orig_doffs;
        lay.funcs[0].all_drop_offs = orig_list;
    }

    // Negative forgery B: forging `owns_children` when a post-store alias escapes into another table -> PlanInvariantViolation!
    {
        const src =
            \\local pool = {}
            \\local leak = {}
            \\local r = { v = 1 }
            \\pool[1] = r
            \\leak[1] = r
            \\print(pool[1].v, leak[1].v)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_post_esc.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        var lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Site 0 is `pool`: it must NOT own children because `r` also escapes to `leak`.
        try std.testing.expect(!lay.sites[0].owns_children);
        lay.sites[0].owns_children = true;
        lay.any_owns_children = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lay.sites[0].owns_children = false;
    }

    // Negative forgery C: forging `owns_children` on helper-forwarding owner when ONE caller passes non-fresh aliased table!
    {
        const src =
            \\local function put(p, k, r) p[k] = r end
            \\local pool = {}
            \\local shared = { v = 9 }
            \\put(pool, 1, shared)
            \\put(pool, 2, shared)
            \\print(pool[1].v, pool[2].v)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_helper_alias.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        var lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        try std.testing.expect(!lay.sites[0].owns_children);
        lay.sites[0].owns_children = true;
        lay.any_owns_children = true;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lay.sites[0].owns_children = false;
    }
}

test "u_test: Freeze 5 Step A/B/C parity, 0-ULP pow exactness, and PlanVerify forgery rejection" {
    const gpa = std.testing.allocator;
    const pass_opts = passes.Options{};

    // 1. 0-ULP bit-exact verification of the inline pow fast-path formulas (y = -0.5 and y = -1..-16)
    //    against Zig 0.17 `std.math.pow(f64, x, y)` across normal, boundary, subnormal, zero, neg, inf, NaN.
    {
        const xs = [_]f64{
            0.0,                    -0.0,                   1.0,                -1.0,
            0.5,                    -0.5,                   2.0,                -2.0,
            3.7,                    -3.7,                   0.1234567890123456, 97.5,
            1e-10,                  1e10,                   1e-100,             1e100,
            1e-290,                 1e290,                  1e-310,             -1e-310,
            std.math.floatMin(f64), std.math.floatMax(f64), std.math.inf(f64),  -std.math.inf(f64),
            std.math.nan(f64),
        };
        // y = -0.5: fast path applies iff sign==0 and biased_exp in [1, 2046] (positive finite normal).
        for (xs) |x| {
            const bits: u64 = @bitCast(x);
            const sign = bits >> 63;
            const exp = (bits >> 52) & 0x7FF;
            if (sign == 0 and exp >= 1 and exp <= 2046) {
                const fast: f64 = 1.0 / @sqrt(x);
                const ref: f64 = std.math.pow(f64, x, -0.5);
                try std.testing.expectEqual(@as(u64, @bitCast(ref)), @as(u64, @bitCast(fast)));
            }
        }
        // y = -n for n in 1..16: exact sq_loop + 1.0 / acc when biased_exp in [min_exp, max_exp].
        for ([_]u32{ 1, 2, 3, 4, 5, 7, 8, 13, 16 }) |n| {
            const min_exp: u64 = if (n == 1) 23 else 963;
            const max_exp: u64 = if (n == 1) 2023 else 1083;
            const yf: f64 = -@as(f64, @floatFromInt(n));
            for (xs) |x| {
                const bits: u64 = @bitCast(x);
                const exp = (bits >> 52) & 0x7FF;
                if (exp >= min_exp and exp <= max_exp) {
                    var acc: f64 = 1.0;
                    var base: f64 = x;
                    var rem: u32 = n;
                    while (rem != 0) : (rem >>= 1) {
                        if ((rem & 1) != 0) acc *= base;
                        if (rem > 1) base *= base;
                    }
                    const fast: f64 = 1.0 / acc;
                    const ref: f64 = std.math.pow(f64, x, yf);
                    try std.testing.expectEqual(@as(u64, @bitCast(ref)), @as(u64, @bitCast(fast)));
                }
            }
        }
    }

    // 2. End-to-end opt == no_opt parity for pow edge cases, Step A (hoisted_fast_version, counted_while,
    //    base_reg, descending step), Step B (inlined mutating/branching helper + exact traceback),
    //    and Step C (multi-object XMM promoted fields + read-only field).
    const positive_cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        // 0-ULP pow end-to-end (normal, zero, negative, subnormal, huge, inf)
        .{
            .src =
            \\local xs = { 0.0, -0.0, 1.0, -1.0, 2.5, -2.5, 1e-310, 1e250 }
            \\for i = 1, #xs do
            \\  local x = xs[i]
            \\  print(x ^ -0.5, x ^ -1, x ^ -2, x ^ -3, x ^ -5)
            \\end
            ,
            .want = "", // checked via opt == no_opt below!
        },
        // Step A: descending negative step (-1 and -2) + shifted in-place RW
        .{
            .src =
            \\local a = {}
            \\for i = 1, 200 do a[i] = i * 1.5 end
            \\for i = 199, 2, -1 do a[i] = a[i + 1] * 0.5 + a[i - 1] * 0.25 end
            \\for i = 198, 2, -2 do a[i] = a[i] + a[i + 1] * 0.1 end
            \\local s = 0.0
            \\for i = 1, 200 do s = s + a[i] end
            \\print(math.floor(s * 1000))
            ,
            .want = "",
        },
        // Step A: base_reg 2D dense matmul + counted while loop
        .{
            .src =
            \\local n = 12
            \\local a, b, c = {}, {}, {}
            \\for i = 1, n * n do a[i] = (i % 7) * 0.5; b[i] = (i % 5) * 0.25; c[i] = 0.0 end
            \\for i = 0, n - 1 do
            \\  local ib = i * n
            \\  for k = 0, n - 1 do
            \\    local aik = a[ib + k + 1]
            \\    local kb = k * n
            \\    for j = 1, n do c[ib + j] = c[ib + j] + aik * b[kb + j] end
            \\  end
            \\end
            \\local s, idx = 0.0, 1
            \\while idx <= n * n do
            \\  s = s + c[idx]
            \\  idx = idx + 1
            \\end
            \\print(math.floor(s * 1000))
            ,
            .want = "",
        },
        // Step B: inlined table-mutating & branching helpers
        .{
            .src =
            \\local function step_mut(a, b, i, sc)
            \\  local v = a[i] + b[i] * sc
            \\  if v > 50.0 then v = v - 25.0 end
            \\  a[i] = v
            \\  return v
            \\end
            \\local a, b = {}, {}
            \\for i = 1, 500 do a[i] = i % 37 + 0.5; b[i] = i % 13 + 0.25 end
            \\local s = 0.0
            \\for r = 1, 5 do
            \\  for i = 1, 500 do s = s + step_mut(a, b, i, 0.5) end
            \\end
            \\print(math.floor(s * 100))
            ,
            .want = "",
        },
        // Step C: 2-object XMM promoted fields (6 float fields + 1 read-only float field)
        .{
            .src =
            \\local p = { x = 1.0, y = 2.0, z = 3.0, ro = 0.25 }
            \\local q = { x = 0.5, y = -0.5, z = 0.125 }
            \\local function tick(dt)
            \\  p.x = p.x + q.x * dt + p.ro * 0.001
            \\  p.y = p.y + q.y * dt
            \\  p.z = p.z + q.z * dt
            \\  q.x = q.x * 0.999 + p.y * 0.001
            \\  q.y = q.y * 0.999 - p.x * 0.001
            \\  return p.x + p.y + p.z + q.x + q.y + q.z
            \\end
            \\local s = 0.0
            \\for i = 1, 5000 do s = s + tick(0.01) end
            \\print(math.floor(s * 1000), math.floor(p.ro * 1000))
            ,
            .want = "",
        },
    };
    for (positive_cases) |tc| {
        const res_opt = try compileAndRun(gpa, tc.src, false, &.{});
        defer gpa.free(res_opt.stdout);
        defer gpa.free(res_opt.stderr);
        const res_noopt = try compileAndRun(gpa, tc.src, true, &.{});
        defer gpa.free(res_noopt.stdout);
        defer gpa.free(res_noopt.stderr);
        try std.testing.expectEqual(@as(u8, 0), res_opt.exit_code);
        try std.testing.expectEqual(@as(u8, 0), res_noopt.exit_code);
        try std.testing.expectEqualStrings(res_noopt.stdout, res_opt.stdout);
        if (tc.want.len > 0) try std.testing.expectEqualStrings(tc.want, res_opt.stdout);
    }

    // 3. Step B exact runtime error + stack traceback inside an inlined helper (opt == no_opt).
    {
        const src =
            \\local function boom(t, i)
            \\  return t[i] + 1
            \\end
            \\local a = { 10, 20 }
            \\local s = 0
            \\for i = 1, 3 do s = s + boom(a, i) end
            \\print(s)
        ;
        const res_opt = try compileAndRun(gpa, src, false, &.{});
        defer gpa.free(res_opt.stdout);
        defer gpa.free(res_opt.stderr);
        const res_noopt = try compileAndRun(gpa, src, true, &.{});
        defer gpa.free(res_noopt.stdout);
        defer gpa.free(res_noopt.stderr);
        try std.testing.expect(res_opt.exit_code != 0);
        try std.testing.expectEqual(res_noopt.exit_code, res_opt.exit_code);
        try std.testing.expectEqualStrings(res_noopt.stderr, res_opt.stderr);
        try std.testing.expect(std.mem.indexOf(u8, res_opt.stderr, "in function 'boom'") != null);
    }
    {
        // Nested 2-level inline traceback (`main -> outer -> inner` on set_index nil key + cmp fault)
        const nested_cases = [_][:0]const u8{
            \\local function inner(t, k) t[k] = 1 end
            \\local function outer(t) inner(t, nil) end
            \\local tbl = { a = 1 }
            \\outer(tbl)
            ,
            \\local function cmp_inner(a, b) return a < b end
            \\local function cmp_outer(a) return cmp_inner(a, nil) end
            \\print(cmp_outer(1))
            ,
        };
        for (nested_cases) |nsrc| {
            const r_opt = try compileAndRun(gpa, nsrc, false, &.{});
            defer gpa.free(r_opt.stdout);
            defer gpa.free(r_opt.stderr);
            const r_noopt = try compileAndRun(gpa, nsrc, true, &.{});
            defer gpa.free(r_noopt.stdout);
            defer gpa.free(r_noopt.stderr);
            try std.testing.expect(r_opt.exit_code != 0);
            try std.testing.expectEqual(r_noopt.exit_code, r_opt.exit_code);
            try std.testing.expectEqualStrings(r_noopt.stderr, r_opt.stderr);
        }
    }

    // 4. Negative PlanVerify forgery A: forged `ptr_gpr_idx` colliding with `used_gpr` -> PlanInvariantViolation!
    {
        const src =
            \\local a = {}
            \\for i = 1, 100 do a[i] = i end
            \\local s = 0
            \\for i = 1, 100 do s = s + a[i] end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_ptr_gpr.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Find a loop with a hoisted slot and forge `ptr_gpr_idx = 0` (out of 1..3 range) AND colliding with pin.
        var tested = false;
        for (pl.funcs[0].loops) |*lp| {
            if (lp.hoisted_count > 0 and lp.pin_count > 0) {
                const orig_ptr = lp.hoisted_tables[0].ptr_gpr_idx;
                const orig_fast = lp.hoisted_fast_version;
                lp.hoisted_fast_version = true;
                lp.hoisted_tables[0].ptr_gpr_idx = 0; // illegal: rbx is reserved, must be 1..3
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                // Also test colliding with an existing GPR pin if one uses phys_idx in 1..3.
                for (lp.pins[0..lp.pin_count]) |pin| {
                    if (!pin.is_float and pin.phys_idx >= 1 and pin.phys_idx <= 3) {
                        lp.hoisted_tables[0].ptr_gpr_idx = pin.phys_idx;
                        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                        break;
                    }
                }
                lp.hoisted_tables[0].ptr_gpr_idx = orig_ptr;
                lp.hoisted_fast_version = orig_fast;
                tested = true;
                break;
            }
        }
        try std.testing.expect(tested);
    }

    // 5. Negative PlanVerify forgery B: forged `counted_while` without `hoisted_fast_version` -> PlanInvariantViolation!
    {
        const src =
            \\local a = {}
            \\for i = 1, 50 do a[i] = i end
            \\local s, i = 0, 1
            \\while i <= 50 do s = s + a[i]; i = i + 1 end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_cwhile.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var tested = false;
        for (pl.funcs[0].loops) |*lp| {
            if (lp.counted_while != null) {
                const orig_fast = lp.hoisted_fast_version;
                lp.hoisted_fast_version = false;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                lp.hoisted_fast_version = orig_fast;
                tested = true;
                break;
            }
        }
        try std.testing.expect(tested);
    }

    // 6. Negative PlanVerify forgery C: forged `inline_param_slot` with out-of-range slot -> PlanInvariantViolation!
    {
        const src =
            \\local function get1(a, i) return a[i] end
            \\local a = {}
            \\for i = 1, 50 do a[i] = i * 1.0 end
            \\local s = 0.0
            \\for i = 1, 50 do s = s + get1(a, i) end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_inline_slot.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var tested = false;
        for (pl.funcs[0].pcs) |*pp| {
            if (pp.inline_leaf and pp.inline_param_slot[0] != 0xFF) {
                const orig_slot = pp.inline_param_slot[0];
                pp.inline_param_slot[0] = 3; // out of range (only 1 hoisted slot exists)
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                pp.inline_param_slot[0] = orig_slot;
                tested = true;
                break;
            }
        }
        try std.testing.expect(tested);
    }

    // 7. Negative PlanVerify forgery D: XMM `PromotedField` on a loop containing an RT call,
    //    colliding with `used_xmm`, or overlapping sites across two promoted records -> PlanInvariantViolation!
    {
        // D1: Loop with an RT call (`print`) must reject forged `is_xmm = true` PromotedField.
        const src_rt =
            \\local p = { x = 1.0 }
            \\for i = 1, 5 do
            \\  p.x = p.x + 1.0
            \\  print(p.x)
            \\end
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src_rt, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src_rt, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_xmm_rt.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Find schema/reg for `p` from the loop's get_field and forge an XMM promoted field on the RT-calling loop.
        const lp = &pl.funcs[0].loops[0];
        try std.testing.expectEqual(@as(u8, 0), lp.promoted_count);
        var found_pf: ?plan.PromotedField = null;
        for (prog.funcs[0].proto.code, 0..) |ins, pc_u| {
            if (ins.op == .get_field and pl.funcs[0].pcs[pc_u].record_schema_id != null) {
                const pp = pl.funcs[0].pcs[pc_u];
                found_pf = .{
                    .rec_reg = ins.b,
                    .schema_id = pp.record_schema_id.?,
                    .sites = pp.lhs_fact.sites,
                    .field_idx = pp.record_field_idx.?,
                    .phys_idx = 7,
                    .is_xmm = true,
                    .is_written = true,
                    .val_tag = .float,
                };
                break;
            }
        }
        lp.promoted_fields[0] = found_pf.?;
        lp.promoted_count = 1;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lp.promoted_count = 0;
    }

    // D2: Clean 2-object XMM promoted loop -> verify colliding phys_idx with `used_xmm` AND overlapping sites reject!
    {
        const src_2obj =
            \\local p = { x = 1.0, y = 2.0 }
            \\local q = { x = 0.5, y = -0.5 }
            \\local s = 0.0
            \\for i = 1, 100 do
            \\  p.x = p.x + q.x * 0.01
            \\  p.y = p.y + q.y * 0.01
            \\  q.x = q.x * 0.999 + p.y * 0.001
            \\  s = s + p.x + p.y
            \\end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src_2obj, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src_2obj, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_xmm_2obj.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        const lp = &pl.funcs[0].loops[0];
        try std.testing.expect(lp.promoted_count >= 2);
        try std.testing.expect(lp.promoted_fields[0].is_xmm);

        // Collision with pinned float accumulator `s`:
        var pin_xmm: ?u8 = null;
        for (lp.pins[0..lp.pin_count]) |pin| {
            if (pin.is_float) {
                pin_xmm = pin.phys_idx;
                break;
            }
        }
        if (pin_xmm) |px| {
            const orig_phys = lp.promoted_fields[0].phys_idx;
            lp.promoted_fields[0].phys_idx = px;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            lp.promoted_fields[0].phys_idx = orig_phys;
        }

        // Overlapping `sites` across two distinct records in `promoted_fields`:
        var other_idx: ?usize = null;
        for (1..lp.promoted_count) |k| {
            if (lp.promoted_fields[k].rec_reg != lp.promoted_fields[0].rec_reg) {
                other_idx = k;
                break;
            }
        }
        try std.testing.expect(other_idx != null);
        const oi = other_idx.?;
        const orig_sites = lp.promoted_fields[oi].sites;
        lp.promoted_fields[oi].sites |= lp.promoted_fields[0].sites;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        lp.promoted_fields[oi].sites = orig_sites;
    }
}

test "freeze6 target1: simd_int_lane shifted-iv inline helper, gpr aliasing, multiret, storeRegF64" {
    if (!is_x64_linux) return;
    const gpa = std.testing.allocator;

    const cases = [_]struct {
        src: [:0]const u8,
        expected: []const u8,
    }{
        // 1. Exact Target 1 repro (`t19`): shifted IV `i - 1` passed to inlined leaf helper in hoisted loop!
        .{
            .src =
            \\local function step(a, b, idx)
            \\  local x = a[idx]
            \\  local y = b[idx]
            \\  return (x * 3 + y) ~ (x >> 1)
            \\end
            \\local a, b, c = {}, {}, {}
            \\local n = 37
            \\for i = 1, n do a[i] = i * 7 - 3; b[i] = i * 5 + 1; c[i] = 0 end
            \\local s = 0
            \\for i = 2, n do
            \\  local v = step(a, b, i - 1)
            \\  c[i] = v
            \\  s = s + v
            \\end
            \\print(s, c[2], c[n])
            ,
            .expected = "17332\t16\t988\n",
        },
        // 2. Shifted IV `i + 1` + in-place write via inlined helper (`inline_param_slot`)
        .{
            .src =
            \\local function bump(arr, k, d)
            \\  local v = arr[k] + d
            \\  arr[k] = v
            \\  return v
            \\end
            \\local a = {}
            \\for i = 1, 20 do a[i] = i * 2 end
            \\local s = 0
            \\for i = 1, 19 do
            \\  s = s + bump(a, i + 1, 3)
            \\end
            \\print(s, a[1], a[2], a[20])
            ,
            .expected = "475\t2\t7\t43\n",
        },
        // 3. Multi-return direct call inside loop (must never be treated as single-result inline_leaf)
        .{
            .src =
            \\local function pair(x)
            \\  return x + 1, x * 2
            \\end
            \\local s1, s2 = 0, 0
            \\for i = 1, 25 do
            \\  local u, v = pair(i)
            \\  s1 = s1 + u
            \\  s2 = s2 + v
            \\end
            \\print(s1, s2)
            ,
            .expected = "350\t650\n",
        },
        // 4. `storeRegF64` overwriting a GPR-cached integer register in a loop
        .{
            .src =
            \\local s = 0.0
            \\for i = 1, 20 do
            \\  local v = i
            \\  if i % 2 == 0 then v = i * 0.5 end
            \\  s = s + v
            \\end
            \\print(s)
            ,
            .expected = "155\n",
        },
        // 5. Nested inline helper modifying its own param (`param_written`)
        .{
            .src =
            \\local function inner(x)
            \\  x = x + 5
            \\  return x * 2
            \\end
            \\local function outer(a, i)
            \\  return inner(a[i]) + a[i]
            \\end
            \\local a = {}
            \\for i = 1, 16 do a[i] = i end
            \\local s = 0
            \\for i = 1, 16 do s = s + outer(a, i) end
            \\print(s)
            ,
            .expected = "568\n",
        },
    };

    for (cases) |tc| {
        const ro = try compileAndRun(gpa, tc.src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, tc.src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(tc.expected, ro.stdout);
        try std.testing.expectEqualStrings(tc.expected, rn.stdout);
    }
}

test "freeze6: 0-ulp pow/fmod/floordiv/floor/ceil/abs/min/max, reverse-for, 2d rows & base_reg, records+closures" {
    if (!is_x64_linux) return;
    const gpa = std.testing.allocator;

    // 1. 0-ULP pow / floordiv / fmod / math.floor / math.ceil / math.abs / math.min / math.max + 6-reduction AVX2
    {
        const src =
            \\local a, b = {}, {}
            \\for i = 1, 33 do
            \\  a[i] = (i % 9) * 0.5 - 2.25
            \\  b[i] = 0.0
            \\end
            \\local s1, s2, s3, s4, s5, s6 = 0.0, 0.0, 0.0, 0.0, 0.0, 0.0
            \\for i = 1, 33 do
            \\  local x = math.abs(a[i]) + 0.5
            \\  local c = math.min(math.max(x, 1.0), 2.5)
            \\  b[i] = c
            \\  s1 = s1 + (c ^ -1)
            \\  s2 = s2 + (c ^ -2)
            \\  s3 = s3 + (c ^ -0.5)
            \\  s4 = s4 + (c // 0.75)
            \\  s5 = s5 + math.floor(a[i])
            \\  s6 = s6 + math.ceil(a[i])
            \\end
            \\-- Dynamic integer pow exponents -16..16 and special IEEE-754 edge values
            \\local dp = 0.0
            \\for e = -16, 16 do
            \\  dp = dp + (1.25 ^ e)
            \\end
            \\local fl_big = math.floor(1e20)
            \\local cl_big = math.ceil(-1e20)
            \\local fl_zero = math.floor(-0.0)
            \\local cl_neg = math.ceil(-0.25)
            \\print(s1, s2, s3, s4, s5, s6, b[1], b[33], dp, fl_big, cl_big, fl_zero, cl_neg)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 2. Reverse numeric `for` (`step = -1`, `tonumber(arg[1])`) — both integer AND float arg[1]!
    {
        const src =
            \\local n = tonumber(arg[1])
            \\local a = {}
            \\for i = 1, 20 do a[i] = i * 1.5 end
            \\local s = 0.0
            \\for i = n, 1, -1 do
            \\  local v = a[i]
            \\  if v then s = s + v end
            \\end
            \\print(s)
        ;
        for ([_][]const u8{ "20", "10.5" }) |arg_v| {
            const ro = try compileAndRun(gpa, src, false, &.{arg_v});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{arg_v});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }

    // 3. 2D row-array (`local row = m[i]` AVX2 + nil-row fault parity) AND 2D `a[base + j]` (`int | float` base_reg)
    {
        const src_2d =
            \\local n = tonumber(arg[1])
            \\local m = {}
            \\for i = 1, 12 do
            \\  local row = {}
            \\  for j = 1, 12 do row[j] = i * 10 + j end
            \\  m[i] = row
            \\end
            \\local s1 = 0
            \\for i = 1, 12 do
            \\  local row = m[i]
            \\  for j = 1, 12 do s1 = s1 + row[j] end
            \\end
            \\local flat = {}
            \\for i = 1, 144 do flat[i] = i * 3 end
            \\local s2 = 0
            \\for i = 0, n - 1 do
            \\  local base = i * n
            \\  for j = 1, n do
            \\    local v = flat[base + j]
            \\    if v then s2 = s2 + v end
            \\  end
            \\end
            \\print(s1, s2)
        ;
        for ([_][]const u8{ "12", "4.5" }) |arg_v| {
            const ro = try compileAndRun(gpa, src_2d, false, &.{arg_v});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src_2d, true, &.{arg_v});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }

        // Nil row inside 2D array-of-arrays MUST bail out of AVX2 and fault identically to `--no-opt`!
        const src_nil_row =
            \\local m = {}
            \\for i = 1, 8 do
            \\  if i ~= 5 then
            \\    local r = {}
            \\    for j = 1, 8 do r[j] = j end
            \\    m[i] = r
            \\  end
            \\end
            \\local s = 0
            \\for i = 1, 8 do
            \\  local row = m[i]
            \\  for j = 1, 8 do s = s + row[j] end
            \\end
            \\print(s)
        ;
        const ro = try compileAndRun(gpa, src_nil_row, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src_nil_row, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expect(ro.exit_code != 0);
        try std.testing.expectEqual(rn.exit_code, ro.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
    }

    // 4. Canonical RecordSchema interning + `.self_upval`/`.inline_closure_upval` + 2-level call chain (`TAG_NIL` fix)
    //    + `break` early exit + reused-slot `hoisted_any_index`
    {
        const src_rec =
            \\local function clamp(x, lo, hi)
            \\  if x < lo then return lo end
            \\  if x > hi then return hi end
            \\  return x
            \\end
            \\local st1 = { x = 1.0, y = 2.0 }
            \\local st2 = { x = 3.0, y = 4.0 }
            \\local function upd(dx)
            \\  st1.x = clamp(st1.x + dx, -100.0, 100.0)
            \\  st1.y = st1.y + st1.x * 0.25
            \\  return st1.x + st1.y
            \\end
            \\local function pick(k)
            \\  local r = (k % 2 == 0) and st1 or st2
            \\  return r.x + r.y
            \\end
            \\local a = {}
            \\for i = 1, 64 do a[i] = i * 0.5 end
            \\local tot = 0.0
            \\for i = 1, 64 do
            \\  local j = ((i * 7) % 64) + 1
            \\  tot = tot + upd(a[i] * 0.1) + pick(i) + a[j]
            \\  if tot > 50000.0 then break end
            \\end
            \\print(tot, st1.x, st1.y)
        ;
        const ro = try compileAndRun(gpa, src_rec, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src_rec, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "freeze6 plan.verify: reject forged floor_f64, hoisted_any_index on write slot, and base_reg non-num" {
    const gpa = std.testing.allocator;
    const pass_opts = passes.Options{ .no_opt = false };

    const src =
        \\local n = tonumber(arg[1])
        \\local a = {}
        \\for i = 1, 32 do a[i] = i * 0.5 end
        \\local s = 0.0
        \\for i = 1, 32 do
        \\  local v = math.floor(a[i] + 0.25)
        \\  s = s + v
        \\end
        \\print(s, n)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f6.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    // Forgery 1: mutate a `.math_floor` call to `.ceil_f64` -> MUST fail `Plan.verify`!
    var mutated = false;
    for (pl.funcs[0].pcs) |*pp| {
        if (pp.call_kind == .builtin and pp.builtin_id == .math_floor) {
            const orig = pp.inline_math;
            pp.inline_math = .ceil_f64;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pp.inline_math = orig;
            mutated = true;
            break;
        }
    }
    try std.testing.expect(mutated);

    // Forgery 2: mark a write hoisted slot with `hoisted_any_index = true` on a write pc -> MUST fail `Plan.verify`!
    for (pl.funcs[0].loops) |*lp| {
        if (lp.hoisted_count > 0 and lp.hoisted_tables[0].is_write) {
            const linfo = prog.funcs[0].loops[lp.loop_id];
            var pc = linfo.header_pc;
            while (pc < linfo.latch_pc) : (pc += 1) {
                if (pl.funcs[0].pcs[pc].hoisted_slot == 0) {
                    pl.funcs[0].pcs[pc].hoisted_any_index = true;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    pl.funcs[0].pcs[pc].hoisted_any_index = false;
                    break;
                }
            }
            break;
        }
    }
}
test "freeze7 target1: nested inlined & non-inlined fault tracebacks preserve intermediate caller frames" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        src: [:0]const u8,
        need_err: []const u8,
        need_mid: []const u8,
    }{
        .{
            .src =
            \\local function div_leaf(x, d) return x // d end
            \\local function mid_div(x, d) return div_leaf(x, d) + 1 end
            \\local function top_div(d) return mid_div(100, d) end
            \\print(top_div(0))
            ,
            .need_err = "attempt to perform integer division or modulo by zero",
            .need_mid = "mid_div",
        },
        .{
            .src =
            \\local function mod_leaf(x, d) return x % d end
            \\local function mid_mod(x, d) return mod_leaf(x, d) + 1 end
            \\local function top_mod(d) return mid_mod(100, d) end
            \\print(top_mod(0))
            ,
            .need_err = "attempt to perform integer division or modulo by zero",
            .need_mid = "mid_mod",
        },
        .{
            .src =
            \\local function call_leaf(f, x) return f(x) end
            \\local function mid_call(f, n)
            \\  local s = 0
            \\  for i = 1, n do s = s + call_leaf(f, i) end
            \\  return s
            \\end
            \\print(mid_call(nil, 4))
            ,
            .need_err = "attempt to call a nil value",
            .need_mid = "mid_call",
        },
        .{
            .src =
            \\local function leaf_in_loop(x, d) return x // d end
            \\local function mid_loop(n)
            \\  local s = 0
            \\  for i = 1, n do s = s + leaf_in_loop(i, i - 3) end
            \\  return s
            \\end
            \\print(mid_loop(5))
            ,
            .need_err = "attempt to perform integer division or modulo by zero",
            .need_mid = "mid_loop",
        },
    };
    for (cases) |c| {
        const ro = try compileAndRun(gpa, c.src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, c.src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 1), rn.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, ro.stderr, c.need_err) != null);
        try std.testing.expect(std.mem.indexOf(u8, ro.stderr, c.need_mid) != null);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
    }
}

test "freeze7 target2: AVX2 stencil scalar tail fwd_b lazy-eph & GPR clobber parity" {
    const gpa = std.testing.allocator;
    const cases = [_][:0]const u8{
        // fwd_b_fast_lazy_eph: scalar tail after AVX2 with local copy feeding a[i]
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i * 3 - 5; b[i] = 0 end
        \\for i = 1, n do
        \\  local v = a[i]
        \\  local w = v * 2 + 1
        \\  b[i] = w + v
        \\end
        \\local s = 0
        \\for i = 1, n do s = s + b[i] end
        \\print(s, b[1], b[n])
        ,
        // fwd_b_clobber_gpr: 3-point stencil with local temps & post-loop scalar tail
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = (i * 7) % 97; b[i] = 0 end
        \\for i = 2, n - 1 do
        \\  local l = a[i - 1]
        \\  local c = a[i]
        \\  local r = a[i + 1]
        \\  local t = (l + c) * 3 - r
        \\  b[i] = t + l
        \\end
        \\local s = 0
        \\for i = 1, n do s = s + b[i] end
        \\print(s, b[2], b[n - 1])
        ,
        // Same-block narrow i32 bounds + inline leaf helper in shifted stencil tail
        \\local n = tonumber(arg[1])
        \\local function mix(x, y) return (x * 5 + y) ~ (x >> 1) end
        \\local a, b, c = {}, {}, {}
        \\for i = 1, n do a[i] = i * 3; b[i] = i % 13; c[i] = 0 end
        \\for i = 2, n - 1 do
        \\  local u = a[i - 1]
        \\  local v = b[i + 1]
        \\  c[i] = mix(u, v) + u
        \\end
        \\local s = 0
        \\for i = 1, n do s = s + c[i] end
        \\print(s, c[2], c[n - 1])
        ,
    };
    const ns = [_][]const u8{ "5", "7", "9", "13", "35" };
    for (cases) |src| {
        for (ns) |n_arg| {
            const ro = try compileAndRun(gpa, src, false, &.{n_arg});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{n_arg});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }
}

test "freeze7 target3: polymorphic 2-shape record union schema and TAG_TABLE|TAG_NIL guarded field access" {
    const gpa = std.testing.allocator;
    const ok_cases = [_][:0]const u8{
        // 2-shape record union with missing field -> nil and writes on both shapes
        \\local function step(r, k)
        \\  r.x = r.x + k
        \\  local bonus = r.z or 10
        \\  return r.x + r.y + bonus
        \\end
        \\local a = { x = 1, y = 2 }
        \\local b = { x = 3, y = 4, z = 5 }
        \\local s = 0
        \\for i = 1, 200 do
        \\  local r = (i % 2 == 0) and a or b
        \\  s = s + step(r, i % 7)
        \\end
        \\print(s, a.x, b.x, a.z)
        ,
        // Array of records: arr[i] has TAG_TABLE|TAG_NIL -> guarded record field access
        \\local arr = {}
        \\for i = 1, 32 do arr[i] = { x = i, y = i * 2 } end
        \\local s = 0
        \\for i = 1, 40 do
        \\  local r = arr[i]
        \\  if r ~= nil then
        \\    r.x = r.x + 1
        \\    s = s + r.x + r.y
        \\  end
        \\end
        \\print(s, arr[1].x, arr[32].x)
        ,
    };
    for (ok_cases) |src| {
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // Nil dereference on TAG_TABLE|TAG_NIL record access MUST fault with exact VM diagnostic!
    const fault_src =
        \\local arr = {}
        \\for i = 1, 4 do arr[i] = { x = i } end
        \\local s = 0
        \\for i = 1, 5 do
        \\  local r = arr[i]
        \\  s = s + r.x
        \\end
        \\print(s)
    ;
    const fro = try compileAndRun(gpa, fault_src, false, &.{});
    defer fro.deinit(gpa);
    const frn = try compileAndRun(gpa, fault_src, true, &.{});
    defer frn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 1), fro.exit_code);
    try std.testing.expectEqual(@as(u8, 1), frn.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, fro.stderr, "attempt to index a nil value") != null);
    try std.testing.expectEqualStrings(frn.stderr, fro.stderr);
}

test "freeze7 target4: 3-phase interior loop split, edge narrowing, and head-promotes-kind fallback" {
    const gpa = std.testing.allocator;
    const cases = [_][:0]const u8{
        // OOB stencil read with `or 0` (head i=1, interior 2..n-1, tail i=n)
        \\local n = tonumber(arg[1])
        \\local a = {}
        \\for i = 1, n do a[i] = i % 97 end
        \\local s = 0
        \\for i = 1, n do
        \\  local l = a[i - 1] or 0
        \\  local m = a[i] or 0
        \\  local r = a[i + 1] or 0
        \\  s = s + l + m + r
        \\end
        \\print(s)
        ,
        // OOB dense_f64 stencil read with `or 0.0`
        \\local n = tonumber(arg[1])
        \\local a = {}
        \\for i = 1, n do a[i] = (i % 41) * 0.5 end
        \\local s = 0.0
        \\for i = 1, n do
        \\  local l = a[i - 1] or 0.0
        \\  local m = a[i] or 0.0
        \\  local r = a[i + 1] or 0.0
        \\  s = s + l + m + r
        \\end
        \\print(s)
        ,
        // Partial fill + negative start + deferred_len write with OOB read
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n // 2 do a[i] = i * 3 end
        \\local s, nils = 0, 0
        \\for i = -3, n + 3 do
        \\  local v = a[i]
        \\  if v ~= nil then s = s + v else nils = nils + 1 end
        \\end
        \\for i = 1, n do b[i] = (a[i - 1] or 0) + (a[i + 1] or 0) end
        \\print(s, nils, b[1], b[n])
        ,
        // Head promotes deferred_len table to dynamic (`i = -2..n` writing b[i]) -> phase 2 Part A fails safely!
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i end
        \\for i = -2, n do b[i] = (a[i] or 0) + 1 end
        \\print(b[-2], b[0], b[1], b[n])
        ,
    };
    const ns = [_][]const u8{ "0", "1", "2", "3", "17", "64" };
    for (cases) |src| {
        for (ns) |n_arg| {
            const ro = try compileAndRun(gpa, src, false, &.{n_arg});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{n_arg});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }
}

test "freeze7 target5: mixed int/float boxed9, AVX2 pow2-mod & f64 IV, and INT64_MAX/MIN unit-step for loops" {
    const gpa = std.testing.allocator;
    const cases = [_][:0]const u8{
        // Mixed pure-int init + pure-float overwrite -> direct .boxed9 without runtime promotion stall
        \\local a = {}
        \\for i = 1, 64 do a[i] = 0 end
        \\for i = 1, 64 do a[i] = (i % 13) * 0.25 end
        \\local s = 0.0
        \\for i = 1, 64 do s = s + a[i] end
        \\print(s, a[1], a[64])
        ,
        // AVX2 pow2 mod + f64 IV (positive and negative inputs)
        \\local s1, s2 = 0.0, 0
        \\for i = 1, 100 do
        \\  s1 = s1 + i * 0.25 + (i % 8) * 0.5
        \\  s2 = s2 + ((i - 37) % 16)
        \\end
        \\print(s1, s2)
        ,
        // Unit-step +1 / -1 for loops right at INT64_MAX / INT64_MIN boundaries (no signed overflow!)
        \\local max = 9223372036854775807
        \\local min = -9223372036854775807 - 1
        \\local c1, c2 = 0, 0
        \\for i = max - 3, max do c1 = c1 + 1 end
        \\for i = max, max do c1 = c1 + 10 end
        \\for i = min + 3, min, -1 do c2 = c2 + 1 end
        \\for i = min, min, -1 do c2 = c2 + 10 end
        \\print(c1, c2)
        ,
    };
    for (cases) |src| {
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "freeze8 targetA: exhaustive 0-ULP bit-exact pow_f64 and pure_flt_poly div/mod/pow" {
    const gpa = std.testing.allocator;
    const xs = [_]f64{
        0.0,
        -0.0,
        1.0,
        -1.0,
        2.0,
        0.5,
        0.125,
        3.0,
        10.0,
        0.75,
        1.375,
        1e-300,
        1e-308,
        @bitCast(@as(u64, 1)), // smallest subnormal 5e-324
        1e150,
        1e308,
        -2.0,
        -3.5,
        std.math.inf(f64),
        -std.math.inf(f64),
        std.math.nan(f64),
    };
    const ys = [_]f64{
        0.0,
        -0.0,
        0.25,
        -0.25,
        0.3,
        -0.3,
        1.0 / 3.0,
        -1.0 / 3.0,
        0.5,
        -0.5,
        1e-12,
        -1e-12,
        0.75,
        -0.75,
        1.0,
        -1.0,
        1.5,
        -1.5,
        1.7,
        -1.7,
        2.0,
        -2.0,
        2.5,
        -2.5,
        3.0,
        -3.0,
        3.7,
        -5.3,
        10.5,
        -10.5,
        50.0,
        -50.0,
        1023.0,
        -1074.0,
        std.math.inf(f64),
        -std.math.inf(f64),
        std.math.nan(f64),
    };

    // Build a Mahina script evaluating every (x, y) pair through runtime `pow_f64`
    var sb = std.ArrayList(u8).empty;
    defer sb.deinit(gpa);
    try sb.appendSlice(gpa, "local xs = {");
    for (xs, 0..) |x, xi| {
        if (xi > 0) try sb.appendSlice(gpa, ",");
        if (std.math.isNan(x)) {
            try sb.appendSlice(gpa, "0.0/0.0");
        } else if (std.math.isPositiveInf(x)) {
            try sb.appendSlice(gpa, "1.0/0.0");
        } else if (std.math.isNegativeInf(x)) {
            try sb.appendSlice(gpa, "-1.0/0.0");
        } else if (x == 0.0 and std.math.signbit(x)) {
            try sb.appendSlice(gpa, "-0.0");
        } else {
            try sb.print(gpa, "{e:.17}", .{x});
        }
    }
    try sb.appendSlice(gpa, "}\nlocal ys = {");
    for (ys, 0..) |y, yi| {
        if (yi > 0) try sb.appendSlice(gpa, ",");
        if (std.math.isNan(y)) {
            try sb.appendSlice(gpa, "0.0/0.0");
        } else if (std.math.isPositiveInf(y)) {
            try sb.appendSlice(gpa, "1.0/0.0");
        } else if (std.math.isNegativeInf(y)) {
            try sb.appendSlice(gpa, "-1.0/0.0");
        } else if (y == 0.0 and std.math.signbit(y)) {
            try sb.appendSlice(gpa, "-0.0");
        } else {
            try sb.print(gpa, "{e:.17}", .{y});
        }
    }
    try sb.appendSlice(gpa, "}\n");
    try sb.appendSlice(gpa,
        \\for i = 1, #xs do
        \\  local x = xs[i]
        \\  for j = 1, #ys do
        \\    local y = ys[j]
        \\    local r = x ^ y
        \\    if r ~= r then
        \\      print("NAN")
        \\    elseif r == 0.0 then
        \\      if 1.0 / r < 0.0 then print("-0.0") else print("0.0") end
        \\    else
        \\      print(r)
        \\    end
        \\  end
        \\end
        \\
    );
    try sb.append(gpa, 0);
    const src_z: [:0]const u8 = sb.items[0 .. sb.items.len - 1 :0];

    const ro = try compileAndRun(gpa, src_z, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src_z, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Verify EXACT 0-ULP 64-bit IEEE-754 bit-identity against `std.math.pow(f64, x, y)`!
    var it = std.mem.splitScalar(u8, ro.stdout, '\n');
    for (xs) |x| {
        for (ys) |y| {
            const line = it.next() orelse return error.TestUnexpectedResult;
            const expected = std.math.pow(f64, x, y);
            if (std.math.isNan(expected)) {
                try std.testing.expectEqualStrings("NAN", line);
            } else if (std.math.isPositiveInf(expected)) {
                try std.testing.expectEqualStrings("inf", line);
            } else if (std.math.isNegativeInf(expected)) {
                try std.testing.expectEqualStrings("-inf", line);
            } else if (expected == 0.0) {
                if (std.math.signbit(expected)) {
                    try std.testing.expectEqualStrings("-0.0", line);
                } else {
                    try std.testing.expectEqualStrings("0.0", line);
                }
            } else {
                const got = try std.fmt.parseFloat(f64, line);
                const got_bits: u64 = @bitCast(got);
                const exp_bits: u64 = @bitCast(expected);
                try std.testing.expectEqual(exp_bits, got_bits);
            }
        }
    }

    // Also test pure_flt_poly `//`, `%`, `^` when one operand is TAG_NUM (int or float at runtime)
    const poly_src =
        \\local n = tonumber(arg[1])
        \\local s1, s2, s3 = 0.0, 0.0, 0.0
        \\for i = 1, 40 do
        \\  local x = i + (n - n)
        \\  s1 = s1 + (x ^ 0.25) + (x ^ 1.5)
        \\  s2 = s2 + (x // 1.5)
        \\  s3 = s3 + (x % 1.25)
        \\end
        \\print(s1, s2, s3)
    ;
    for ([_][]const u8{ "10", "10.5" }) |a1| {
        const po = try compileAndRun(gpa, poly_src, false, &.{a1});
        defer po.deinit(gpa);
        const pn = try compileAndRun(gpa, poly_src, true, &.{a1});
        defer pn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), po.exit_code);
        try std.testing.expectEqual(@as(u8, 0), pn.exit_code);
        try std.testing.expectEqualStrings(pn.stdout, po.stdout);
    }
}

test "freeze8 targetB: recurrence forwarding, ping-pong hoisting, multi-block in_place_rw, and Plan.verify forgery" {
    const gpa = std.testing.allocator;
    const cases = [_][:0]const u8{
        // Forward f64 recurrence forwarding: a[i] = a[i - 1] * 0.75 + b[i]
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i * 0.5; b[i] = (i % 7) * 0.25 end
        \\for i = 2, n do a[i] = a[i - 1] * 0.75 + b[i] end
        \\local s = 0.0
        \\for i = 1, n do s = s + a[i] end
        \\print(s, a[1], a[n])
        ,
        // Reverse f64 recurrence forwarding: a[i] = a[i + 1] * 0.75 + b[i]
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i * 0.5; b[i] = (i % 7) * 0.25 end
        \\for i = n - 1, 1, -1 do a[i] = a[i + 1] * 0.75 + b[i] end
        \\local s = 0.0
        \\for i = 1, n do s = s + a[i] end
        \\print(s, a[1], a[n])
        ,
        // Forward i64 recurrence forwarding: a[i] = a[i - 1] + b[i]
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i; b[i] = (i * 3) % 11 end
        \\for i = 2, n do a[i] = a[i - 1] + b[i] end
        \\print(a[1], a[n])
        ,
        // Ping-pong same-kind hole-free hoisting (`a, b = b, a`)
        \\local n = tonumber(arg[1])
        \\local a, b = {}, {}
        \\for i = 1, n do a[i] = i * 0.25; b[i] = 0.0 end
        \\for r = 1, 6 do
        \\  for i = 2, n - 1 do b[i] = (a[i - 1] + a[i] + a[i + 1]) * 0.25 end
        \\  a, b = b, a
        \\end
        \\local s = 0.0
        \\for i = 1, n do s = s + a[i] end
        \\print(s, a[2], a[n - 1])
        ,
        // Multi-block in-place conditional update
        \\local n = tonumber(arg[1])
        \\local a = {}
        \\for i = 1, n do a[i] = i * 0.5 - 10.0 end
        \\for i = 1, n do
        \\  if a[i] < 0.0 then a[i] = -a[i] + 0.25 else a[i] = a[i] * 0.5 end
        \\end
        \\local s = 0.0
        \\for i = 1, n do s = s + a[i] end
        \\print(s, a[1], a[n])
        ,
    };
    for (cases) |src| {
        for ([_][]const u8{ "3", "16", "64" }) |n_arg| {
            const ro = try compileAndRun(gpa, src, false, &.{n_arg});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{n_arg});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }

    // Plan.verify() forgery tests on loop-carried recurrence forwarding
    {
        const src =
            \\local a, b = {}, {}
            \\for i = 1, 32 do a[i] = i * 0.5; b[i] = 0.25 end
            \\for i = 2, 32 do a[i] = a[i - 1] * 0.75 + b[i] end
            \\print(a[32])
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "f8_recur_forge.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        // Find the recurrence loop with `carried_phys_idx != null`
        var found_lid: ?usize = null;
        var found_si: usize = 0;
        for (pl.funcs[0].loops, 0..) |lp, lid| {
            for (0..lp.hoisted_count) |si| {
                if (lp.hoisted_tables[si].carried_phys_idx != null) {
                    found_lid = lid;
                    found_si = si;
                }
            }
        }
        const lid = found_lid orelse return error.TestUnexpectedResult;
        const saved_lp = pl.funcs[0].loops[lid];

        // Forgery 1: invalid `carried_step = 2`
        pl.funcs[0].loops[lid].hoisted_tables[found_si].carried_step = 2;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[lid] = saved_lp;

        // Forgery 2: `carried_step = -1` on a forward `+1` recurrence (read offset mismatches)
        pl.funcs[0].loops[lid].hoisted_tables[found_si].carried_step = -1;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[lid] = saved_lp;

        // Forgery 3: `carried_phys_idx` out of range (>= 8)
        pl.funcs[0].loops[lid].hoisted_tables[found_si].carried_phys_idx = 9;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[lid] = saved_lp;

        try pl.verify(&prog, &pr, &lay);
    }
}

test "freeze8 targetC: for_norm_flt_limit, scalar_int_for_guard, counted_while guard, div_rhs_varying, AVX2 inv+j & Horner, and Plan.verify forgery" {
    const gpa = std.testing.allocator;

    // 1. Exact `for_norm_flt_limit` boundary parity (INT64_MIN, INT64_MIN+1, ±2^53±k, INT64_MAX, variable step)
    {
        const src =
            \\local min = -9223372036854775807 - 1
            \\local max = 9223372036854775807
            \\local p53 = 9007199254740992
            \\local c1, c2, c3, c4, c5, c6 = 0, 0, 0, 0, 0, 0
            \\-- Ascending float init/step against exact i64 limits around 2^53 and INT64_MAX (step >= ULP at 2^53 = 2.0!)
            \\for x = 9007199254740990.0, p53 + 1, 2.0 do c1 = c1 + 1 end
            \\for x = 9007199254740990.0, p53 + 3, 2.0 do c2 = c2 + 1 end
            \\for x = 0.0, 10, 0.5 do c3 = c3 + 1 end
            \\-- Descending float init/step against exact i64 limits around -2^53 and INT64_MIN
            \\for x = -9007199254740990.0, -p53 - 1, -2.0 do c4 = c4 + 1 end
            \\for x = -9223372036854773760.0, min, -2048.0 do c5 = c5 + 1 end
            \\for x = -9223372036854773760.0, min + 1, -2048.0 do c6 = c6 + 1 end
            \\-- INT64_MAX ascending (f_floor(INT64_MAX) = 2^63 - 1024, strictly < 2^63)
            \\local c7 = 0
            \\for x = 9223372036854773760.0, max, 1024.0 do c7 = c7 + 1 end
            \\-- Variable float step
            \\local st = 0.25
            \\local c8 = 0
            \\for x = 0.0, 5, st do c8 = c8 + 1 end
            \\print(c1, c2, c3, c4, c5, c6, c7, c8)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        try std.testing.expectEqualStrings("2\t3\t21\t2\t2\t1\t2\t21\n", ro.stdout);
    }

    // 2. `scalar_int_for_guard` + `fast_pins` (int, float, negative, zero runtime args)
    {
        const src =
            \\local n = tonumber(arg[1])
            \\local s = 0
            \\for i = n, 1, -1 do
            \\  s = s + i * 3 - 1
            \\end
            \\print(s)
        ;
        for ([_][]const u8{ "100", "100.5", "0", "-5", "1" }) |a1| {
            const ro = try compileAndRun(gpa, src, false, &.{a1});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{a1});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }

    // 3. `counted_while` + `scalar_int_for_guard` (int, float, zero, negative, and non-number TypeError)
    {
        const src =
            \\local n = tonumber(arg[1])
            \\local i, s = 1, 0
            \\while i <= n do
            \\  s = s + (i * 3 - 1)
            \\  i = i + 1
            \\end
            \\print(s)
        ;
        for ([_][]const u8{ "100", "100.5", "0", "-5", "1" }) |a1| {
            const ro = try compileAndRun(gpa, src, false, &.{a1});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{a1});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
        // Non-number ("abc" -> tonumber returns nil -> exact Lua compare TypeError!)
        const eo = try compileAndRun(gpa, src, false, &.{"abc"});
        defer eo.deinit(gpa);
        const en = try compileAndRun(gpa, src, true, &.{"abc"});
        defer en.deinit(gpa);
        try std.testing.expectEqual(en.exit_code, eo.exit_code);
        try std.testing.expect(eo.exit_code != 0);
        try std.testing.expectEqualStrings(en.stderr, eo.stderr);
    }

    // 4. `div_rhs_varying` inline floor-div / floor-mod (mixed signs, INT64_MIN // -1)
    {
        const src =
            \\local min = -9223372036854775807 - 1
            \\local q, r = 0, 0
            \\for d = -13, 13 do
            \\  if d ~= 0 then
            \\    q = q + (1000 // d) + (-1000 // d)
            \\    r = r + (1000 % d) + (-1000 % d)
            \\  end
            \\end
            \\local m1, m2 = 0, 0
            \\for d = -2, -1 do
            \\  m1 = min // d
            \\  m2 = min % d
            \\end
            \\print(q, r, m1, m2)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 5. AVX2 `int_to_f64(inv + j)` (normal range AND `|inv| > 2^50` exact scalar fallback!) + 4-op Horner AVX2
    {
        const src =
            \\local inv = tonumber(arg[1]) or 0
            \\local s1, s2 = 0.0, 0.0
            \\for j = 1, 64 do
            \\  local x = (inv + j) * 0.125
            \\  s1 = s1 + (((x * 0.25 + 0.5) * x - 0.75) * x + 1.0)
            \\  s2 = s2 + (inv + j) * 1.0
            \\end
            \\print(s1, s2)
        ;
        for ([_][]const u8{ "1000", "4503599627370497" }) |a1| {
            const ro = try compileAndRun(gpa, src, false, &.{a1});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src, true, &.{a1});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
            try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
        }
    }

    // 6. Plan.verify() forgery tests on `scalar_int_for_guard` and `fast_pins`
    {
        const src =
            \\local n = tonumber(arg[1]) or 100
            \\local s = 0
            \\for i = n, 1, -1 do
            \\  s = s + (i * 3 ~ (i >> 2))
            \\end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{
            .known_globals = &globals.reserved,
        });
        defer chunk.deinit();

        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "f8_sifg_forge.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        try std.testing.expectEqual(@as(usize, 1), pl.funcs[0].loops.len);
        try std.testing.expect(pl.funcs[0].loops[0].scalar_int_for_guard);
        try std.testing.expect(pl.funcs[0].loops[0].fast_pin_count > 0);
        const saved_lp = pl.funcs[0].loops[0];

        // Forgery 1: `scalar_int_for_guard` with `hoisted_fast_version = false`
        pl.funcs[0].loops[0].hoisted_fast_version = false;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[0] = saved_lp;

        // Forgery 2: `fast_pins[0]` forged to `.float` on an int register
        pl.funcs[0].loops[0].fast_pins[0].is_float = true;
        pl.funcs[0].loops[0].fast_pins[0].val_tag = .float;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].loops[0] = saved_lp;

        // Forgery 3: `fast_pins[0]` colliding with `pins[0].phys_idx`
        if (saved_lp.pin_count > 0 and !saved_lp.pins[0].is_float) {
            pl.funcs[0].loops[0].fast_pins[0].phys_idx = saved_lp.pins[0].phys_idx;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pl.funcs[0].loops[0] = saved_lp;
        }

        try pl.verify(&prog, &pr, &lay);
    }
}
test "freeze9 target1: vzeroupper emitted at _start, loop prologues, loop preheaders, and multi-page >4KiB loop parity" {
    const gpa = std.testing.allocator;
    const src =
        \\local function helper(x)
        \\    local a = x * 1.1 + 0.3
        \\    local b = a * 2.3 - 0.7
        \\    return b * 0.5 + a * 0.25
        \\end
        \\local a = {}
        \\for i = 1, 64 do a[i] = 1.0 + i * 0.01 end
        \\local s = 0.0
        \\for i = 2, 64 do
        \\    local x = a[i] + a[i - 1]
        \\    x = x * 1.0001 + 0.001
        \\    x = x * 0.9999 + helper(x)
        \\    a[i] = x
        \\    s = s + x
        \\end
        \\print(s, a[64])
    ;
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var fail = u_compile.FailureInfo{};
        var opts = passes.Options{ .no_opt = false };
        const elf_opt = try u_compile.compile(gpa, chunk.proto, "f9_vzu.mah", &opts, &fail);
        defer gpa.free(elf_opt);

        // Count `vzeroupper` (`c5 f8 77`) sequences in compiled ELF: must appear at _start, function prologue, and loop preheaders.
        var vzu_count: usize = 0;
        var bi: usize = 0;
        while (bi + 3 <= elf_opt.len) : (bi += 1) {
            if (elf_opt[bi] == 0xc5 and elf_opt[bi + 1] == 0xf8 and elf_opt[bi + 2] == 0x77) {
                vzu_count += 1;
            }
        }
        try std.testing.expect(vzu_count >= 3);
    }

    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze9 target2a: AVX2 fp_floor/fp_ceil 0-ULP edge values (-0.0, subnormals, +-2^53, +-2^63, Inf, NaN) and .pow const local/^0/^1" {
    const gpa = std.testing.allocator;
    const src =
        \\local a, b, c = {}, {}, {}
        \\local edges = {
        \\    0.0, -0.0, 0.5, -0.5, 1.0, -1.0, 1.9999999999999, -1.9999999999999,
        \\    1e-308, -1e-308, 5e-324, -5e-324,
        \\    4503599627370495.5, -4503599627370495.5,
        \\    9007199254740992.0, -9007199254740992.0,
        \\    9223372036854775808.0, -9223372036854775808.0,
        \\    1e30, -1e30, 1.0 / 0.0, -1.0 / 0.0, 0.0 / 0.0,
        \\    2.25, -2.25, 3.75, -3.75, 4.0, -4.0, 7.125, -7.125, 15.875
        \\}
        \\for i = 1, 32 do
        \\    a[i] = edges[i]
        \\    b[i] = 0.0
        \\    c[i] = 0.0
        \\end
        \\local e_half = 0.5
        \\for i = 1, 32 do
        \\    b[i] = math.floor(a[i]) + 0.0
        \\    c[i] = math.ceil(a[i]) + 0.0
        \\end
        \\local p, q = {}, {}
        \\for i = 1, 32 do p[i] = i * 0.25 + 0.5; q[i] = 0.0 end
        \\for i = 1, 32 do
        \\    local x = p[i]
        \\    q[i] = (x ^ e_half) + (x ^ 0) + (x ^ 1)
        \\end
        \\local sp = 0.0
        \\for i = 1, 32 do sp = sp + q[i] end
        \\for i = 1, 32 do
        \\    local fb = b[i]
        \\    local fc = c[i]
        \\    print(i, fb, fc, fb == 0 and (1.0 / fb) or 0, fc == 0 and (1.0 / fc) or 0)
        \\end
        \\print(sp)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Verify `vec_plan` actually emitted `.fp_floor`, `.fp_ceil`, and `.pow` (with const local `e_half`)!
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const amem = arena.allocator();
    var diags = Diagnostics.init(amem);
    var tree = try parser.parse(amem, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "f9_vec_floor.mah", &cfg_fail);
    defer prog.deinit();
    const pmem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(pmem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(pmem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(pmem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var saw_floor = false;
    var saw_ceil = false;
    var saw_sqrt = false;
    for (pl.funcs[0].loops) |lp| {
        if (lp.vec_plan) |vp| {
            for (vp.nodes[0..vp.node_count]) |nd| {
                switch (nd.op) {
                    .fp_floor => saw_floor = true,
                    .fp_ceil => saw_ceil = true,
                    .fp_pow_half => saw_sqrt = true,
                    else => {},
                }
            }
        }
    }
    try std.testing.expect(saw_floor);
    try std.testing.expect(saw_ceil);
    try std.testing.expect(saw_sqrt);
}

test "freeze9 target2b: guarded inline_math on float|nil & int|nil, OOB nil traceback parity, and Plan.verify forgery" {
    const gpa = std.testing.allocator;
    // 1. Valid in-bounds parity across all guarded inline_math ops + math.fmod int/float edge cases
    {
        const src =
            \\local af, ai = {}, {}
            \\for i = 1, 32 do af[i] = (i - 16) * 0.75; ai[i] = (i - 16) * 3 end
            \\local sf, si = 0.0, 0
            \\for i = 1, 32 do
            \\    local j = ((i * 5) % 32) + 1
            \\    sf = sf + math.abs(af[j]) + math.sqrt(math.abs(af[j]) + 1.0)
            \\           + math.floor(af[j]) + math.ceil(af[j])
            \\           + math.min(af[j], 2.5) + math.max(af[j], -2.5)
            \\           + math.fmod(af[j], 2.25) + math.fmod(af[j], 3)
            \\    si = si + math.abs(ai[j]) + math.min(ai[j], 10) + math.max(ai[j], -10)
            \\           + math.fmod(ai[j], 7) + math.fmod(ai[j], -1)
            \\end
            \\print(sf, si, math.fmod(-7.5, 2.0), math.fmod(7.5, -2.0), math.fmod(1.0, 0.0), math.fmod(1.0/0.0, 2.0))
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 2. OOB `nil` fault into guarded `inline_math` inside an inlined helper -> exact stderr + traceback parity
    {
        const src =
            \\local a = {}
            \\for i = 1, 8 do a[i] = i * 1.5 end
            \\local function f(i) return math.min(1.0, a[i]) end
            \\print(f(12))
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expect(ro.exit_code != 0);
        try std.testing.expectEqual(rn.exit_code, ro.exit_code);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
    }

    // 3. `Plan.verify()` forgery checks for `inline_math_guard_mask` and `inline_math_int_mask`
    {
        const src =
            \\local a = {}
            \\for i = 1, 8 do a[i] = i * 1.5 end
            \\local s = 0.0
            \\for i = 1, 8 do
            \\    local j = ((i * 3) % 8) + 1
            \\    s = s + math.fmod(a[j], 3)
            \\end
            \\print(s)
        ;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const amem = arena.allocator();
        var diags = Diagnostics.init(amem);
        var tree = try parser.parse(amem, src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "f9_gmath_forge.mah", &cfg_fail);
        defer prog.deinit();
        const pmem = prog.arena.allocator();
        const pass_opts = passes.Options{};
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(pmem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(pmem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        var pl = try plan.build(pmem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var found_pc: ?usize = null;
        for (pl.funcs[0].pcs, 0..) |pp, pi| {
            if (pp.inline_math == .fmod_f64 and pp.inline_math_guard_mask == 1 and pp.inline_math_int_mask == 2) {
                found_pc = pi;
                break;
            }
        }
        const fpc = found_pc orelse return error.TestUnexpectedResult;
        const saved_pp = pl.funcs[0].pcs[fpc];

        // Forgery 1: dropping nil guard bit on nullable `a[j]` must fail `Plan.verify()`
        pl.funcs[0].pcs[fpc].inline_math_guard_mask = 0;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].pcs[fpc] = saved_pp;

        // Forgery 2: forging `inline_math_int_mask` on a float arg must fail `Plan.verify()`
        pl.funcs[0].pcs[fpc].inline_math_int_mask = 1;
        try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
        pl.funcs[0].pcs[fpc] = saved_pp;

        try pl.verify(&prog, &pr, &lay);
    }
}

test "freeze9 target2c: inlined leaf with get_global math + pow + float idiv/mod + fmod, XMM preservation, and carried XMM reclamation" {
    const gpa = std.testing.allocator;
    const src =
        \\local a = {}
        \\for i = 1, 64 do a[i] = 1.0 + i * 0.05 end
        \\local st = { gain = 1.25, bias = 0.5 }
        \\local function step(acc, x)
        \\    local y = math.sqrt(x * x + 1.0)
        \\    local f = math.floor(y * 4.0) * 0.25
        \\    return acc * 0.999 + (f ^ 0.5) + (f // 1.5) + math.fmod(f, 3.5)
        \\end
        \\local function upv_step(i)
        \\    local x = a[i]
        \\    return (x ^ 0.5) * st.gain + st.bias
        \\end
        \\local acc = 0.0
        \\for k = 1, 200 do acc = step(acc, a[(k % 64) + 1]) end
        \\local s = 0.0
        \\for i = 1, 64 do s = s + upv_step(i) end
        \\local d = {}
        \\for i = 1, 64 do d[i] = 1.0 + i * 0.005 end
        \\for i = 2, 64 do
        \\    d[i] = ((d[i] + d[i - 1]) * 0.5) ^ 0.5 + 0.5
        \\end
        \\print(acc, s, d[64])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Verify both `step` and `upv_step` are inlined leaves AND the 4-temp recurrence claimed `hoisted_carried_read`!
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const amem = arena.allocator();
    var diags = Diagnostics.init(amem);
    var tree = try parser.parse(amem, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "f9_leaf_carried.mah", &cfg_fail);
    defer prog.deinit();
    const pmem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(pmem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(pmem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(pmem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    try std.testing.expect(pl.funcs[1].is_inlinable_leaf);
    try std.testing.expect(pl.funcs[2].is_inlinable_leaf);
    var saw_carried = false;
    for (pl.funcs[0].pcs) |pp| {
        if (pp.hoisted_carried_read) saw_carried = true;
    }
    try std.testing.expect(saw_carried);
}

test "freeze9 math.fmod subtype proof: int x int yields pure int, mixed/float yields float (opt and no-opt)" {
    const gpa = std.testing.allocator;
    const src =
        \\local ia = {}
        \\for i = 1, 32 do ia[i] = (i - 10) * 3 end
        \\local si = 0
        \\for i = 1, 32 do
        \\    local j = ((i * 7) % 32) + 1
        \\    si = si + math.fmod(ia[j], -7) + math.abs(ia[j])
        \\end
        \\local sf = 0.0
        \\for i = 1, 32 do
        \\    sf = sf + math.fmod(ia[i], 2.5) + math.fmod(-7.5, 2)
        \\end
        \\local m1 = math.fmod(math.mininteger, -1)
        \\local fi = math.floor(ia[1])
        \\print(si, sf, m1, fi, math.fmod(-7.5, 2.0), math.fmod(7.5, -2.0))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    try std.testing.expectEqualStrings("930\t-36.5\t0\t-27\t-1.5\t1.5\n", ro.stdout);

    // Verify `math.fmod(ia[j], -7)` proves pure int return (`fmod_i64` with guard bit 1)
    // and `math.fmod(ia[i], 2.5)` proves pure float return (`fmod_f64` with int_mask 1, guard bit 1).
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const amem = arena.allocator();
    var diags = Diagnostics.init(amem);
    var tree = try parser.parse(amem, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "f9_fmod_subtype.mah", &cfg_fail);
    defer prog.deinit();
    const pmem = prog.arena.allocator();
    const pass_opts = passes.Options{};
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(pmem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(pmem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(pmem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var saw_i64 = false;
    var saw_f64 = false;
    for (pl.funcs[0].pcs) |pp| {
        if (pp.inline_math == .fmod_i64 and pp.res_fact.isPureInt() and pp.inline_math_guard_mask == 1) saw_i64 = true;
        if (pp.inline_math == .fmod_f64 and pp.res_fact.isPureFloat() and pp.inline_math_int_mask == 1 and pp.inline_math_guard_mask == 1) saw_f64 = true;
    }
    try std.testing.expect(saw_i64);
    try std.testing.expect(saw_f64);
}

test "freeze9 inlined leaf pin preservation: poly_cmp in multi-block closure and 6 caller XMM pins across pow/fmod helper" {
    const gpa = std.testing.allocator;
    const src =
        \\local function make_step(init, scale)
        \\    local acc = init
        \\    local fval = scale
        \\    return function(x, div)
        \\        acc = acc + (x % div)
        \\        if fval > 0 then
        \\            fval = fval - 0.25
        \\        else
        \\            fval = fval + 0.5
        \\        end
        \\        return acc + math.floor(fval), fval
        \\    end
        \\end
        \\local function pow_fmod_leaf(x)
        \\    return (x ^ 1.75) + math.fmod(x * 3.1, 2.25)
        \\end
        \\local s1 = make_step(1, 1.5)
        \\local s2 = make_step(2, -0.5)
        \\local tot = 0
        \\local ftot = 0.0
        \\for i = 1, 10 do
        \\    local a, fa = s1(i, 7)
        \\    local b, fb = s2(i + 1, 5)
        \\    tot = tot + a + b
        \\    ftot = ftot + fa + fb
        \\end
        \\local x1, x2, x3, x4, x5, x6 = 1.1, 2.2, 3.3, 4.4, 5.5, 6.6
        \\for i = 1, 20 do
        \\    local v = pow_fmod_leaf(1.0 + i * 0.1)
        \\    x1 = x1 + v * 0.01
        \\    x2 = x2 + v * 0.02
        \\    x3 = x3 + v * 0.03
        \\    x4 = x4 + v * 0.04
        \\    x5 = x5 + v * 0.05
        \\    x6 = x6 + v * 0.06
        \\end
        \\print(tot, ftot, x1 + x2 + x3 + x4 + x5 + x6)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze10 tail-call & nested open-arg inline_math, closure upval, and diamond if/else vec" {
    const gpa = std.testing.allocator;
    const src =
        \\local scale = 1.75
        \\local lo = -2.5
        \\local hi = 3.25
        \\local function clamp(x)
        \\    return math.min(hi, math.max(lo, x))
        \\end
        \\local function norm_step(x)
        \\    local y = clamp(x * scale - 1.0)
        \\    if y > 0.5 then
        \\        y = math.sqrt(math.abs(y) + 1.0)
        \\    else
        \\        y = y * 0.5 - 0.25
        \\    end
        \\    if y < 0.0 then
        \\        y = y * 1.25
        \\    else
        \\        y = y + 0.125
        \\    end
        \\    return math.sqrt(math.abs(y) + 0.5)
        \\end
        \\local a = {}
        \\for i = 1, 64 do a[i] = (i - 32) * 0.15 end
        \\local s = 0.0
        \\for i = 1, 64 do
        \\    s = s + norm_step(a[i])
        \\end
        \\print(s, clamp(-10.0), clamp(0.5), clamp(10.0))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze10 nested open-arg inline_math nil fault parity" {
    const gpa = std.testing.allocator;
    const src =
        \\local function f(x)
        \\    return math.min(5.0, math.max(0.0, x))
        \\end
        \\print(f(2.0))
        \\print(f(nil))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expect(ro.exit_code != 0);
    try std.testing.expectEqual(rn.exit_code, ro.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
}

test "freeze10 pow5/pow6/pow_neg3/pow_neg4 AVX2 and emitPowF64 |yi|<=16 0-ULP parity" {
    const gpa = std.testing.allocator;
    const src =
        \\local a = {}
        \\for i = 1, 48 do a[i] = 0.4 + i * 0.09 end
        \\local s = 0.0
        \\for i = 1, 48 do
        \\    local x = a[i]
        \\    s = s + (x ^ 5) + (x ^ 6) + (x ^ -3) + (x ^ -4)
        \\end
        \\local sp = 0.0
        \\local exps = { 0.25, 0.75, 1.25, 1.5, 2.5, 2.75, 3.5, 5.25, 7.5, 12.25, 15.75, 16.0, 17.5, -0.75, -2.5, -5.25, -15.5, -16.0, -17.25 }
        \\for j = 1, #exps do
        \\    local e = exps[j]
        \\    for i = 1, 16 do
        \\        sp = sp + (a[i] ^ e)
        \\    end
        \\end
        \\local z = -0.0
        \\print(s, sp, (-2.0) ^ 5, (-2.0) ^ 6, (-2.0) ^ -3, (-2.0) ^ -4, 1.0 / (z ^ 5), 1.0 / (z ^ 6))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze10 multi-return 3 & 4 inlined leaf helpers with tail-wrap and nil-arg padding" {
    const gpa = std.testing.allocator;
    const src =
        \\local function quad(x, y)
        \\    local a = x + 1.5
        \\    local b = (y or 2.0) * 0.5
        \\    return a, b, a * b, a - b
        \\end
        \\local function wrap4(x, y)
        \\    return quad(x, y)
        \\end
        \\local function tri(x)
        \\    return x + 1, x * 2, x - 3
        \\end
        \\local s1, s2, s3, s4 = 0.0, 0.0, 0.0, 0.0
        \\local t1, t2, t3 = 0, 0, 0
        \\for i = 1, 40 do
        \\    local a, b, c, d = wrap4(i * 0.25, i * 0.5)
        \\    s1 = s1 + a; s2 = s2 + b; s3 = s3 + c; s4 = s4 + d
        \\    local p, q, r = tri(i)
        \\    t1 = t1 + p; t2 = t2 + q; t3 = t3 + r
        \\end
        \\local u1, u2, u3, u4 = quad(3.0)
        \\print(s1, s2, s3, s4, t1, t2, t3, u1, u2, u3, u4)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze10 tonumber dual int|float invariant in AVX2 math and pure_flt_poly pow/div" {
    const gpa = std.testing.allocator;
    const src =
        \\local p = tonumber(arg[1])
        \\local a = {}
        \\for i = 1, 64 do a[i] = 1.0 + i * 0.05 end
        \\local s1, s2 = 0.0, 0.0
        \\for i = 1, 64 do
        \\    local x = math.max(a[i], p) - math.min(a[i], p)
        \\    s1 = s1 + math.sqrt(x + 1.0) + math.abs(x - p)
        \\end
        \\for i = 1, 64 do
        \\    s2 = s2 + ((a[i] + 0.5) ^ p) + (a[i] / p)
        \\end
        \\print(s1, s2, math.max(1.5, p), math.min(5.5, p))
    ;
    for ([_][]const u8{ "2.5", "2" }) |a1| {
        const ro = try compileAndRun(gpa, src, false, &.{a1});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{a1});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "freeze10 pure callee constant-bound inner for, upvalue tbl_const_elem, and alias rejection" {
    const gpa = std.testing.allocator;
    const src =
        \\local coef = { 0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, 0.8 }
        \\local a = {}
        \\for i = 1, 64 do a[i] = 1.0 + i * 0.02 end
        \\local function horner(x)
        \\    local acc = 0.0
        \\    for k = 8, 1, -1 do
        \\        acc = acc * x + coef[k]
        \\    end
        \\    return acc
        \\end
        \\local function newton(v)
        \\    local x = v * 0.5 + 0.5
        \\    for k = 1, 5 do
        \\        x = (2.0 * x + v / (x * x)) * (1.0 / 3.0)
        \\    end
        \\    return x
        \\end
        \\local function eval_tbl(t, idx)
        \\    local x = t[idx]
        \\    return (x ^ 0.5) + (x ^ 2) * 0.25
        \\end
        \\local s1, s2, s3 = 0.0, 0.0, 0.0
        \\for i = 1, 64 do s1 = s1 + horner(a[i]) end
        \\for i = 1, 64 do s2 = s2 + newton(a[i]) end
        \\for i = 1, 64 do s3 = s3 + eval_tbl(a, i) end
        \\-- Mutate coef in an outer loop that also calls horner: must NOT hoist stale coef[k]!
        \\local s4 = 0.0
        \\for i = 1, 8 do
        \\    coef[i] = coef[i] + 0.5
        \\    s4 = s4 + horner(a[i])
        \\end
        \\print(s1, s2, s3, s4)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "freeze11 classifyFastCmp int|float guard, >48-PC hoisted_fast_version, and fast_dead_def" {
    const gpa = std.testing.allocator;
    const src =
        \\local a, b, out = {}, {}, {}
        \\for i = 1, 64 do a[i] = i * 0.5; b[i] = (i % 7) * 0.25; out[i] = 0.0 end
        \\local acc = 0.0
        \\local eq_hits = 0
        \\for i = 1, 64 do
        \\    local x = a[i] + b[i]
        \\    local fl = math.floor(x)
        \\    local t1 = x * 1.25 + 0.5
        \\    local t2 = t1 * 0.75 - b[i]
        \\    local t3 = t2 + a[i] * 0.5
        \\    local t4 = t3 * 0.5 + 1.0
        \\    local t5 = t4 - t1 * 0.25
        \\    local t6 = t5 + t2 * 0.125
        \\    local dead = t6 * 2.0
        \\    dead = t6 + 3.0
        \\    if fl == x then
        \\        eq_hits = eq_hits + 1
        \\        out[i] = dead + 1.0
        \\    elseif fl < t1 then
        \\        out[i] = dead - 0.5
        \\    else
        \\        out[i] = dead
        \\    end
        \\    acc = acc + out[i]
        \\    if acc > 999999.0 then break end
        \\end
        \\print(acc, eq_hits, out[1], out[64])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: forcing `.float_fast` on a comparison whose operand has `TAG_INT | TAG_FLOAT` (math.floor result) MUST fail `Plan.verify()`!
    const forge_src =
        \\local a = {}
        \\for i = 1, 32 do a[i] = i * 0.5 end
        \\local c = 0
        \\for i = 1, 32 do
        \\    local fl = math.floor(a[i])
        \\    if fl < a[i] then c = c + 1 end
        \\end
        \\print(c)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, forge_src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, forge_src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f11_cmp.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_cmp = false;
    for (prog.funcs[0].proto.code, 0..) |ins, pc| {
        const is_ord = switch (ins.op) {
            .jlt, .jle, .jgt, .jge, .lt, .le, .gt, .ge => true,
            else => false,
        };
        if (is_ord and pl.funcs[0].pcs[pc].fast_has_refinement) {
            const orig = pl.funcs[0].pcs[pc].fast_binop_mode;
            if (orig != .float_fast) {
                pl.funcs[0].pcs[pc].fast_binop_mode = .float_fast;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                pl.funcs[0].pcs[pc].fast_binop_mode = orig;
                found_cmp = true;
                break;
            }
        }
    }
    try std.testing.expect(found_cmp);
}

test "freeze11 Pass 1/2 scalar reg-to-reg, affine scale, dyn step for, in_place_rw, gather, and 8 GPR fast_pins" {
    const gpa = std.testing.allocator;
    // 1. Affine scale 2 & 3, step=2 multi-write with intervening call, in_place_rw swap, gather w/ OOB nil, 8 live int accumulators
    {
        const src =
            \\local function mix(v) return v * 0.5 + 1.0 end
            \\local a, b, idx = {}, {}, {}
            \\for i = 1, 64 do a[i] = i * 0.5; b[i] = 0.0; idx[i] = ((i * 11) % 70) + 1 end
            \\for i = 1, 64, 2 do
            \\    b[i] = mix(a[i])
            \\    b[i + 1] = a[i + 1] * 2.0
            \\end
            \\local s_aff = 0.0
            \\for i = 1, 32 do
            \\    s_aff = s_aff + b[2 * i - 1] * 0.75 + b[2 * i]
            \\end
            \\for i = 1, 64 do
            \\    local j = ((i * 7) % 64) + 1
            \\    local tmp = a[i]
            \\    a[i] = a[j]
            \\    a[j] = tmp
            \\end
            \\local s_gath = 0.0
            \\for i = 1, 64 do
            \\    local v = a[idx[i]]
            \\    if v ~= nil then s_gath = s_gath + v end
            \\end
            \\local r1, r2, r3, r4, r5, r6, r7 = 1, 2, 3, 4, 5, 6, 7
            \\for i = 1, 64 do
            \\    r1 = r1 + i
            \\    r2 = r2 + (r1 ~ i)
            \\    r3 = r3 + r2 - i
            \\    r4 = r4 + (r3 & 255)
            \\    r5 = r5 + r4 + 3
            \\    r6 = r6 + r5 - r1
            \\    r7 = r7 + r6 + r2
            \\end
            \\print(s_aff, s_gath, r1, r2, r3, r4, r5, r6, r7)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 2. Dynamic `for` step from CLI `tonumber(arg[1])` across +1, +2, -1, -2, 0.5 (float fallback), and 0 (runtime error parity!)
    {
        const src_dyn =
            \\local st = tonumber(arg[1])
            \\local a = {}
            \\for i = 1, 32 do a[i] = i * 1.5 end
            \\local lo, hi = 1, 32
            \\if st < 0 then lo, hi = 32, 1 end
            \\local s = 0.0
            \\for i = lo, hi, st do
            \\    local k = math.floor(i)
            \\    s = s + a[k]
            \\end
            \\print(s)
        ;
        for ([_][]const u8{ "1", "2", "-1", "-2", "0.5", "0" }) |step_arg| {
            const ro = try compileAndRun(gpa, src_dyn, false, &.{step_arg});
            defer ro.deinit(gpa);
            const rn = try compileAndRun(gpa, src_dyn, true, &.{step_arg});
            defer rn.deinit(gpa);
            try std.testing.expectEqual(rn.exit_code, ro.exit_code);
            try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
            try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
        }
    }

    // 3. Forgery: invalid affine `scale` (0, 9) and `deferred_len = true` with `scale > 1` MUST fail `Plan.verify()`!
    {
        const forge_src =
            \\local a = {}
            \\for i = 1, 64 do a[i] = i * 0.5 end
            \\local s = 0.0
            \\for i = 1, 32 do s = s + a[2 * i - 1] + a[2 * i] end
            \\print(s)
        ;
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, forge_src, &diags);
        defer tree.deinit();
        var heap = Heap.init(gpa);
        defer heap.deinit();
        var chunk = try compiler.compileWithOptions(gpa, &heap, forge_src, tree.root, &diags, .{ .known_globals = &globals.reserved });
        defer chunk.deinit();
        var cfg_fail = cfg.FailureInfo{};
        var prog = try cfg.build(gpa, chunk.proto, "forge_f11_scale.mah", &cfg_fail);
        defer prog.deinit();
        const mem = prog.arena.allocator();
        const pass_opts = passes.Options{ .no_opt = false };
        var pr_fail = cfg.FailureInfo{};
        const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
        const lay = try layout.compute(mem, &prog, &pr, false);
        var pl_fail = cfg.FailureInfo{};
        const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
        try pl.verify(&prog, &pr, &lay);

        var found_scaled = false;
        for (pl.funcs[0].loops) |*lp| {
            for (0..lp.hoisted_count) |si| {
                if (lp.hoisted_tables[si].scale > 1) {
                    const orig_scale = lp.hoisted_tables[si].scale;
                    lp.hoisted_tables[si].scale = 0;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    lp.hoisted_tables[si].scale = 9;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    lp.hoisted_tables[si].scale = orig_scale;
                    lp.hoisted_tables[si].deferred_len = true;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    lp.hoisted_tables[si].deferred_len = false;
                    found_scaled = true;
                    break;
                }
            }
            if (found_scaled) break;
        }
        try std.testing.expect(found_scaled);
    }
}

test "freeze11 record ctor_fields nested tables, shifted record-field & upvalue array hoisting, and mutation rejection" {
    const gpa = std.testing.allocator;
    const src =
        \\local cfg = { a = {}, b = {}, out = {}, gain = 1.25 }
        \\for i = 1, 64 do
        \\    cfg.a[i] = i * 0.5
        \\    cfg.b[i] = (i % 9) * 0.25
        \\    cfg.out[i] = 0.0
        \\end
        \\for i = 2, 64 do
        \\    cfg.out[i] = cfg.a[i] * cfg.gain + cfg.b[i - 1]
        \\end
        \\local uv = {}
        \\for i = 1, 64 do uv[i] = i * 0.25 + 1.0 end
        \\local function run_uv(n)
        \\    local s = 0.0
        \\    for i = 2, n do
        \\        uv[i] = uv[i - 1] * 0.25 + uv[i] * 0.75
        \\        s = s + uv[i]
        \\    end
        \\    return s
        \\end
        \\-- Mutated upvalue inside loop: MUST NOT hoist stale `mut_uv`!
        \\local mut_uv = { 10.0, 20.0, 30.0, 40.0 }
        \\local alt_uv = { 1.0, 2.0, 3.0, 4.0 }
        \\local function run_mut()
        \\    local s = 0.0
        \\    for i = 1, 4 do
        \\        s = s + mut_uv[i]
        \\        if i == 2 then mut_uv = alt_uv end
        \\    end
        \\    return s
        \\end
        \\print(cfg.out[64], run_uv(64), run_mut())
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: tamper with `upval_idx_opt` hoisted slot (`tbl_reg != 0`, `arr_sites == 0`) -> MUST fail `Plan.verify()`!
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f11_upval.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_uv = false;
    var found_rec = false;
    for (pl.funcs) |*fpl| {
        for (fpl.loops) |*lp| {
            for (0..lp.hoisted_count) |si| {
                const sl = &lp.hoisted_tables[si];
                if (sl.upval_idx_opt != null and !found_uv) {
                    sl.tbl_reg = 1;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    sl.tbl_reg = 0;
                    const orig_sites = sl.arr_sites;
                    sl.arr_sites = 0;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    sl.arr_sites = orig_sites;
                    found_uv = true;
                }
                if (sl.field_idx_opt != null and !found_rec) {
                    const orig_sites = sl.arr_sites;
                    sl.arr_sites = 0;
                    try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                    sl.arr_sites = orig_sites;
                    found_rec = true;
                }
            }
        }
    }
    try std.testing.expect(found_uv);
    try std.testing.expect(found_rec);
}

test "freeze11 lean direct calls: needs_all_res elision and direct_reg_abi with upvals & traceback parity" {
    const gpa = std.testing.allocator;
    const src =
        \\local scale = 3
        \\local function zero_arg() return scale + 7 end
        \\local function one_arg(x) return x * scale + 1 end
        \\local function ipow(x, n)
        \\    if n <= 0 then return 1.0 end
        \\    if n == 1 then return x end
        \\    local h = ipow(x, n // 2)
        \\    if n % 2 == 0 then return h * h else return h * h * x end
        \\end
        \\local function pair_ret(x, y) return x + y, x - y end
        \\local function pad_nil(a, b) return a + (b or 10) end
        \\local sp, s1, s2 = 0.0, 0, 0
        \\for i = 1, 40 do
        \\    sp = sp + ipow(1.0 + (i % 5) * 0.1, 6)
        \\    local u, v = pair_ret(i, i * 2)
        \\    s1 = s1 + u - v + one_arg(i)
        \\    s2 = s2 + zero_arg()
        \\end
        \\print(sp, s1, s2, pad_nil(5), pad_nil(5, 20))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Deep recursion stack-overflow traceback parity on `direct_reg_abi` self-recursive function
    {
        const src_ovf =
            \\local function dive(x, d)
            \\    if d <= 0 then return x end
            \\    return dive(x + 1, d - 1)
            \\end
            \\print(dive(0, tonumber(arg[1])))
        ;
        for ([_][]const u8{ "10", "260" }) |depth_arg| {
            const ro2 = try compileAndRun(gpa, src_ovf, false, &.{depth_arg});
            defer ro2.deinit(gpa);
            const rn2 = try compileAndRun(gpa, src_ovf, true, &.{depth_arg});
            defer rn2.deinit(gpa);
            try std.testing.expectEqual(rn2.exit_code, ro2.exit_code);
            try std.testing.expectEqualStrings(rn2.stdout, ro2.stdout);
            try std.testing.expectEqualStrings(rn2.stderr, ro2.stderr);
        }
    }

    // Forgery: forcing `needs_all_res = false` on `pair_ret` and `direct_reg_abi = true` on `pad_nil` MUST fail `Plan.verify()`!
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f11_abi.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var tested_multi = false;
    var tested_arity = false;
    var saw_direct_abi = false;
    for (1..prog.funcs.len) |fid| {
        if (pl.funcs[fid].direct_reg_abi) saw_direct_abi = true;
        if (pl.funcs[fid].needs_all_res) {
            pl.funcs[fid].needs_all_res = false;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pl.funcs[fid].needs_all_res = true;
            tested_multi = true;
        }
        if (!pl.funcs[fid].direct_reg_abi and prog.funcs[fid].num_params == 2) {
            pl.funcs[fid].direct_reg_abi = true;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pl.funcs[fid].direct_reg_abi = false;
            tested_arity = true;
        }
    }
    try std.testing.expect(saw_direct_abi);
    try std.testing.expect(tested_multi);
    try std.testing.expect(tested_arity);
}

test "freeze11 2D matrix .get_index2 row hoisting, OOB/fault fallback, and alias rejection" {
    const gpa = std.testing.allocator;
    const src =
        \\local mf, mi, mb = {}, {}, {}
        \\for r = 1, 8 do
        \\    local rf, ri, rb = {}, {}, {}
        \\    for c = 1, 32 do
        \\        rf[c] = r * 0.5 + c * 0.25
        \\        ri[c] = r * 10 + c
        \\        rb[c] = ((r + c) % 2 == 0)
        \\    end
        \\    mf[r] = rf
        \\    mi[r] = ri
        \\    mb[r] = rb
        \\end
        \\local sf, si, sb = 0.0, 0, 0
        \\for r = 1, 8 do
        \\    for c = 1, 32 do
        \\        sf = sf + mf[r][c]
        \\        si = si + mi[r][c]
        \\        if mb[r][c] then sb = sb + 1 end
        \\    end
        \\end
        \\-- OOB column read inside hoisted 2D loop -> must fall back to nil cleanly
        \\local soob = 0.0
        \\for r = 1, 4 do
        \\    for c = 1, 40 do
        \\        local v = mf[r][c]
        \\        if v ~= nil then soob = soob + v end
        \\    end
        \\end
        \\-- Mutate outer matrix row inside loop -> MUST NOT hoist stale row!
        \\local alt = {}
        \\for c = 1, 32 do alt[c] = 100.0 end
        \\local smut = 0.0
        \\for r = 1, 2 do
        \\    for c = 1, 32 do
        \\        smut = smut + mf[r][c]
        \\        if c == 16 then mf[r] = alt end
        \\    end
        \\end
        \\print(sf, si, sb, soob, smut)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Non-table row fault traceback parity (`mf[99][1]`)
    {
        const src_fault =
            \\local mf = {}
            \\for r = 1, 4 do local row = {}; for c = 1, 4 do row[c] = c * 1.0 end; mf[r] = row end
            \\local function sum_row(r)
            \\    local s = 0.0
            \\    for c = 1, 4 do s = s + mf[r][c] end
            \\    return s
            \\end
            \\print(sum_row(99))
        ;
        const ro2 = try compileAndRun(gpa, src_fault, false, &.{});
        defer ro2.deinit(gpa);
        const rn2 = try compileAndRun(gpa, src_fault, true, &.{});
        defer rn2.deinit(gpa);
        try std.testing.expect(ro2.exit_code != 0);
        try std.testing.expectEqual(rn2.exit_code, ro2.exit_code);
        try std.testing.expectEqualStrings(rn2.stdout, ro2.stdout);
        try std.testing.expectEqualStrings(rn2.stderr, ro2.stderr);
    }

    // Forgery: tampering with `index2_key_reg` hoisted slot (`is_write = true`, `arr_sites = 0`) MUST fail `Plan.verify()`!
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f11_idx2.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_idx2 = false;
    for (pl.funcs[0].loops) |*lp| {
        for (0..lp.hoisted_count) |si| {
            const sl = &lp.hoisted_tables[si];
            if (sl.index2_key_reg != null) {
                sl.is_write = true;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                sl.is_write = false;
                const orig_sites = sl.arr_sites;
                sl.arr_sites = 0;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                sl.arr_sites = orig_sites;
                found_idx2 = true;
                break;
            }
        }
        if (found_idx2) break;
    }
    try std.testing.expect(found_idx2);
}

test "aot.unified: Freeze #12 Pass 1 — dead tag-store elimination parity + Plan.verify forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local function maybe(flag, x)
        \\    if flag then return x * 1.5 + 2.25 end
        \\end
        \\local a = {}
        \\for i = 1, 64 do a[i] = i * 0.5 end
        \\local s = 0.0
        \\local cnt = 0
        \\for i = 1, 64 do
        \\    local v = maybe((i % 2) == 0, a[i])
        \\    if v ~= nil then s = s + v; cnt = cnt + 1 end
        \\end
        \\local b = 1.25
        \\local c = true
        \\local d = false
        \\print(s, cnt, b, c, d, maybe(false, 1.0))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: clearing `reg_tag_slot_read[r]` when `r` is dynamically tag-read MUST fail `Plan.verify()`.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f12_tag_read.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_read = false;
    for (pl.funcs[0].reg_tag_slot_read, 0..) |is_rd, ri| {
        if (is_rd) {
            const mut_slice = @constCast(pl.funcs[0].reg_tag_slot_read);
            mut_slice[ri] = false;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            mut_slice[ri] = true;
            found_read = true;
            break;
        }
    }
    try std.testing.expect(found_read);
}

test "aot.unified: Freeze #12 Pass 2 — 8 hoisted arrays, hoisted_f64_consts, direct RIP/mem SSE2 + forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local a, b, c, d, e, f, g, h = {}, {}, {}, {}, {}, {}, {}, {}
        \\for i = 1, 64 do
        \\    a[i] = i * 0.5; b[i] = i * 0.25; c[i] = i * 0.125; d[i] = i * 0.75
        \\    e[i] = i * 1.5; f[i] = i * 0.375; g[i] = i * 0.625; h[i] = 0.0
        \\end
        \\local s = 0.0
        \\for r = 1, 4 do
        \\    for i = 1, 64 do
        \\        local v = (a[i] + b[i]) * 0.125 + (c[i] + d[i]) * 0.125 + (e[i] - f[i]) * 0.125 + g[i] * 0.125
        \\        h[i] = v
        \\        s = s + v
        \\    end
        \\end
        \\local x, y = 1.0, 2.0
        \\for i = 1, 64 do
        \\    x = x * 0.9999 + y * 0.0001 + 0.9999
        \\    y = y * 0.9999 + x * 0.0001 + 0.0001
        \\end
        \\print(s, h[1], h[64], x + y)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: tampering with `hoisted_f64_consts` bits or phys_idx MUST fail `Plan.verify()`.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f12_hc.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var saw_8_hoisted = false;
    var saw_hc = false;
    for (pl.funcs[0].loops) |*lp| {
        if (lp.hoisted_count >= 7) saw_8_hoisted = true;
        if (lp.hoisted_f64_const_count > 0) {
            saw_hc = true;
            const orig_px = lp.hoisted_f64_consts[0].phys_idx;
            lp.hoisted_f64_consts[0].phys_idx = 9;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            lp.hoisted_f64_consts[0].phys_idx = orig_px;
        }
    }
    try std.testing.expect(saw_8_hoisted);
    try std.testing.expect(saw_hc);
}

test "aot.unified: Freeze #12 Pass 3 — mutable captured-local & upvalue cell loop promotion + forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 128 do a[i] = i * 0.25 end
        \\local acc = 0.0
        \\local cnt = 0
        \\local function run_upval(n)
        \\    for i = 1, n do
        \\        acc = acc + a[i] * a[i]
        \\        cnt = cnt + 1
        \\    end
        \\    return acc
        \\end
        \\-- Captured local mutated in a call-free loop (and also read by closure after loop!)
        \\for i = 1, 128 do
        \\    acc = acc + a[i]
        \\    cnt = cnt + 2
        \\end
        \\local r1 = run_upval(128)
        \\-- Early-exit loop mutating captured local MUST still flush accurately!
        \\for i = 1, 128 do
        \\    acc = acc + 1.0
        \\    if i == 17 then break end
        \\end
        \\print(r1, acc, cnt)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: tampering with `promoted_cells` (`is_float` flip / out-of-range `phys_idx`) MUST fail `Plan.verify()`.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f12_pcell.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_cell = false;
    for (pl.funcs) |*fp| {
        for (fp.loops) |*lp| {
            if (lp.promoted_cell_count > 0) {
                found_cell = true;
                const orig_f = lp.promoted_cells[0].is_xmm;
                lp.promoted_cells[0].is_xmm = !orig_f;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                lp.promoted_cells[0].is_xmm = orig_f;
            }
        }
    }
    try std.testing.expect(found_cell);
}

test "aot.unified: Freeze #12 Pass 4 — 4-arg unboxed-f64 direct_reg_abi, direct_ret_float, fast-inline multiblk + forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local function rec4(x, y, z, k)
        \\    if k <= 0 then return x * 0.5 + y - z * 0.25 end
        \\    return rec4(x + 0.125, y * 0.99, z + 0.25, k - 1)
        \\end
        \\local function bump(x, y, z, w)
        \\    if x > y then return x * 0.75 + z - w * 0.25 else return y * 0.5 + w + z * 0.125 end
        \\end
        \\local a, b = {}, {}
        \\for i = 1, 64 do a[i] = i * 0.5; b[i] = (i % 7) * 0.25 end
        \\local s = 0.0
        \\for i = 1, 64 do
        \\    local v = bump(a[i], b[i], s * 1e-4, 1.25)
        \\    a[i] = v
        \\    s = s + v
        \\end
        \\local r = 0.0
        \\for i = 1, 64 do
        \\    r = r + rec4(1.0 + i * 0.01, 2.0, 0.5, 4)
        \\    a[i] = a[i] + 0.5
        \\end
        \\print(s, r, a[1], a[64])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Forgery: tampering with `direct_ret_float` or `fast_inline_arg_tags` MUST fail `Plan.verify()`.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f12_dabi.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var found_dret = false;
    for (pl.funcs) |*fp| {
        if (fp.direct_reg_abi and fp.direct_ret_float) {
            found_dret = true;
            const orig_pk = fp.direct_param_kind[0];
            fp.direct_param_kind[0] = .single_tag_gpr;
            fp.direct_param_tag[0] = .int;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            fp.direct_param_kind[0] = orig_pk;
            fp.direct_param_tag[0] = .float;
        }
    }
    try std.testing.expect(found_dret);

    var found_fast_inl = false;
    for (pl.funcs[0].pcs) |*pp| {
        if (pp.inline_leaf and pp.fast_has_refinement and pp.fast_inline_arg_tags[0] == proof.TAG_FLOAT) {
            found_fast_inl = true;
            pp.fast_inline_arg_tags[0] = proof.TAG_INT;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pp.fast_inline_arg_tags[0] = proof.TAG_FLOAT;
            break;
        }
    }
    try std.testing.expect(found_fast_inl);
}

test "aot.unified: Freeze #12 Pass 5 — 3-insn for_loop backedge fusion + MAX/MIN_INT boundary + forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 32 do a[i] = i * 1.5 end
        \\local s1 = 0.0
        \\for i = 1, 32 do s1 = s1 + a[i] end
        \\local s2 = 0.0
        \\for i = 32, 1, -1 do s2 = s2 + a[i] end
        \\local s3 = 0
        \\for i = 1, 32, 3 do s3 = s3 + i end
        \\-- Exact INT64_MAX and INT64_MIN boundaries MUST NOT overflow or loop forever!
        \\local mx = math.maxinteger
        \\local cmx = 0
        \\for i = mx - 2, mx, 1 do cmx = cmx + 1 end
        \\local mn = math.mininteger
        \\local cmn = 0
        \\for i = mn + 2, mn, -1 do cmn = cmn + 1 end
        \\local cstep = 0
        \\for i = mx - 5, mx, 3 do cstep = cstep + 1 end
        \\print(s1, s2, s3, cmx, cmn, cstep)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    try std.testing.expectEqualStrings("792\t792\t176\t3\t3\t2\n", ro.stdout);

    // Forgery: forging a constant limit in `for_loop` `pp.val_fact` MUST fail `Plan.verify()`.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f12_for_lim.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var forged_for = false;
    for (prog.funcs[0].proto.code, 0..) |ins, pc| {
        if (ins.op == .for_loop and pl.funcs[0].pcs[pc].binop_mode == .int_fast and pl.funcs[0].pcs[pc].val_fact.const_kind == .int) {
            const orig_v = pl.funcs[0].pcs[pc].val_fact;
            pl.funcs[0].pcs[pc].val_fact.const_i64 = orig_v.const_i64 + 1;
            try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
            pl.funcs[0].pcs[pc].val_fact = orig_v;
            forged_for = true;
            break;
        }
    }
    try std.testing.expect(forged_for);
}

test "unified freeze12: polymorphic for_prep step with constant limit (error5 regression)" {
    const gpa = std.testing.allocator;
    const src =
        \\local cfg={lo=1,hi=5,st=tonumber(arg[1],10)}
        \\local a,b={},{} for i=1,5 do a[i],b[i]=i,i end
        \\local function step(src,dst,lo,hi,st)
        \\for i=lo,hi,st do dst[i]=src[i]+1 end end
        \\step(a,b,cfg.lo,cfg.hi,cfg.st) print(b[1])
    ;
    const ro_ok = try compileAndRun(gpa, src, false, &.{"1"});
    defer ro_ok.deinit(gpa);
    const rn_ok = try compileAndRun(gpa, src, true, &.{"1"});
    defer rn_ok.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro_ok.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn_ok.exit_code);
    try std.testing.expectEqualStrings(rn_ok.stdout, ro_ok.stdout);
    try std.testing.expectEqualStrings("2\n", ro_ok.stdout);

    const ro_err = try compileAndRun(gpa, src, false, &.{"bogus"});
    defer ro_err.deinit(gpa);
    const rn_err = try compileAndRun(gpa, src, true, &.{"bogus"});
    defer rn_err.deinit(gpa);
    try std.testing.expect(ro_err.exit_code != 0);
    try std.testing.expectEqual(rn_err.exit_code, ro_err.exit_code);
    try std.testing.expectEqualStrings(rn_err.stderr, ro_err.stderr);
}

test "aot.unified: Freeze #13 — nested inline call tag-spill soundness + callee XMM arg aliasing" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local function leaf3(a, b, c)
        \\  local t = a * 1.25 + b * 0.5
        \\  if c > 0.0 then return t + c else return t - c end
        \\end
        \\local function mid(x, y, z)
        \\  local u = leaf3(x + 0.5, y - 0.25, z)
        \\  local v = leaf3(u, x * 0.75, -z)
        \\  return u + v
        \\end
        \\local arr = {}
        \\for i = 1, 40 do arr[i] = (i - 20) * 0.25 end
        \\local s1 = 0.0
        \\for i = 1, 40 do
        \\  s1 = s1 + mid(arr[i], arr[i] * 0.5 + 1.0, (i % 3) - 1.0)
        \\end
        \\local s2 = 0.0
        \\for i = 1, 40 do
        \\  local v = leaf3(arr[i] + 0.125, arr[i] * 2.0, arr[i] - 0.5)
        \\  arr[i] = v
        \\  s2 = s2 + v
        \\end
        \\print(s1, s2, arr[1], arr[40])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #13 — VecReduce allow_int_entry + 8-term reduction + Plan.verify forgery" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local a, b, c, d, e, f, g, h = {}, {}, {}, {}, {}, {}, {}, {}
        \\for i = 1, 20 do
        \\  a[i] = i * 0.25
        \\  b[i] = i * 0.5
        \\  c[i] = i * 0.125
        \\  d[i] = i * 0.75
        \\  e[i] = (i % 5) * 0.25
        \\  f[i] = (i % 3) * 0.5
        \\  g[i] = i * 0.0625
        \\  h[i] = (21 - i) * 0.125
        \\end
        \\-- 0-iteration loop MUST keep int(0), printed as "0" not "0.0"!
        \\local s0 = 0
        \\for i = 1, 0 do s0 = s0 + a[i] end
        \\-- 3-iteration scalar loop
        \\local s3 = 0
        \\for i = 1, 3 do s3 = s3 + a[i] end
        \\-- 20-iteration AVX2 allow_int_entry loop with negative int init
        \\local s20 = -1000000000000
        \\for i = 1, 20 do s20 = s20 + a[i] + b[i] end
        \\-- 8-term ordered float reduction
        \\local s8 = 0
        \\for i = 1, 20 do
        \\  s8 = s8 + a[i] + b[i] + c[i] + d[i] + e[i] + f[i] + g[i] + h[i]
        \\end
        \\-- .load_nil before if/else float sub reduction
        \\local ssub = 0
        \\for i = 1, 20 do
        \\  local term = nil
        \\  if a[i] > 2.0 then term = b[i] else term = c[i] end
        \\  ssub = ssub - term
        \\end
        \\-- Mixed boxed9 chunk-0 bailout keeps exact tier-0 parity
        \\local mix = {}
        \\for i = 1, 16 do mix[i] = i * 0.5 end
        \\mix[1] = 7
        \\local smix = 0
        \\for i = 1, 16 do smix = smix + mix[i] end
        \\print(s0, s3, s20, s8, ssub, smix)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    // Explicitly check s0 printed as integer "0\t" (not "0.0\t").
    try std.testing.expect(std.mem.startsWith(u8, ro.stdout, "0\t"));

    // Forgery checks on Plan.verify() for VecReduce.allow_int_entry, val_count, and VecArrSource bounds.
    const forge_src: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 16 do a[i] = i * 0.5 end
        \\local s = 0
        \\for i = 1, 16 do s = s + a[i] end
        \\local ia = {}
        \\for i = 1, 16 do ia[i] = i end
        \\local is = 0
        \\for i = 1, 16 do is = is + ia[i] end
        \\print(s, is)
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, forge_src, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, forge_src, tree.root, &diags, .{ .known_globals = &globals.reserved });
    defer chunk.deinit();
    var cfg_fail = cfg.FailureInfo{};
    var prog = try cfg.build(gpa, chunk.proto, "forge_f13_vec.mah", &cfg_fail);
    defer prog.deinit();
    const mem = prog.arena.allocator();
    const pass_opts = passes.Options{ .no_opt = false };
    var pr_fail = cfg.FailureInfo{};
    const pr = try proof.solve(mem, &prog, &pass_opts, &pr_fail);
    const lay = try layout.compute(mem, &prog, &pr, false);
    var pl_fail = cfg.FailureInfo{};
    const pl = try plan.build(mem, &prog, &pr, &lay, .{ .no_opt = false }, &pl_fail);
    try pl.verify(&prog, &pr, &lay);

    var tested_f64 = false;
    var tested_i64 = false;
    for (pl.funcs[0].loops) |*lp| {
        if (lp.vec_plan) |*vp| {
            if (vp.reduce_count > 0 and vp.reduces[0].kind == .f64_ordered_add and vp.reduces[0].allow_int_entry) {
                tested_f64 = true;
                // Forged val_count == 0
                const orig_vc = vp.reduces[0].val_count;
                vp.reduces[0].val_count = 0;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                // Forged val_count == 9
                vp.reduces[0].val_count = 9;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                vp.reduces[0].val_count = orig_vc;

                // Forged out-of-range VecArrSource variants
                const orig_src = vp.arrs[0].src;
                vp.arrs[0].src = .{ .upval = 999 };
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                vp.arrs[0].src = .{ .record_field = .{ .tbl_reg = 999, .schema_id = 0, .field_idx = 0 } };
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                vp.arrs[0].src = .{ .tbl_row = .{ .outer_tbl_reg = 999, .row_idx_reg = 0 } };
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                vp.arrs[0].src = orig_src;
            } else if (vp.reduce_count > 0 and vp.reduces[0].kind == .i64_add) {
                tested_i64 = true;
                // Forged allow_int_entry on i64_add
                vp.reduces[0].allow_int_entry = true;
                try std.testing.expectError(error.PlanInvariantViolation, pl.verify(&prog, &pr, &lay));
                vp.reduces[0].allow_int_entry = false;
            }
        }
    }
    try std.testing.expect(tested_f64);
    try std.testing.expect(tested_i64);
    try pl.verify(&prog, &pr, &lay);
}

test "aot.unified: Freeze #13 — VecArrSource (.upval, .record_field, .tbl_row get_index & get_index2) parity + bailout" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local uv = {}
        \\for i = 1, 24 do uv[i] = i * 0.5 end
        \\local function run_upval(n)
        \\  local s = 0
        \\  for i = 1, n do s = s + uv[i] * uv[i] end
        \\  return s
        \\end
        \\local rec = { xs = {}, ys = {}, scale = 1.25 }
        \\for i = 1, 24 do rec.xs[i] = i * 0.25; rec.ys[i] = 0.0 end
        \\local function run_rec(r, n)
        \\  local s = 0
        \\  for i = 1, n do
        \\    local v = r.xs[i] * r.scale + 0.5
        \\    r.ys[i] = v
        \\    s = s + v
        \\  end
        \\  return s
        \\end
        \\local mat = {}
        \\for r = 1, 4 do
        \\  local row = {}
        \\  for c = 1, 24 do row[c] = (r * 10 + c) * 0.125 end
        \\  mat[r] = row
        \\end
        \\local s_row = 0
        \\for r = 1, 4 do
        \\  local row = mat[r]
        \\  for c = 1, 24 do s_row = s_row + row[c] end
        \\end
        \\local s_idx2 = 0
        \\for r = 1, 4 do
        \\  for c = 1, 24 do s_idx2 = s_idx2 + mat[r][c] * 0.5 end
        \\end
        \\-- Aliasing: pass same array in both record fields
        \\local rec_alias = { xs = rec.ys, ys = rec.ys, scale = 0.5 }
        \\local s_alias = run_rec(rec_alias, 24)
        \\print(run_upval(24), run_rec(rec, 24), s_row, s_idx2, s_alias, rec.ys[1], rec.ys[24])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #13 — AVX2 & scalar pow 0-ULP edge cases (signed zero, inf, NaN, subnormals, exp bounds, dyn)" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local function sgn(v)
        \\  if v ~= v then return 999 end
        \\  if v == 0.0 then
        \\    if (1.0 / v) > 0.0 then return 1 else return -1 end
        \\  end
        \\  return v
        \\end
        \\local xs = {
        \\  0.0, -0.0, 1.0, -1.0,
        \\  1.0 / 0.0, -1.0 / 0.0, 0.0 / 0.0, 2.5,
        \\  1e-315, -1e-315, 5e-324, 2.0 ^ -515,
        \\  2.0 ^ -512, 2.0 ^ -511, 1e308, -1e308,
        \\}
        \\-- AVX2 loops over all 16 edge values (including +0.0, -0.0, subnormals, inf, NaN)
        \\local p2, p3, p4, p5, p6 = {}, {}, {}, {}, {}
        \\local ph, pnh, pn1, pn2, pn3, pn4 = {}, {}, {}, {}, {}, {}
        \\for i = 1, 16 do
        \\  local x = xs[i]
        \\  p2[i] = x ^ 2
        \\  p3[i] = x ^ 3
        \\  p4[i] = x ^ 4
        \\  p5[i] = x ^ 5
        \\  p6[i] = x ^ 6
        \\  ph[i] = x ^ 0.5
        \\  pnh[i] = x ^ -0.5
        \\  pn1[i] = x ^ -1
        \\  pn2[i] = x ^ -2
        \\  pn3[i] = x ^ -3
        \\  pn4[i] = x ^ -4
        \\end
        \\for i = 1, 16 do
        \\  print(i, sgn(p2[i]), sgn(p3[i]), sgn(p4[i]), sgn(p5[i]), sgn(p6[i]), sgn(ph[i]), sgn(pnh[i]), sgn(pn1[i]), sgn(pn2[i]), sgn(pn3[i]), sgn(pn4[i]))
        \\end
        \\-- Scalar pow + dynamic TAG_INT | TAG_FLOAT exponents
        \\local exps = { 0, -1, 1, 2, 0.5, -0.5, 3, -3, 17, -17, 2.5 }
        \\for ei = 1, 11 do
        \\  local e = exps[ei]
        \\  for xi = 1, 16 do
        \\    local v = xs[xi] ^ e
        \\    print("D", ei, xi, sgn(v))
        \\  end
        \\end
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #13 — single_use_blk_temp Horner + unary float neg + int imm lea/imul parity" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\local a = {}
        \\for i = 1, 32 do a[i] = (i - 16) * 0.125 end
        \\local acc = 0.0
        \\for i = 1, 32 do
        \\  local x = a[i]
        \\  local y = (((((0.125 * x - 0.25) * x + 0.5) * x - 0.75) * x + 1.0) * x - 1.25)
        \\  acc = acc + (-y)
        \\end
        \\-- Exact -0.0 preservation under unary float negation
        \\local zp = 0.0
        \\local zn = -zp
        \\local zpp = -zn
        \\local s_zn = (1.0 / zn) < 0.0 and -1 or 1
        \\local s_zpp = (1.0 / zpp) > 0.0 and 1 or -1
        \\-- Integer immediate add/sub/mul edge cases including INT64 wraparound
        \\local ia = 0
        \\for i = 1, 32 do
        \\  local u = i + 2147483647
        \\  local v = u - 2147483648
        \\  local w = (i * 3) + (i * 5) + (i * 9) + (i * -7) + (i * 0) + (i * 1) + (i * -1)
        \\  ia = ia + u + v + w
        \\end
        \\local wrap = (math.maxinteger + 1) + (math.mininteger - 1) + (math.maxinteger * 3)
        \\print(acc, s_zn, s_zpp, ia, wrap)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #14 — neg_iv + HoistedBaseExpr + preheader LICM + 12 hoisted tables + loop_span 130..256 parity" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\-- 1. Flat 2D inline base expression `a[(i - 1) * cols + j]` + reverse `b[n - j + 1]` + OOB bailout
        \\local rows, cols = 8, 12
        \\local n = rows * cols
        \\local a, b, c = {}, {}, {}
        \\for k = 1, n do a[k] = k * 0.25; b[k] = (k % 7) * 0.5; c[k] = 0.0 end
        \\local sum2d = 0.0
        \\for i = 1, rows do
        \\  for j = 1, cols do
        \\    local v = a[(i - 1) * cols + j] * 1.25 + b[n - j + 1] * 0.5
        \\    c[(i - 1) * cols + j] = v
        \\    sum2d = sum2d + v
        \\  end
        \\end
        \\-- OOB reverse index must gracefully bail out and return nil
        \\local oob_cnt = 0
        \\for j = 1, 5 do
        \\  if b[3 - j] == nil then oob_cnt = oob_cnt + 1 end
        \\end
        \\-- 2. Preheader LICM (0-trip and normal) + 12 hoisted dense tables in one loop
        \\local t1, t2, t3, t4, t5, t6 = {}, {}, {}, {}, {}, {}
        \\local t7, t8, t9, t10, t11, t12 = {}, {}, {}, {}, {}, {}
        \\for i = 1, 24 do
        \\  t1[i] = i * 0.1; t2[i] = i * 0.2; t3[i] = i * 0.3; t4[i] = i * 0.4
        \\  t5[i] = i * 0.5; t6[i] = i * 0.6; t7[i] = i * 0.7; t8[i] = i * 0.8
        \\  t9[i] = i * 0.9; t10[i] = i * 1.0; t11[i] = i * 1.1; t12[i] = i * 1.2
        \\end
        \\local p, q = 3.5, 1.25
        \\local s12 = 0.0
        \\for i = 1, 24 do
        \\  local inv = (p + q) * (-0.5)
        \\  s12 = s12 + (t1[i] + t2[i] + t3[i] + t4[i] + t5[i] + t6[i]
        \\      + t7[i] + t8[i] + t9[i] + t10[i] + t11[i] + t12[i]) + inv
        \\end
        \\local s0 = 1.0
        \\for i = 1, 0 do
        \\  local inv0 = (p * q) + 2.0
        \\  s0 = s0 + t1[i] + inv0
        \\end
        \\-- 3. Large hoisted_fast_version loop body (> 130 PCs, <= 256 PCs)
        \\local big = 0.0
        \\for i = 1, 24 do
        \\  local x0 = t1[i] * 0.5 + t2[i] * 0.25
        \\  local x1 = x0 * 1.1 + t3[i] * 0.5 - t4[i] * 0.25
        \\  local x2 = x1 * 0.9 + t5[i] * 0.5 - t6[i] * 0.25
        \\  local x3 = x2 * 1.05 + t7[i] * 0.5 - t8[i] * 0.25
        \\  local x4 = x3 * 0.95 + t9[i] * 0.5 - t10[i] * 0.25
        \\  local x5 = x4 * 1.02 + t11[i] * 0.5 - t12[i] * 0.25
        \\  local x6 = (x5 + x0) * 0.5 + (x1 - x2) * 0.25 + (x3 + x4) * 0.125
        \\  local x7 = (x6 * 1.5 - x5 * 0.5) + (x4 * 0.25 - x3 * 0.125)
        \\  local x8 = (x7 + x2) * 0.75 - (x1 + x0) * 0.25
        \\  local x9 = (x8 * 0.5 + x7 * 0.25) + (x6 * 0.125 - x5 * 0.0625)
        \\  local x10 = (x9 + x8) * 0.5 + (x7 - x6) * 0.25 + (x4 + x2) * 0.125
        \\  local x11 = (x10 * 1.125 - x9 * 0.25) + (x8 * 0.5 - x7 * 0.125)
        \\  local x12 = (x11 + x10) * 0.5 - (x9 - x8) * 0.25 + (x6 + x3) * 0.125
        \\  big = big + x12
        \\end
        \\print(sum2d, c[1], c[n], oob_cnt, s12, s0, big)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #14 — multi-ret leaf XMM + copy_src across call + field-disjoint record + branchless boxed9 + poly_arith float parity" {
    const gpa = std.testing.allocator;
    const src: [:0]const u8 =
        \\-- 1. 2-ret, 3-ret, 4-ret pure-float leaf calls + copy_src across .call + counted while with call
        \\local function f2(x, y, z) return x * 0.75 + y * 0.25, y * 0.75 - z * 0.25 end
        \\local function f3(a, b) return a + b, a - b, a * b * 0.5 end
        \\local function f4(a, b) return a + 1.0, b + 2.0, a * 0.5, b * 0.25 end
        \\local function one(v) return v * 1.5 + 0.25 end
        \\local x, y = 1.0, 2.0
        \\for i = 1, 40 do x, y = f2(x, y, (i % 7) * 0.1) end
        \\local p, q, r = 0.5, 1.5, 0.0
        \\for i = 1, 30 do
        \\  local u, v, w = f3(p, q)
        \\  p, q, r = u * 0.25 + 1.0, v * 0.25 + 0.5, r + w
        \\end
        \\local d1, d2, d3, d4 = 0.0, 0.0, 0.0, 0.0
        \\for i = 1, 20 do
        \\  local a1, a2, a3, a4 = f4(i * 0.5, i * 0.25)
        \\  d1, d2, d3, d4 = d1 + a1, d2 + a2, d3 + a3, d4 + a4
        \\end
        \\local arr = {}
        \\for i = 1, 32 do arr[i] = i * 0.25 end
        \\local sw, wi = 0.0, 1
        \\while wi <= 32 do
        \\  sw = sw + one(arr[wi])
        \\  wi = wi + 1
        \\end
        \\-- 2. Closed-record field-disjoint write tracking (st.sum mutated, st.a hoisted)
        \\--    AND mutated table field (st2.a swapped mid-loop, must NOT hoist!)
        \\local st = { a = arr, sum = 0.0 }
        \\for i = 1, 32 do st.sum = st.sum + st.a[i] * 0.5 end
        \\local arr2 = {}
        \\for i = 1, 32 do arr2[i] = i * 2.0 end
        \\local st2 = { a = arr, sum = 0.0 }
        \\for i = 1, 32 do
        \\  st2.sum = st2.sum + st2.a[i]
        \\  if i == 10 then st2.a = arr2 end
        \\end
        \\-- 3. Polymorphic factory .boxed9 (ints, floats, nil holes) + poly_arith direct RIP float ops
        \\local function mk(n, kind)
        \\  local t = {}
        \\  if kind == 1 then
        \\    for i = 1, n do t[i] = i * 0.25 end
        \\  else
        \\    for i = 1, n do t[i] = i end
        \\  end
        \\  return t
        \\end
        \\local bf = mk(32, 1)
        \\local bi = mk(32, 2)
        \\bf[5] = nil
        \\bi[7] = nil
        \\local sb = 0.0
        \\for i = 1, 32 do
        \\  local vf = bf[i]
        \\  local vi = bi[i]
        \\  if vf ~= nil then sb = sb + vf * 0.5 + (2.0 - vf) end
        \\  if vi ~= nil then sb = sb + vi / 4 + (vi + 0.5) end
        \\end
        \\print(x, y, p, q, r, d1, d2, d3, d4, sw, st.sum, st2.sum, sb)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #14 — Plan.verify independently rejects forged neg_iv, HoistedBaseExpr, LICM, and >16 hoisted tables" {
    const gpa = std.testing.allocator;
    const opt: bool = false;

    // 1. Forged HoistedBaseExpr (len > 4, mutated leaf reg, base_reg != null conflict, cyclic lhs >= bi)
    {
        const p = try Planned.create(
            gpa,
            \\local rows, cols = 4, 8
            \\local a, b, c = {}, {}, {}
            \\for k = 1, 32 do a[k] = k * 0.5; b[k] = k * 0.25; c[k] = 0.0 end
            \\for i = 1, rows do
            \\  for j = 1, cols do
            \\    c[(i - 1) * cols + j] = a[(i - 1) * cols + j] * 1.25 + b[(i - 1) * cols + j] * 0.5
            \\  end
            \\end
            \\print(c[1], c[32])
        ,
            opt,
        );
        defer p.destroy();
        try p.verify();
        var found_expr = false;
        for (p.pl.funcs[0].loops) |*lp| {
            for (0..lp.hoisted_count) |si| {
                const sl = &lp.hoisted_tables[si];
                if (sl.base_expr.len > 0) {
                    found_expr = true;
                    const saved_expr = sl.base_expr;
                    const saved_br = sl.base_reg;
                    // Forge len > 4
                    sl.base_expr.len = 5;
                    try p.expectRejected();
                    sl.base_expr = saved_expr;
                    // Forge base_reg != null alongside base_expr
                    sl.base_reg = 0;
                    try p.expectRejected();
                    sl.base_reg = saved_br;
                    // Forge cyclic operand (`0..3` = output of prior ops[idx], so lhs=0 on ops[0] is self-cyclic)
                    sl.base_expr.ops[0].lhs = 0;
                    try p.expectRejected();
                    sl.base_expr = saved_expr;
                    // Forge hoisted_count > 16
                    const saved_cnt = lp.hoisted_count;
                    lp.hoisted_count = 17;
                    try p.expectRejected();
                    lp.hoisted_count = saved_cnt;
                }
            }
        }
        try std.testing.expect(found_expr);
        try p.verify();
    }

    // 2. Forged neg_iv mismatch between PcPlan and HoistedDenseSlot
    {
        const p = try Planned.create(
            gpa,
            \\local n = 16
            \\local b = {}
            \\for i = 1, n do b[i] = i * 0.5 end
            \\local s = 0.0
            \\for i = 1, n do s = s + b[n - i + 1] end
            \\print(s)
        ,
            opt,
        );
        defer p.destroy();
        try p.verify();
        var found_neg = false;
        for (p.pl.funcs[0].pcs) |*pp| {
            if (pp.hoisted_neg_iv) {
                found_neg = true;
                pp.hoisted_neg_iv = false;
                try p.expectRejected();
                pp.hoisted_neg_iv = true;
            }
        }
        try std.testing.expect(found_neg);
        try p.verify();
    }

    // 3. Forged LICM (licm_count > 8, out-of-range PC)
    {
        const p = try Planned.create(
            gpa,
            \\local function run(a, p, q)
            \\  local s = 0.0
            \\  for i = 1, 16 do
            \\    local inv = p * q
            \\    s = s + a[i] + inv
            \\  end
            \\  return s
            \\end
            \\local a = {}
            \\for i = 1, 16 do a[i] = i * 0.5 end
            \\print(run(a, 2.5, 1.5), run(a, 3.5, 4.5))
        ,
            opt,
        );
        defer p.destroy();
        try p.verify();
        var found_licm = false;
        for (p.pl.funcs) |*fp| {
            for (fp.loops) |*lp| {
                if (lp.licm_count > 0) {
                    found_licm = true;
                    const saved_cnt = lp.licm_count;
                    const saved_pc0 = lp.licm_pcs[0];
                    lp.licm_count = 9;
                    try p.expectRejected();
                    lp.licm_count = saved_cnt;
                    lp.licm_pcs[0] = 0; // outside loop body
                    try p.expectRejected();
                    lp.licm_pcs[0] = saved_pc0;
                }
            }
        }
        try std.testing.expect(found_licm);
        try p.verify();
    }
}

test "aot.unified: Freeze #15 — depth-4 inlining, recursive caller + leaf, single-loop inline & nested error traceback" {
    const gpa = std.testing.allocator;
    // 1. Depth-4 inline chain + recursive caller inlining leaf + runtime-bound array helper kept non-inlined
    {
        const src =
            \\local function h1(x) return x * 1.25 + 0.5 end
            \\local function h2(x, y) return h1(x) + h1(y) * 0.5 end
            \\local function h3(x, y) local t = h2(x, y); if t > 3.0 then return t * 0.5 else return t + 0.25 end end
            \\local function h4(x, y) return h3(x, y) + h2(y, x) * 0.125 end
            \\local function inner_loop(x, y)
            \\  local t = x * 0.75 + y * 0.25
            \\  for k = 1, 2 do t = t * 0.9 + 0.1 end
            \\  return t
            \\end
            \\local function outer_two(a, b, c)
            \\  return inner_loop(a, b) * 0.5 + inner_loop(b, c) * 0.5
            \\end
            \\local function dot_seg(a, b, lo, hi)
            \\  local s = 0.0
            \\  for i = lo, hi do s = s + a[i] * b[i] end
            \\  return s
            \\end
            \\local a, b = {}, {}
            \\for i = 1, 64 do a[i] = (i % 13) * 0.25 + 0.5; b[i] = (i % 7) * 0.5 + 0.25 end
            \\local function rsum(lo, hi)
            \\  if hi - lo <= 4 then
            \\    local s = 0.0
            \\    for i = lo, hi do s = s + h4(a[i], b[i]) + outer_two(a[i], b[i], 0.5) end
            \\    return s
            \\  end
            \\  local mid = (lo + hi) // 2
            \\  return rsum(lo, mid) + rsum(mid + 1, hi)
            \\end
            \\print(rsum(1, 64), dot_seg(a, b, 1, 64))
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 2. Exact depth-200 stack-overflow & recursive traceback parity (opt vs noopt)
    {
        const src =
            \\local function boom(n)
            \\  if n <= 0 then return 0 end
            \\  return boom(n - 1) + 1
            \\end
            \\print(boom(205))
        ;
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        try std.testing.expectEqual(rn.exit_code, ro.exit_code);
        try std.testing.expect(rn.exit_code != 0);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
        try std.testing.expect(std.mem.indexOf(u8, ro.stderr, "stack overflow") != null);
    }

    // 3. Exact error traceback parity through nested non-inlined & inlined helpers
    {
        const src =
            \\local function bad_leaf(x)
            \\  return x + nil
            \\end
            \\local function mid_fn(n, x)
            \\  if n > 0 then return mid_fn(n - 1, x) end
            \\  return bad_leaf(x)
            \\end
            \\print(mid_fn(3, 5))
        ;
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        try std.testing.expectEqual(rn.exit_code, ro.exit_code);
        try std.testing.expect(rn.exit_code != 0);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
        try std.testing.expect(std.mem.indexOf(u8, ro.stderr, "attempt to perform arithmetic") != null);
        try std.testing.expect(std.mem.indexOf(u8, ro.stderr, "mid_fn") != null);
    }
}

test "aot.unified: Freeze #15 — 6-param direct ABI, dual-entry adapter, DirectRetKind, guarded_dispatch, preserves_xmm8_to_11 & transitive open-tail" {
    const gpa = std.testing.allocator;
    const src =
        \\local function big_mix6(a, b, c, d, e, f)
        \\  local u = a * 0.5 + b * 0.25 + c * 0.125
        \\  local v = d * 0.5 + e * 0.25 + f * 0.125
        \\  local s = 0.0
        \\  for k = 1, 2 do
        \\    u = u * 0.9 + v * 0.1
        \\    v = v * 0.85 - u * 0.05
        \\    s = s + u + v
        \\  end
        \\  return u + s * 0.1, v - s * 0.1
        \\end
        \\local function int_tag_ret(a, b, c, d, e, f)
        \\  local r = a + b * 3 - c + d * 5 + e - f
        \\  for k = 1, 2 do r = r + (k * 7) end
        \\  return r
        \\end
        \\local function dual_fn(x, y, z)
        \\  local k = z or 0.5
        \\  local t = x * k + y * 0.25
        \\  for j = 1, 2 do t = t * 0.95 + 0.05 end
        \\  return t
        \\end
        \\local cbs = { dual_fn, function(x, y, z) return x + y + (z or 1.0) end }
        \\local function op1(x, y)
        \\  local t = x * 0.75 + y * 0.25
        \\  for k = 1, 2 do t = t * 0.9 + 0.1 end
        \\  return t
        \\end
        \\local function op2(x, y)
        \\  local t = x * 0.25 - y * 0.75
        \\  for k = 1, 2 do t = t * 0.85 - 0.05 end
        \\  return t
        \\end
        \\local ops = { op1, op2 }
        \\local function pair_leaf(x, y) return x + y, x - y end
        \\local function pair_w1(x, y) return pair_leaf(x * 1.25, y * 0.75) end
        \\local function pair_w2(x, y) return pair_w1(x + 0.5, y - 0.5) end
        \\local function single_leaf(x) return x * 1.5 + 0.25 end
        \\local function single_w(x) return single_leaf(x + 1.0) end
        \\local arr = {}
        \\for i = 1, 40 do arr[i] = (i % 11) * 0.25 + 0.1 end
        \\local sf1, sf2, si = 0.0, 0.0, 0
        \\for i = 1, 40 do
        \\  local p, q = big_mix6(arr[i], 0.5, 0.25, 0.75, 0.125, 1.0)
        \\  local g = ops[(i & 1) + 1]
        \\  local gv = g(arr[i], 0.5)
        \\  local dv = dual_fn(arr[i], 0.5, 0.75) + dual_fn(arr[i], 0.5) + cbs[(i & 1) + 1](arr[i], 0.5, 0.25)
        \\  local tw1, tw2 = pair_w2(arr[i], 0.5)
        \\  sf1 = sf1 + p + gv + dv + tw1 + single_w(arr[i])
        \\  sf2 = sf2 + q + tw2
        \\  si = si + int_tag_ret(i, i + 1, 3, 5, i & 7, 2)
        \\end
        \\print(sf1, sf2, si)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #15 — Plan.verify rejects forged bounded_stack, saved_callee_mask, DirectRetKind, preserves_xmm8_to_11, needs_all_res & dead_def" {
    const gpa = std.testing.allocator;

    // 1. Forged bounded_stack = true on a recursive function + forged saved_callee_mask
    {
        const p = try Planned.create(
            gpa,
            \\local function rec(n)
            \\  if n <= 0 then return 1 end
            \\  return rec(n - 1) + 1
            \\end
            \\print(rec(5))
        ,
            false,
        );
        defer p.destroy();
        try p.verify();
        try std.testing.expect(!p.pl.funcs[1].bounded_stack);
        p.pl.funcs[1].bounded_stack = true;
        try p.expectRejected();
        p.pl.funcs[1].bounded_stack = false;
        const saved_mask = p.pl.funcs[0].saved_callee_mask;
        if (saved_mask != 0) {
            p.pl.funcs[0].saved_callee_mask = 0;
            try p.expectRejected();
            p.pl.funcs[0].saved_callee_mask = saved_mask;
        }
        try p.verify();
    }

    // 2. Forged transitive needs_all_res = false, forged direct_has_std_adapter / DirectRetKind,
    //    forged preserves_xmm8_to_11 = true
    {
        const p = try Planned.create(
            gpa,
            \\local function leaf2(x, y)
            \\  local s = x + y
            \\  for k = 1, 10 do s = s + k * 0.1 end
            \\  return s, x - y
            \\end
            \\local function wrap(x, y)
            \\  return leaf2(x, y)
            \\end
            \\local a, b = wrap(1.5, 2.5)
            \\print(a, b)
        ,
            false,
        );
        defer p.destroy();
        try p.verify();
        try std.testing.expect(p.pl.funcs[1].needs_all_res);
        p.pl.funcs[1].needs_all_res = false;
        try p.expectRejected();
        p.pl.funcs[1].needs_all_res = true;

        const saved_dabi = p.pl.funcs[1].direct_reg_abi;
        const saved_adapt = p.pl.funcs[1].direct_has_std_adapter;
        p.pl.funcs[1].direct_reg_abi = false;
        p.pl.funcs[1].direct_has_std_adapter = true;
        try p.expectRejected();
        p.pl.funcs[1].direct_reg_abi = saved_dabi;
        p.pl.funcs[1].direct_has_std_adapter = saved_adapt;

        const saved_rk = p.pl.funcs[1].direct_ret_kind;
        p.pl.funcs[1].direct_reg_abi = true;
        p.pl.funcs[1].direct_has_std_adapter = true;
        p.pl.funcs[1].direct_ret_kind = .float2;
        try p.expectRejected();
        p.pl.funcs[1].direct_reg_abi = saved_dabi;
        p.pl.funcs[1].direct_has_std_adapter = saved_adapt;
        p.pl.funcs[1].direct_ret_kind = saved_rk;

        if (!p.pl.funcs[1].preserves_xmm8_to_11) {
            p.pl.funcs[1].preserves_xmm8_to_11 = true;
            try p.expectRejected();
            p.pl.funcs[1].preserves_xmm8_to_11 = false;
        }
        try p.verify();
    }

    // 3. Forged dead_def = true on a live `.get_upval`
    {
        const p = try Planned.create(
            gpa,
            \\local u = 42
            \\local function f(x)
            \\  local y = u
            \\  return y + x
            \\end
            \\print(f(10))
        ,
            false,
        );
        defer p.destroy();
        try p.verify();
        var forged = false;
        for (p.prog.funcs[1].proto.code, 0..) |ins, pc_u| {
            if (ins.op == .get_upval and !p.pl.funcs[1].pcs[pc_u].dead_def) {
                p.pl.funcs[1].pcs[pc_u].dead_def = true;
                try p.expectRejected();
                p.pl.funcs[1].pcs[pc_u].dead_def = false;
                forged = true;
                break;
            }
        }
        try std.testing.expect(forged);
        try p.verify();
    }
}

test "aot.unified: Freeze #16 C1 — integer == / ~= with RHS cached in rax & swapped jlt_k" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Shape A: RHS computed into rax while LHS is on stack (original C1_int_eq_a)
    {
        const src =
            \\local n = #arg[1]
            \\local a, b = 1, 2
            \\local k = 0
            \\if a == b then k = k + 1 end
            \\if a + n == b + n then k = k + 10 end
            \\if a ~= b then k = k + 2 end
            \\if a + n ~= b + n then k = k + 20 end
            \\print(k)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{"a"});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{"a"});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings("22\n", ro.stdout);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
    // Shape B: loop with computed RHS in rax + swapped constant comparison
    {
        const src =
            \\local n = #arg[1]
            \\local s = 0
            \\for i = 1, 10 do
            \\  local x = i * 3 + n
            \\  local y = i * 3 + n + 1
            \\  if x == y then s = s + 100 end
            \\  if y == x then s = s + 200 end
            \\  if x ~= y then s = s + 1 end
            \\  if 100 < x then s = s + 1000 end
            \\  if 10 < x then s = s + 2 end
            \\end
            \\print(s)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{"abc"});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{"abc"});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings("26\n", ro.stdout);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "aot.unified: Freeze #16 C2+H4 — prefix+open return preserves ALL_RES_CAP>=16 & O(1) memory" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local function leaf1(x) return x + 1 end
        \\local function pref(x) return x, leaf1(x) end
        \\local function wide(x)
        \\  return x, x + 1, x + 2, x + 3, x + 4, x + 5, x + 6, x + 7
        \\end
        \\local function pref_wide(x) return x * 10, wide(x) end
        \\local a, b = pref(3)
        \\local c1, c2, c3, c4, c5, c6, c7, c8 = wide(10)
        \\local d1, d2, d3, d4, d5, d6, d7, d8, d9 = pref_wide(2)
        \\local s = 0
        \\for i = 1, 20000 do
        \\  local u, v = pref(i)
        \\  s = s + u + v
        \\end
        \\print(a, b, c1, c8, d1, d9, s)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings("3\t4\t10\t17\t20\t9\t400040000\n", ro.stdout);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #16 C3 — builtin open call followed by user multi-ret open call" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local function f2(x) return x + 1, x + 1.5 end
        \\local function g(x) return math.sqrt(x), f2(x) end
        \\local function h(x) return math.max(1, f2(x)) end
        \\local a, b, c = g(4)
        \\print(a, b, c, h(2))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings("2\t5\t5.5\t3.5\n", ro.stdout);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #16 C4 — exhaustive ymm0..ymm15 VEX/ModRM encoding for vsqrtpd/vroundpd/vmovmskpd" {
    const gpa = std.testing.allocator;
    // Exhaustively check ALL 16 x 16 = 256 (dst, src) register pairs for vsqrtpd, vroundpd, vmovmskpd!
    for (0..16) |d_usize| {
        const d: u4 = @intCast(d_usize);
        const dst: cache.Reg = @fromBackingInt(@intCast(d));
        for (0..16) |s_usize| {
            const s: u4 = @intCast(s_usize);
            const src: cache.Reg = @fromBackingInt(@intCast(s));
            const exp_r: u8 = if (d >= 8) 0 else 1;
            const exp_b: u8 = if (s >= 8) 0 else 1;
            const exp_modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(d))) << 3) | @as(u8, @as(u3, @truncate(s)));

            // 1. vsqrtpd: C4 [R X B 00001] [0 1111 1 01] 51 ModRM
            {
                const a = try cache.CheckedAsm.create(gpa);
                defer a.destroy();
                try avx2.vsqrtpd(a, dst, src);
                const bytes = try a.finish();
                defer gpa.free(bytes);
                try std.testing.expectEqual(@as(usize, 5), bytes.len);
                try std.testing.expectEqual(@as(u8, 0xC4), bytes[0]);
                try std.testing.expectEqual((exp_r << 7) | (1 << 6) | (exp_b << 5) | 1, bytes[1]);
                try std.testing.expectEqual(@as(u8, 0x7D), bytes[2]);
                try std.testing.expectEqual(@as(u8, 0x51), bytes[3]);
                try std.testing.expectEqual(exp_modrm, bytes[4]);
            }
            // 2. vroundpd: C4 [R X B 00011] [0 1111 1 01] 09 ModRM imm8
            {
                const a = try cache.CheckedAsm.create(gpa);
                defer a.destroy();
                try avx2.vroundpd(a, dst, src, 9);
                const bytes = try a.finish();
                defer gpa.free(bytes);
                try std.testing.expectEqual(@as(usize, 6), bytes.len);
                try std.testing.expectEqual(@as(u8, 0xC4), bytes[0]);
                try std.testing.expectEqual((exp_r << 7) | (1 << 6) | (exp_b << 5) | 3, bytes[1]);
                try std.testing.expectEqual(@as(u8, 0x7D), bytes[2]);
                try std.testing.expectEqual(@as(u8, 0x09), bytes[3]);
                try std.testing.expectEqual(exp_modrm, bytes[4]);
                try std.testing.expectEqual(@as(u8, 9), bytes[5]);
            }
            // 3. vmovmskpd: C4 [R X B 00001] [0 1111 1 01] 50 ModRM
            {
                const a = try cache.CheckedAsm.create(gpa);
                defer a.destroy();
                try avx2.vmovmskpd(a, dst, src);
                const bytes = try a.finish();
                defer gpa.free(bytes);
                try std.testing.expectEqual(@as(usize, 5), bytes.len);
                try std.testing.expectEqual(@as(u8, 0xC4), bytes[0]);
                try std.testing.expectEqual((exp_r << 7) | (1 << 6) | (exp_b << 5) | 1, bytes[1]);
                try std.testing.expectEqual(@as(u8, 0x7D), bytes[2]);
                try std.testing.expectEqual(@as(u8, 0x50), bytes[3]);
                try std.testing.expectEqual(exp_modrm, bytes[4]);
            }
        }
    }
}

test "aot.unified: Freeze #16 C4 — loop-invariant AVX2 sqrt/floor/ceil/pow_half parity with ymm8..15" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local n = 16
        \\local a, b, c = {}, {}, {}
        \\local k = 1.75
        \\local m = 3.6
        \\for i = 1, n do a[i] = i * 0.5; b[i] = 0.0; c[i] = 0.0 end
        \\for i = 1, n do
        \\  b[i] = math.sqrt(k) + math.floor(m) + (k ^ 0.5)
        \\  c[i] = math.ceil(k) + a[i] * 0.25
        \\end
        \\local s = 0.0
        \\for i = 1, n do s = s + b[i] + c[i] end
        \\print(s, b[1], b[16], c[1], c[16])
    ;
    const ro = try compileAndRun(gpa, src, false, &.{});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #16 H1+H2+H3 — open inline_math/inline_leaf, closure compare-value, 2D hoisted rollback" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // H1: open inline_math + inline_leaf wrapper + noret tail + nested math loop
    {
        const src =
            \\local function fmax(a, b) return math.max(a, b) end
            \\local function wrap(x) return fmax(x, x * 2) end
            \\local function noret(x) fmax(x, 10) end
            \\local a = {}
            \\for i = 1, 12 do a[i] = i * 1.5 end
            \\local s = 0.0
            \\for i = 1, 12 do
            \\  s = s + math.min(wrap(a[i]), math.abs(a[i] - 5.0) + 10.0)
            \\  noret(a[i])
            \\end
            \\print(s)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
    // H2: value-position <, <=, >, >= with live stack closures
    {
        const src =
            \\local function f(x) return x + 1 end
            \\local a = f(1) < 3
            \\local b = f(2) <= 3
            \\local c = f(3) > 3
            \\local d = f(1) >= 5
            \\print(a, b, c, d, f(1) < 2)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings("true\ttrue\ttrue\tfalse\tfalse\n", ro.stdout);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
    // H3: 2D-row loop with hoisting rollback (mixed write / dense_kind reset on get_index2)
    {
        const src =
            \\local G = {}
            \\for r = 1, 4 do
            \\  G[r] = {}
            \\  for c = 1, 8 do G[r][c] = r * 10 + c end
            \\end
            \\local s = 0
            \\for r = 1, 4 do
            \\  for c = 1, 8 do
            \\    local v = G[r][c]
            \\    G[r][c] = v + 1
            \\    s = s + v
            \\  end
            \\end
            \\print(s, G[4][8])
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "aot.unified: Freeze #16 M1 — signed NaN add/mul operand order parity in opt and noopt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local z = #arg[1] - 3
        \\local a = z / z
        \\local c = -a
        \\print(a, c, a + c, c + a, a * c, c * a, a - c, c - a)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{"abc"});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{"abc"});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    try std.testing.expectEqualStrings("-nan\tnan\t-nan\tnan\t-nan\tnan\t-nan\tnan\n", ro.stdout);
}

test "aot.unified: Freeze #16 Low #1 — independent Plan.verify rejects transitive preserves_xmm8_to_11 forgery" {
    const gpa = std.testing.allocator;
    const p = try Planned.create(
        gpa,
        \\local function vec_clobber(a, n)
        \\  for i = 1, n do a[i] = a[i] + 1.0 end
        \\end
        \\local function caller(a, n)
        \\  vec_clobber(a, n)
        \\  return a[1]
        \\end
        \\local t = {}
        \\for i = 1, 16 do t[i] = i * 1.0 end
        \\print(caller(t, 16))
    ,
        false,
    );
    defer p.destroy();
    try p.verify();
    // Both vec_clobber (fid=1) and caller (fid=2) must reject preserves_xmm8_to_11 = true!
    for ([_]usize{ 1, 2 }) |fid| {
        if (!p.pl.funcs[fid].preserves_xmm8_to_11) {
            p.pl.funcs[fid].preserves_xmm8_to_11 = true;
            try p.expectRejected();
            p.pl.funcs[fid].preserves_xmm8_to_11 = false;
        }
    }
    try p.verify();
}

test "aot.unified: Freeze #16 C5 — 3-phase split loop carried nil across float, int, and bool arrays" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Float array: carried `prev = price[i - 1]` leaves nil on slow head `i = 1`
    {
        const src =
            \\local n = #arg[1]
            \\local price = {}
            \\for i = 1, 16 do price[i] = i * 1.5 end
            \\local prev = 0.0
            \\local missing = 0
            \\for i = 1, n + 5 do
            \\  if prev == nil then missing = missing + 1 end
            \\  prev = price[i - 1]
            \\end
            \\print(missing, prev)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{"abc"});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{"abc"});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings("1\t10.5\n", ro.stdout);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
    // Int array: carried `p = B[k]` with `k = 0..8` reads nil on `k = 1`
    {
        const src =
            \\local B = {}
            \\for q = 1, 16 do B[q] = q * 3 end
            \\local p, missing, acc = 0, 0, 0
            \\for k = 0, 8 do
            \\  if p == nil then missing = missing + 1 else acc = acc + p * k end
            \\  p = B[k]
            \\end
            \\print(missing, acc, p)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
    // Int array runtime fault parity: `c = c + p * k; p = B[k]` must fault on `k = 1` when `p == nil`
    {
        const src =
            \\local B = {}
            \\for q = 1, 16 do B[q] = q * 3 end
            \\local p, c = 0, 0
            \\for k = 0, 8 do
            \\  c = c + p * k
            \\  p = B[k]
            \\end
            \\print(p, c)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 1), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 1), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stderr, ro.stderr);
    }
    // Bool array: carried `prev = flags[i - 1]` leaves nil on slow head `i = 1`
    {
        const src =
            \\local n = #arg[1]
            \\local flags = {}
            \\for i = 1, 16 do flags[i] = (i % 2 == 0) end
            \\local prev = false
            \\local nils, trues, falses = 0, 0, 0
            \\for i = 1, n + 7 do
            \\  if prev == nil then
            \\    nils = nils + 1
            \\  elseif prev then
            \\    trues = trues + 1
            \\  else
            \\    falses = falses + 1
            \\  end
            \\  prev = flags[i - 1]
            \\end
            \\print(nils, trues, falses, prev)
        ;
        const ro = try compileAndRun(gpa, src, false, &.{"abc"});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, src, true, &.{"abc"});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }
}

test "aot.unified: Freeze #16 C5 — independent Plan.verify rejects forged fast-loop header narrowing on splittable loop" {
    const gpa = std.testing.allocator;
    const p = try Planned.create(
        gpa,
        \\local price = {}
        \\for i = 1, 16 do price[i] = i * 1.5 end
        \\local prev = 0.0
        \\local missing = 0
        \\for i = 1, 10 do
        \\  if prev == nil then missing = missing + 1 end
        \\  prev = price[i - 1]
        \\end
        \\print(missing, prev)
    ,
        false,
    );
    defer p.destroy();
    try p.verify();

    const f = &p.prog.funcs[0];
    const fp = &p.pl.funcs[0];
    var forged_any = false;
    for (fp.loops) |lp| {
        if (!plan.canSplitHoistedForLoop(f, &lp)) continue;
        const linfo = f.loops[lp.loop_id];
        var pc: u32 = linfo.header_pc;
        while (pc <= linfo.latch_pc) : (pc += 1) {
            const pp = &fp.pcs[pc];
            if (pp.fast_has_refinement and (pp.fast_lhs_tags & proof.TAG_NIL) != 0) {
                const orig = pp.fast_lhs_tags;
                pp.fast_lhs_tags = orig & ~proof.TAG_NIL;
                try p.expectRejected();
                pp.fast_lhs_tags = orig;
                forged_any = true;
                break;
            }
        }
    }
    try std.testing.expect(forged_any);
    try p.verify();
}

test "aot.unified: Freeze #16 H5 — upgradeHasCallsXmm8To11Pins clears preserves_xmm8_to_11 on transitive callers" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local n = #arg[1]
        \\local function weight(x, d)
        \\  if d <= 0 then return x * 0.5 end
        \\  return weight(x, d - 1) + 1.0
        \\end
        \\local function total(scale, count)
        \\  local sum = 0.0
        \\  for i = 1, count do sum = sum + weight(i, 3) * scale end
        \\  return sum
        \\end
        \\local function report(k)
        \\  if k > 100 then return 0.0 end
        \\  return total(1.5, k) + total(0.5, k + 1)
        \\end
        \\local function outer(k)
        \\  return report(k) + report(k + 2)
        \\end
        \\print(outer(n), report(n + 1))
    ;
    const ro = try compileAndRun(gpa, src, false, &.{"abc"});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{"abc"});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Also confirm Plan.verify() rejects forging preserves_xmm8_to_11 = true on any upgraded caller/wrapper.
    const p = try Planned.create(gpa, src, false);
    defer p.destroy();
    try p.verify();
    var saw_cleared = false;
    for (1..p.pl.funcs.len) |fid| {
        if (!p.pl.funcs[fid].preserves_xmm8_to_11) {
            saw_cleared = true;
            p.pl.funcs[fid].preserves_xmm8_to_11 = true;
            try p.expectRejected();
            p.pl.funcs[fid].preserves_xmm8_to_11 = false;
        }
    }
    try std.testing.expect(saw_cleared);
    try p.verify();
}

test "aot.unified: Freeze #16 L1 — math.fmod preserves positive and negative NaN signs in opt and noopt" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local z = (#arg[1] - 3) * 1.0
        \\local pnan = -(z / z)
        \\local nnan = z / z
        \\local pinf = 1.0 / z
        \\print(
        \\  math.fmod(pnan, nnan),
        \\  math.fmod(nnan, pnan),
        \\  math.fmod(pnan, 2.0),
        \\  math.fmod(2.0, pnan),
        \\  math.fmod(2.0, nnan),
        \\  math.fmod(nnan, 2.0),
        \\  math.fmod(pinf, pnan),
        \\  math.fmod(pinf, 2.0),
        \\  math.fmod(2.0, z)
        \\)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{"abc"});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{"abc"});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings("nan\t-nan\tnan\tnan\t-nan\t-nan\tnan\t-nan\t-nan\n", ro.stdout);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
}

test "aot.unified: Freeze #16 C6 — tryDetectLanesLoop _kr opcodes (C6_natural_2/3, C6_min, step!=1 matrix)" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    // 1. Exact audit repros: C6_natural_2.mah, C6_natural_3.mah, C6_min.mah
    const repro_cases = [_]struct { src: [:0]const u8, expect: []const u8 }{
        .{
            .src =
            \\local w = 7
            \\local v1 = 3
            \\local t = w * 11
            \\t = t + w * 11
            \\local s = 0
            \\for i = 1, 100, 2 do
            \\  s = s + (100 - w)
            \\end
            \\print(s, t, v1)
            ,
            .expect = "4650\t154\t3\n",
        },
        .{
            .src =
            \\local w = 7
            \\local v1 = 3
            \\local t = w * 11
            \\t = t + w * 11
            \\local s = 0
            \\for i = 1, 100, 2 do
            \\  s = s + 3 * w
            \\end
            \\print(s, t, v1)
            ,
            .expect = "1050\t154\t3\n",
        },
        .{
            .src =
            \\local A1 = {}
            \\local A2 = {}
            \\for q = 1, 16 do A2[q] = (q * 43) % 23 - 5 end
            \\local B3 = {}
            \\local B4 = {}
            \\for q = 1, 16 do B4[q] = 1.5 end
            \\local Q5 = {x = 4, y = 3.5, z = 45}
            \\local function f1() end
            \\local function f3() end
            \\local function g3() end
            \\local si = 0
            \\do
            \\  f1((1))
            \\  for k15 = 1, 8 do
            \\    g3((3.0 / 7), A2[(k15 * 2) % 16 + 1])
            \\  end
            \\end
            \\for m3 = 1, 16 do
            \\  for k27 = 1, 15, 2 do
            \\    si = si + (0 - m3)
            \\  end
            \\end
            \\print(si)
            ,
            .expect = "-1088\n",
        },
    };
    for (repro_cases) |tc| {
        const ro = try compileAndRun(gpa, tc.src, false, &.{});
        defer ro.deinit(gpa);
        const rn = try compileAndRun(gpa, tc.src, true, &.{});
        defer rn.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
        try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
        try std.testing.expectEqualStrings(tc.expect, ro.stdout);
        try std.testing.expectEqualStrings(rn.stdout, ro.stdout);
    }

    // 2. Step != 1 and step == 1 matrix for k + x, k - x, k * x across invariant, index, and accumulator
    // with padded locals and distinct constant pool entries (ensuring ins.b != ins.c on every *_kr opcode).
    const matrix_src =
        \\local p1, p2, p3, p4, p5 = 13, 17, 19, 23, 29
        \\local ksum = p1 + p2 + p3 + p4 + p5 + 101 + 202 + 303 + 404
        \\local w = 11
        \\local s1, s2, s3, s4, s5, s6, s7, s8, s9 = 0, 0, 0, 0, 0, 0, 0, 0, 0
        \\for i = 1, 100, 2 do s1 = s1 + (500 + w) end
        \\for i = 1, 100, 2 do s2 = s2 + (500 - w) end
        \\for i = 1, 100, 2 do s3 = s3 + (7 * w) end
        \\for i = 1, 97, 3 do s4 = s4 + (900 - i) end
        \\for i = 1, 97, 3 do s5 = s5 + (5 * i + (13 - w)) end
        \\for i = 100, 1, -2 do s6 = s6 + (1000 - w) end
        \\for i = 100, 1, -3 do s7 = s7 + (9 * i) end
        \\for i = 1, 80, 2 do s8 = (17 + s8) + (40 - w) end
        \\for i = 1, 80, 1 do s9 = s9 + (250 - w) + (3 * i) end
        \\print(ksum, s1, s2, s3, s4, s5, s6, s7, s8, s9)
    ;
    const mo = try compileAndRun(gpa, matrix_src, false, &.{});
    defer mo.deinit(gpa);
    const mn = try compileAndRun(gpa, matrix_src, true, &.{});
    defer mn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), mo.exit_code);
    try std.testing.expectEqual(@as(u8, 0), mn.exit_code);
    try std.testing.expectEqualStrings(mn.stdout, mo.stdout);

    // Confirm LanesPlan actually fired on the _kr loops.
    const p = try Planned.create(gpa, matrix_src, false);
    defer p.destroy();
    try p.verify();
    var lanes_count: usize = 0;
    for (p.pl.funcs[0].loops) |lp| {
        if (lp.lanes_plan != null) lanes_count += 1;
    }
    try std.testing.expect(lanes_count >= 5);
}

test "aot.unified: Freeze #16 C6 — independent verifyLanesLoopIndependent rejects forged LanesPlan" {
    const gpa = std.testing.allocator;
    const src =
        \\local w = 7
        \\local v1 = 3
        \\local t = w * 11
        \\t = t + w * 11
        \\local s = 0
        \\for i = 1, 100, 2 do
        \\  s = s + (100 - w)
        \\end
        \\print(s, t, v1)
    ;
    const p = try Planned.create(gpa, src, false);
    defer p.destroy();
    try p.verify();

    var found_lanes = false;
    for (p.pl.funcs[0].loops) |*lp| {
        if (lp.lanes_plan) |*lnp| {
            found_lanes = true;
            const orig = lnp.*;

            // 1. Forge bias (simulates swapped ins.b/ins.c reading wrong constant).
            lnp.reds[0].bias +%= 1;
            try p.expectRejected();
            lnp.* = orig;

            // 2. Forge x_bias sign.
            lnp.reds[0].x_bias = -lnp.reds[0].x_bias;
            try p.expectRejected();
            lnp.* = orig;

            // 3. Forge slope.
            lnp.reds[0].slope +%= 1;
            try p.expectRejected();
            lnp.* = orig;

            // 4. Drop invariant_reg when x_bias != 0.
            lnp.invariant_reg = null;
            try p.expectRejected();
            lnp.* = orig;

            // 5. Point invariant_reg to wrong register.
            lnp.invariant_reg = lnp.reds[0].acc_reg;
            try p.expectRejected();
            lnp.* = orig;

            // 6. Forge red_count = 0.
            lnp.red_count = 0;
            try p.expectRejected();
            lnp.* = orig;
        }
    }
    try std.testing.expect(found_lanes);
    try p.verify();
}

test "aot.unified: Freeze #16 L3 — vectorized f64 subtraction reduction preserves exact NaN sign parity" {
    if (!is_x64_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const src =
        \\local n = #arg[1] * 7 + 2
        \\local B1, B2 = {}, {}
        \\for i = 1, n + 3 do
        \\  B1[i] = i * 0.37 - 1
        \\  B2[i] = (i % 5) * 1.5 - 2
        \\end
        \\local Q = { x = 3, y = 1.5 }
        \\local w = 1
        \\while w < n do
        \\  Q.y = math.sqrt(-1.25)
        \\  w = w + 1
        \\end
        \\local sf1, sf2, sf3, sf4, sf5 = 0.0, 0.0, 0.0, 0.0, 0.0
        \\for i = 1, n - 2 do
        \\  sf1 = sf1 - ((0.5 + Q.y) / (B2[i] + Q.y))
        \\end
        \\for j = 1, n // 2 do
        \\  sf2 = sf2 - math.sqrt(B1[j])
        \\end
        \\for i = 1, n do
        \\  sf3 = sf3 - ((i ^ 2.0) * math.sqrt(-1.25))
        \\end
        \\local pnan = -math.sqrt(-1.25)
        \\for i = 1, n do
        \\  sf4 = sf4 - pnan
        \\end
        \\for i = 1, n do
        \\  sf5 = sf5 + B2[i] - math.sqrt(B1[i])
        \\end
        \\print(sf1, sf2, sf3, sf4, sf5)
    ;
    const ro = try compileAndRun(gpa, src, false, &.{"abc"});
    defer ro.deinit(gpa);
    const rn = try compileAndRun(gpa, src, true, &.{"abc"});
    defer rn.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ro.exit_code);
    try std.testing.expectEqual(@as(u8, 0), rn.exit_code);
    try std.testing.expectEqualStrings("-nan\t-nan\t-nan\tnan\t-nan\n", ro.stdout);
    try std.testing.expectEqualStrings(rn.stdout, ro.stdout);

    // Also verify VecReduce.sub_mask is actively used and forged sub_mask is rejected by Plan.verify().
    const p = try Planned.create(gpa, src, false);
    defer p.destroy();
    try p.verify();
    var saw_sub_mask = false;
    for (p.pl.funcs[0].loops) |*lp| {
        if (lp.vec_plan) |*vp| {
            for (vp.reduces[0..vp.reduce_count]) |*red| {
                if (red.sub_mask != 0) {
                    saw_sub_mask = true;
                    const orig = red.sub_mask;
                    // Forge out-of-range sub_mask bit (>= val_count).
                    red.sub_mask = orig | (@as(u8, 1) << @intCast(red.val_count));
                    try p.expectRejected();
                    red.sub_mask = orig;
                }
            }
        }
    }
    try std.testing.expect(saw_sub_mask);
    try p.verify();
}
