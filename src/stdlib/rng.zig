//! mahina stdlib — seeded PRNG instances (`math.rng`, doc 93 §2.4, §7).
//!
//! `math.rng([seed])` constructs an independent, GC-managed `RngObject` backed
//! by the pinned Xoshiro256++ engine (`src/rng.zig`). Its metatable lives on
//! the hidden module table `"@rng"` (`Vm.initRngMetatable`), mirroring `"@file"`.
//!
//! - `math.rng(int)` and `math.rng(string)` are 100% pure (log no effect).
//! - `math.rng()` / `math.rng(nil)` draws one `u64` seed through the VM's
//!   existing `.random_seed` effect boundary (`Vm.obtainRandomSeed`).
//! - Collection helpers (`:choice`, `:shuffle`, `:sample`) operate on raw
//!   `Table.length()` and raw `Table.getInt`/`Table.set` (ignoring metamethods),
//!   matching `table.insert`/`table.remove`/`table.sort`. `:shuffle` rejects
//!   frozen tables before drawing from the RNG even when `#seq <= 1`. `:sample`
//!   uses a sparse swap map when `k * 4 < #seq` for O(k) time and memory.

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const table_mod = @import("../table.zig");
const string_mod = @import("../string.zig");
const interp = @import("../interp.zig");
const rng_mod = @import("../rng.zig");

const Value = value.Value;
const Table = table_mod.Table;
const String = string_mod.String;
const Vm = interp.Vm;
const Rng = rng_mod.Rng;
const RngObject = rng_mod.RngObject;

/// The hidden module table holding the `rng` methods; the rng metatable's
/// `__index` (`Vm.initRngMetatable`). A non-identifier name user code can never
/// spell, mirroring `@file`.
pub const methods_module = "@rng";

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

fn rngArg(vm: *Vm, args: []const Value, i: usize) anyerror!*RngObject {
    if (i >= args.len) return vm.badArg(i + 1, "rng", null);
    const v = args[i];
    if (v.isHeap() and v.heapType() == .rng) return RngObject.fromHeader(v.asHeap());
    return vm.badArg(i + 1, "rng", v);
}

fn tableArgRaw(vm: *Vm, args: []const Value, i: usize) anyerror!*Table {
    if (i >= args.len) return vm.badArg(i + 1, "table", null);
    const v = args[i];
    if (!v.isHeap() or v.heapType() != .table) return vm.badArg(i + 1, "table", v);
    return Table.fromHeader(v.asHeap());
}

fn tableArgDeflated(vm: *Vm, args: []const Value, i: usize) anyerror!*Table {
    const t = try tableArgRaw(vm, args, i);
    // Gate (doc 14): grids deflate to real row tables before stdlib reads/writes.
    if (t.array.isGrid()) try vm.heap.deflateGrid(t);
    return t;
}

// ---------------------------------------------------------------------------
// Constructor: `math.rng([seed])`
// ---------------------------------------------------------------------------

/// `math.rng([seed])` — create an independent seeded PRNG userdata.
/// Validates the seed argument BEFORE touching the entropy/effect boundary so
/// invalid calls never consume or log a `.random_seed` effect.
fn mathRng(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const state: Rng = if (args.len == 0 or args[0].isNil())
        Rng.seedInt(try interp.obtainRandomSeed(vm))
    else if (args[0].isInt())
        Rng.seedInt(@bitCast(args[0].asInt()))
    else if (args[0].isFloat())
        Rng.seedInt(@bitCast(try vm.intArg(args, 0)))
    else if (args[0].isHeap() and args[0].heapType() == .string)
        Rng.seedBytes(String.fromHeader(args[0].asHeap()).bytes())
    else
        return vm.badArg(1, "integer or string", args[0]);

    const obj = try vm.heap.newRng(state);
    return Value.heap(&obj.header);
}

// ---------------------------------------------------------------------------
// Methods on `"@rng"`
// ---------------------------------------------------------------------------

/// `r:next_u64() -> integer` — raw 64-bit word as a signed Lua integer.
fn rngNextU64(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    return Value.int(@bitCast(r.state.nextU64()));
}

/// `r:float() -> number` — uniform double in `[0, 1)` (53 random bits).
fn rngFloat(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    return Value.float(r.state.nextFloat());
}

/// `r:int(n)` → `[1, n]` (`n >= 1`); `r:int(lo, hi)` → `[lo, hi]` (`lo <= hi`).
/// Unlike `math.random(0)`, `r:int(0)` raises `"interval is empty"`.
fn rngInt(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    if (args.len < 2) return vm.badArg(2, "number", null);
    if (args.len > 3) return vm.raiseLocatedError("wrong number of arguments", 1);

    var lo: i64 = 1;
    var hi: i64 = undefined;
    if (args.len == 2 or args[2].isNil()) {
        hi = try vm.intArg(args, 1);
    } else {
        lo = try vm.intArg(args, 1);
        hi = try vm.intArg(args, 2);
    }
    if (lo > hi) return vm.badArgReason(2, "interval is empty");
    return Value.int(r.state.nextIntRange(lo, hi));
}

/// `r:bool([p]) -> boolean` — `true` with probability `p` (default 0.5).
/// `p <= 0` → `false`, `p >= 1` → `true`, `NaN` → bad-argument error.
fn rngBool(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    if (args.len < 2 or args[1].isNil()) return Value.boolean(r.state.nextBool(0.5));
    if (!args[1].isNumber()) return vm.badArg(2, "number", args[1]);
    const p = args[1].toFloat();
    if (std.math.isNan(p)) return vm.badArgReason(2, "probability must not be NaN");
    return Value.boolean(r.state.nextBool(p));
}

/// `r:choice(seq) -> value` — uniformly pick `seq[1..#seq]` (raw `#`).
fn rngChoice(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    const t = try tableArgDeflated(vm, args, 1);
    const n = t.length();
    if (n == 0) return vm.badArgReason(2, "sequence is empty");
    return t.getInt(r.state.nextIntRange(1, n));
}

/// `r:shuffle(seq) -> seq` — in-place Fisher-Yates shuffle of raw `seq[1..#seq]`.
/// Checks `isReadonly()` BEFORE drawing from the RNG, even when `#seq <= 1`.
fn rngShuffle(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    const t = try tableArgRaw(vm, args, 1);
    if (t.isReadonly()) return vm.readonlyError();
    if (t.array.isGrid()) try vm.heap.deflateGrid(t);
    const n = t.length();
    var i: i64 = n;
    while (i >= 2) : (i -= 1) {
        const j = r.state.nextIntRange(1, i);
        if (j != i) {
            const vi = t.getInt(i);
            const vj = t.getInt(j);
            try t.set(vm.gpa, Value.int(i), vj);
            try t.set(vm.gpa, Value.int(j), vi);
        }
    }
    return args[1];
}

/// `r:sample(seq, k) -> { value... }` — sample `k` elements without replacement
/// from raw `seq[1..#seq]` without mutating `seq`.
/// Uses a sparse swap map when `k * 4 < n` so sampling `k` items from a huge
/// sequence takes O(k) time and memory; produces the exact same sequence as the
/// dense path for any given RNG state.
fn rngSample(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const r = try rngArg(vm, args, 0);
    const t = try tableArgDeflated(vm, args, 1);
    const k = try vm.intArg(args, 2);
    const n = t.length();
    if (k < 0 or k > n) return vm.badArgReason(3, "sample size out of range");

    const out = try vm.heap.newTable();
    if (k == 0) return Value.heap(&out.header);

    const k_usize: usize = @intCast(k);
    const n_usize: usize = @intCast(n);

    if (k_usize *| 4 >= n_usize) {
        // Dense partial Fisher-Yates over a contiguous scratch copy of seq[1..n].
        const pool = try vm.gpa.alloc(Value, n_usize);
        defer vm.gpa.free(pool);
        for (0..n_usize) |idx| pool[idx] = t.getInt(@intCast(idx + 1));

        for (0..k_usize) |step| {
            const i_key: i64 = @intCast(step + 1);
            const j_key = r.state.nextIntRange(i_key, n);
            const j_idx: usize = @intCast(j_key - 1);
            const picked = pool[j_idx];
            pool[j_idx] = pool[step];
            try out.set(vm.gpa, Value.int(i_key), picked);
        }
    } else {
        // Sparse partial Fisher-Yates: at most `k` entries ever inserted into
        // `swapped`, so pre-sizing once avoids any rehash inside the loop.
        var swapped: std.AutoHashMapUnmanaged(i64, Value) = .empty;
        defer swapped.deinit(vm.gpa);
        const cap_u32 = std.math.cast(u32, k_usize) orelse return error.OutOfMemory;
        try swapped.ensureTotalCapacity(vm.gpa, cap_u32);

        var i: i64 = 1;
        while (i <= k) : (i += 1) {
            const j = r.state.nextIntRange(i, n);
            const val_j = swapped.get(j) orelse t.getInt(j);
            const val_i = swapped.get(i) orelse t.getInt(i);
            try out.set(vm.gpa, Value.int(i), val_j);
            if (j != i) swapped.putAssumeCapacity(j, val_i);
        }
    }

    return Value.heap(&out.header);
}

// ---------------------------------------------------------------------------
// Registry — concatenated into `interp.base_natives`.
// ---------------------------------------------------------------------------

pub const natives = [_]function.BaseNative{
    .{ .name = "math.rng", .func = &mathRng, .module = "math", .field = "rng" },
    .{ .name = "rng.next_u64", .func = &rngNextU64, .module = methods_module, .field = "next_u64" },
    .{ .name = "rng.float", .func = &rngFloat, .module = methods_module, .field = "float" },
    .{ .name = "rng.int", .func = &rngInt, .module = methods_module, .field = "int" },
    .{ .name = "rng.bool", .func = &rngBool, .module = methods_module, .field = "bool" },
    .{ .name = "rng.choice", .func = &rngChoice, .module = methods_module, .field = "choice" },
    .{ .name = "rng.shuffle", .func = &rngShuffle, .module = methods_module, .field = "shuffle" },
    .{ .name = "rng.sample", .func = &rngSample, .module = methods_module, .field = "sample" },
};
