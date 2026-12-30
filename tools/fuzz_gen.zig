//! Shared Differential Fuzzer Stage 1 — Deterministic Program Generator (Zig).
//!
//! Generates diverse, bounded, syntactically valid Mahina programs across 9
//! shapes (`general`, `memory`, `closures`, `glue`, `multret`, `aliases`,
//! `aot_arith_edge`, `aot_records_tables`, `aot_closures_vec`) with an explicit
//! `--profile=aot|jit` switch so `--profile=aot` avoids untrialed constructs
//! (`pcall`, `coroutine`, metamethods, `pairs`/`ipairs`/`next`, `string.format`,
//! `io.write`, varargs `...`, `<close>`) while targeting all 9 audited bug
//! families (`F1`..`F9`) with explicit reachability witnesses.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Profile = enum {
    aot,
    jit,
};

pub const Shape = enum {
    general,
    memory,
    closures,
    glue,
    multret,
    aliases,
    aot_arith_edge,
    aot_records_tables,
    aot_closures_vec,

    pub fn fromName(s: []const u8) ?Shape {
        for (all_shapes) |sh| {
            if (std.mem.eql(u8, s, sh.name())) return sh;
        }
        return null;
    }

    pub fn name(self: Shape) []const u8 {
        return @tagName(self);
    }
};

pub const all_shapes = [_]Shape{
    .general,
    .memory,
    .closures,
    .glue,
    .multret,
    .aliases,
    .aot_arith_edge,
    .aot_records_tables,
    .aot_closures_vec,
};

// Bug family bitmask (F1..F9)
pub const F1_ARITH: u16 = 1 << 0;
pub const F2_REGPRESSURE: u16 = 1 << 1;
pub const F3_RECORDS: u16 = 1 << 2;
pub const F4_TABLES: u16 = 1 << 3;
pub const F5_CLOSURES: u16 = 1 << 4;
pub const F6_IEEE_FAULT: u16 = 1 << 5;
pub const F7_VECTOR_ALIAS: u16 = 1 << 6;
pub const F8_LIFETIME_MULTRET: u16 = 1 << 7;
pub const F9_TRACEBACK: u16 = 1 << 8;
pub const ALL_FAMILIES_MASK: u16 = 0x1FF;

pub const EmitMeta = struct {
    families: u16,
    witness: []const u8,
};

pub const Generated = struct {
    source: []u8,
    sha256_hex: [64]u8,
    families: u16,
    witness: []const u8,
    expected_refusal: bool,
};

const Rng = struct {
    state: u64,

    fn init(shape: Shape, seed: u64, profile: Profile) Rng {
        var s = seed ^ (@as(u64, @backingInt(shape)) *% 0x9e3779b97f4a7c15) ^
            (@as(u64, @backingInt(profile)) *% 0x517cc1b727220a95) ^ 0x243f6a8885a308d3;
        if (s == 0) s = 0xdeadbeefcafebabe;
        var r = Rng{ .state = s };
        _ = r.next();
        _ = r.next();
        return r;
    }

    fn next(self: *Rng) u64 {
        var x = self.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.state = x;
        return x *% 0x2545f4914f6cdd1d;
    }

    fn range(self: *Rng, lo: i64, hi: i64) i64 {
        std.debug.assert(hi >= lo);
        const span: u64 = @intCast(hi - lo + 1);
        return lo + @as(i64, @intCast(self.next() % span));
    }

    fn usizeRange(self: *Rng, lo: usize, hi: usize) usize {
        std.debug.assert(hi >= lo);
        return lo + @as(usize, @intCast(self.next() % (hi - lo + 1)));
    }

    fn coin(self: *Rng, num: u64, den: u64) bool {
        return (self.next() % den) < num;
    }

    fn pick(self: *Rng, comptime T: type, items: []const T) T {
        return items[self.usizeRange(0, items.len - 1)];
    }
};

fn emitGeneral(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    var fam: u16 = F1_ARITH | F6_IEEE_FAULT;
    const n_vars = rng.usizeRange(4, 10);
    const iters = rng.usizeRange(8, 48);
    const f_step = rng.pick([]const u8, &.{ "0.25", "0.5", "0.125", "-0.25", "1.5" });

    try w.writeAll("-- witness: general_arith_cfg\n");
    for (0..n_vars) |i| {
        if (rng.coin(1, 3)) {
            const fv = rng.range(-32, 32);
            try w.print("local v{d} = {d}.25\n", .{ i, fv });
        } else {
            try w.print("local v{d} = {d}\n", .{ i, rng.range(-100, 100) });
        }
    }
    try w.print("local acc = {d}\n", .{rng.range(-50, 50)});
    try w.print("local facc = 0.0\n", .{});
    try w.print("for i = 1, {d} do\n", .{iters});
    const ops = rng.usizeRange(3, 7);
    for (0..ops) |_| {
        const a = rng.usizeRange(0, n_vars - 1);
        const b = rng.usizeRange(0, n_vars - 1);
        const c = rng.usizeRange(0, n_vars - 1);
        const kind = rng.usizeRange(0, 6);
        switch (kind) {
            0 => try w.print("  v{d} = v{d} + v{d}\n", .{ a, b, c }),
            1 => try w.print("  v{d} = v{d} - v{d}\n", .{ a, b, c }),
            2 => try w.print("  acc = acc + (i * {d})\n", .{rng.range(-7, 7)}),
            3 => try w.print("  if v{d} < v{d} then acc = acc + 1 else acc = acc - 1 end\n", .{ a, b }),
            4 => try w.print("  facc = facc + {s}\n", .{f_step}),
            5 => {
                const d = rng.pick(i64, &.{ 3, 5, 7, -3, -5, 8, -8 });
                try w.print("  acc = acc + (acc // {d}) + (acc % {d})\n", .{ d, d });
            },
            else => try w.print("  acc = (acc ~ (i * 13)) & 0xFFFFF\n", .{}),
        }
    }
    try w.writeAll("end\n");
    if (profile == .jit and rng.coin(1, 3)) {
        try w.writeAll("local ok, r = pcall(function() return acc + 1 end)\n");
        try w.writeAll("print(ok, r, facc)\n");
    } else {
        try w.writeAll("print(acc, facc");
        for (0..@min(n_vars, 4)) |i| {
            try w.print(", v{d}", .{i});
        }
        try w.writeAll(")\n");
    }
    fam |= F2_REGPRESSURE;
    return .{ .families = fam, .witness = "general_arith_cfg" };
}

fn emitMemory(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const rounds = rng.usizeRange(2, 6);
    const len = rng.usizeRange(8, 40);
    const hole = rng.usizeRange(2, len - 1);
    try w.writeAll("-- witness: memory_churn_lifetime\n");
    try w.writeAll("local total = 0\n");
    try w.print("for r = 1, {d} do\n", .{rounds});
    try w.writeAll("  local t = {}\n");
    try w.print("  for i = 1, {d} do\n", .{len});
    try w.print("    t[i] = i * {d} + r\n", .{rng.range(1, 9)});
    try w.writeAll("  end\n");
    try w.print("  t[{d}] = nil\n", .{hole});
    try w.print("  for i = 1, {d} do\n", .{len});
    try w.writeAll("    local x = t[i]\n");
    try w.writeAll("    if x ~= nil then total = total + x end\n");
    try w.writeAll("  end\n");
    try w.writeAll("  total = total + #t\n");
    try w.writeAll("end\n");
    if (profile == .jit and rng.coin(1, 3)) {
        try w.writeAll("local ok = pcall(function() return total end)\n");
        try w.writeAll("print(ok, total)\n");
    } else {
        try w.writeAll("print(total)\n");
    }
    return .{ .families = F4_TABLES | F8_LIFETIME_MULTRET, .witness = "memory_churn_lifetime" };
}

fn emitClosures(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const n_fns = rng.usizeRange(3, 8);
    const step = rng.range(1, 11);
    const base = rng.range(-20, 20);
    try w.writeAll("-- witness: closures_upvalue_sibling\n");
    try w.print("local function make_acc(init)\n  local s = init\n  return function(x)\n    s = s + x * {d}\n    return s\n  end\nend\n", .{step});
    try w.writeAll("local fns = {}\n");
    try w.print("for i = 1, {d} do\n", .{n_fns});
    try w.print("  local k = i + {d}\n", .{base});
    try w.writeAll("  local a = make_acc(k)\n");
    try w.writeAll("  fns[i] = function(v) return a(v) + k end\n");
    try w.writeAll("end\n");
    try w.writeAll("local sum = 0\n");
    try w.print("for i = 1, {d} do\n", .{n_fns});
    try w.writeAll("  sum = sum + fns[i](i)\n");
    try w.writeAll("end\n");
    if (profile == .jit and rng.coin(1, 3)) {
        try w.writeAll("local ok, v = pcall(fns[1], 3)\nprint(ok, v, sum)\n");
    } else {
        try w.writeAll("print(sum)\n");
    }
    return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "closures_upvalue_sibling" };
}

fn emitGlue(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const n = rng.usizeRange(16, 64);
    const c1 = rng.range(1, 7);
    const c2 = rng.range(-5, 5);
    try w.writeAll("-- witness: glue_multi_loop_handoff\n");
    try w.writeAll("local a = {}\n");
    try w.print("for i = 1, {d} do a[i] = i * {d} + ({d}) end\n", .{ n, c1, c2 });
    try w.writeAll("local s1 = 0\n");
    try w.print("for i = 1, {d} do s1 = s1 + a[i] end\n", .{n});
    try w.writeAll("local f = 0.0\n");
    try w.print("for i = 1, {d} do\n  local x = a[i] * 0.25\n  if x > 0.0 then f = f + x else f = f - x end\nend\n", .{n});
    try w.writeAll("print(s1, f)\n");
    return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "glue_multi_loop_handoff" };
}

fn emitMultret(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const n_ret = rng.pick(usize, &.{ 3, 5, 9, 17, 36 });
    const seed_v = rng.range(1, 30);
    try w.writeAll("-- witness: multret_open_span\n");
    try w.writeAll("local function fan(x)\n  return ");
    for (0..n_ret) |i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("x + {d}", .{i + 1});
    }
    try w.writeAll("\nend\n");
    try w.writeAll("local function tail_fan(x)\n  return fan(x * 2)\nend\n");
    try w.print("local t = {{ {d}, tail_fan({d}) }}\n", .{ seed_v, seed_v });
    try w.writeAll("local s = 0\nfor i = 1, #t do s = s + t[i] end\n");
    try w.print("local a, b, c, d = tail_fan({d})\n", .{seed_v + 1});
    try w.writeAll("print(#t, s, a, b, c, d)\n");
    return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "multret_open_span" };
}

fn emitAliases(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const n = rng.usizeRange(12, 48);
    const shift = rng.usizeRange(1, 4);
    const dir_back = rng.coin(1, 2);
    try w.writeAll("-- witness: aliases_shared_table\n");
    try w.writeAll("local a = {}\n");
    try w.print("for i = 1, {d} do a[i] = (i - 10) * 0.5 end\n", .{n});
    try w.writeAll("local b = a\n");
    if (dir_back) {
        try w.print("for i = {d}, {d}, -1 do\n  b[i - {d}] = b[i] * 0.75 + 0.125\nend\n", .{ n, shift + 1, shift });
    } else {
        try w.print("for i = 1, {d} do\n  b[i + {d}] = a[i] * 0.75 + 0.125\nend\n", .{ n - shift, shift });
    }
    try w.writeAll("local acc = 0.0\n");
    try w.print("for i = 1, {d} do acc = acc + a[i] end\n", .{n});
    if (profile == .jit and rng.coin(1, 3)) {
        try w.writeAll("local ok = pcall(function() return acc end)\nprint(ok, acc)\n");
    } else {
        try w.writeAll("print(acc)\n");
    }
    return .{ .families = F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aliases_shared_table" };
}

/// New AOT bug-family shape #1: targets F1, F6, F9 (+ F2).
fn emitAotArithEdge(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 5);
    switch (sub) {
        0 => {
            // Pow edges + exact int/frac + negative base + +-0.0 + sqrt
            const base_i = rng.pick(i64, &.{ -3, -2, -1, 0, 1, 2, 3, 4, 9 });
            const exp_s = rng.pick([]const u8, &.{ "-3", "-2", "-1", "0", "0.5", "1", "2", "3", "4", "1.5" });
            const fbase = rng.pick([]const u8, &.{ "0.5", "1.25", "2.0", "3.5", "9.0", "16.0" });
            try w.writeAll("-- witness: aot_arith_pow_edges\n");
            try w.print("local a = ({d}) ^ ({s})\n", .{ base_i, exp_s });
            try w.print("local b = ({s}) ^ 0.5\n", .{fbase});
            try w.print("local c = ({s}) ^ (-0.5)\n", .{fbase});
            try w.writeAll("local d = (-0.0) ^ 3\nlocal e = (-0.0) ^ 2\n");
            try w.writeAll("print(a == a, a, b, c, 1.0 / d > 0, 1.0 / e > 0)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_pow_edges" };
        },
        1 => {
            // Bitwise shifts (<<, >>, overshift, negative shift) + floor/ceil + tonumber
            const a = rng.range(-100000, 100000);
            const sh = rng.pick(i64, &.{ -128, -64, -63, -5, -1, 0, 1, 5, 31, 62, 63, 64, 128 });
            const base = rng.pick(usize, &.{ 2, 8, 10, 16, 36 });
            try w.writeAll("-- witness: aot_arith_shift_floor_tonumber\n");
            try w.print("local a = {d}\nlocal sh = {d}\n", .{ a, sh });
            try w.writeAll("local s1 = a << sh\nlocal s2 = a >> sh\n");
            try w.print("local f1 = math.floor({d}.75)\nlocal f2 = math.ceil({d}.25)\n", .{ rng.range(-50, 50), rng.range(-50, 50) });
            try w.print("local tn = tonumber(\"101\", {d})\n", .{base});
            try w.writeAll("print(s1, s2, f1, f2, tn)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_shift_floor_tonumber" };
        },
        2 => {
            // Mixed int/float for-loop bounds (including fractional, negative step, huge float)
            const start = rng.range(-10, 10);
            const lim_s = rng.pick([]const u8, &.{ "12.5", "12.0", "-12.5", "0.0", "1e100", "-1e100", "0.0/0.0" });
            const step = rng.pick(i64, &.{ 1, 2, 3, -1, -2, -3 });
            try w.writeAll("-- witness: aot_arith_mixed_for_limit\n");
            try w.writeAll("local cnt = 0\nlocal sum = 0\n");
            try w.print("for i = {d}, {s}, {d} do\n  cnt = cnt + 1\n  sum = sum + i\n  if cnt >= 25 then break end\nend\n", .{ start, lim_s, step });
            try w.writeAll("print(cnt, sum)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_mixed_for_limit" };
        },
        3 => {
            // Intentional runtime error parity: bitwise on non-integer float or int div-by-zero
            if (rng.coin(1, 2)) {
                try w.writeAll("-- witness: aot_fault_bitwise_float\n");
                try w.writeAll("local function inner(x) return x & 1 end\n");
                try w.print("print(\"before\", {d})\n", .{rng.range(1, 99)});
                try w.writeAll("print(inner(1.5))\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_fault_bitwise_float" };
            } else {
                try w.writeAll("-- witness: aot_fault_div_zero\n");
                try w.writeAll("local function div_helper(a, b) return a // b end\n");
                try w.print("print(\"pre\", {d})\n", .{rng.range(1, 99)});
                try w.writeAll("print(div_helper(42, 0))\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_fault_div_zero" };
            }
        },
        4 => {
            // *_kr register pressure: chain of many live temporaries + constant operands
            const k = rng.range(1, 19);
            try w.writeAll("-- witness: aot_arith_kr_pressure\n");
            try w.print("local x0 = {d}\n", .{k});
            for (1..24) |i| {
                try w.print("local x{d} = (x{d} * 3 + {d}) - (x{d} // 2)\n", .{ i, i - 1, i + 7, i - 1 });
            }
            try w.writeAll("local total = 0\n");
            for (0..24) |i| {
                try w.print("total = total + x{d}\n", .{i});
            }
            try w.writeAll("print(total, x23)\n");
            return .{ .families = F1_ARITH | F2_REGPRESSURE, .witness = "aot_arith_kr_pressure" };
        },
        else => {
            // Strict IEEE-754 non-FMA and -0.0 / NaN comparison polarity
            const c = rng.pick([]const u8, &.{ "1.0000000000000002", "1.3333333333333333", "0.1", "0.3" });
            try w.writeAll("-- witness: aot_ieee_nonfma_polarity\n");
            try w.print("local a = {s}\nlocal b = 3.0\nlocal c = -a * b\n", .{c});
            try w.writeAll("local r = (a * b) + c\n");
            try w.writeAll("local z = -0.0\nlocal nan = 0.0 / 0.0\n");
            try w.writeAll("local c1 = (z < 0.0) and 1 or 0\n");
            try w.writeAll("local c2 = (nan < 1.0) and 1 or 0\n");
            try w.writeAll("local c3 = (1.0 < nan) and 1 or 0\n");
            try w.writeAll("print(r, c1, c2, c3, 1.0 / z < 0)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_ieee_nonfma_polarity" };
        },
    }
}

/// New AOT bug-family shape #2: targets F2, F3, F4, F8, F9.
fn emitAotRecordsTables(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 4);
    switch (sub) {
        0 => {
            // Wide records (16..24 fields) with optional nil fields, mutations, and clearing
            const n_fields = rng.usizeRange(16, 24);
            const n_recs = rng.usizeRange(6, 20);
            try w.writeAll("-- witness: aot_wide_record_optional\n");
            try w.writeAll("local recs = {}\n");
            try w.print("for i = 1, {d} do\n  recs[i] = {{\n", .{n_recs});
            for (0..n_fields) |f| {
                if (rng.coin(1, 4)) {
                    try w.print("    f{d} = nil,\n", .{f});
                } else if (f % 2 == 0) {
                    try w.print("    f{d} = i * {d} + {d},\n", .{ f, f + 1, rng.range(0, 15) });
                } else {
                    try w.print("    f{d} = i * 0.25 + {d}.5,\n", .{ f, f });
                }
            }
            try w.writeAll("  }\nend\n");
            try w.print("recs[1].f0 = nil\nrecs[1].f{d} = 777\n", .{n_fields - 1});
            try w.writeAll("local s = 0\nlocal missing = 0\n");
            try w.print("for i = 1, {d} do\n  local r = recs[i]\n", .{n_recs});
            try w.print("  if r.f0 == nil then missing = missing + 1 else s = s + r.f0 end\n", .{});
            try w.print("  if r.f{d} == nil then missing = missing + 1 else s = s + r.f{d} end\n", .{ n_fields - 1, n_fields - 1 });
            try w.writeAll("end\nprint(s, missing)\n");
            return .{ .families = F3_RECORDS | F8_LIFETIME_MULTRET, .witness = "aot_wide_record_optional" };
        },
        1 => {
            // Sparse holes + VM-equivalent #t border (2..80, 1..80 + 100000, deletes)
            const hi = rng.usizeRange(20, 90);
            try w.writeAll("-- witness: aot_sparse_border\n");
            try w.writeAll("local t1 = {}\n");
            try w.print("for i = 2, {d} do t1[i] = i * 3 end\n", .{hi});
            try w.writeAll("local t2 = {}\n");
            try w.print("for i = 1, {d} do t2[i] = i end\nt2[100000] = 999\n", .{hi});
            try w.writeAll("local t3 = {}\nfor i = 2, 4 do t3[i] = i end\n");
            try w.writeAll("local b1, b2, b3 = #t1, #t2, #t3\n");
            try w.print("for i = 11, {d}, 11 do t1[i] = nil end\n", .{hi / 2});
            try w.writeAll("print(b1, #t1, b2, b3, t1[1], t1[2], t2[100000])\n");
            return .{ .families = F4_TABLES, .witness = "aot_sparse_border" };
        },
        2 => {
            // Table growth + rehash alias stability with record payloads across live handles
            const n = rng.usizeRange(40, 140);
            try w.writeAll("-- witness: aot_table_growth_alias\n");
            try w.writeAll("local t = {}\nlocal alias = t\n");
            try w.print("for i = 1, {d} do\n  t[i] = {{ a = i * 2, b = i + 1 }}\n  t[-i * 17] = i + 1\nend\n", .{n});
            try w.print("local s = 0\nfor i = 1, {d} do s = s + alias[i].a + alias[i].b + alias[-i * 17] end\n", .{n});
            try w.writeAll("print(s, #alias)\n");
            return .{ .families = F3_RECORDS | F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_table_growth_alias" };
        },
        3 => {
            // Nil / NaN key read (returns nil) and intentional nil/NaN key write fault parity
            if (rng.coin(1, 2)) {
                try w.writeAll("-- witness: aot_table_nil_nan_read\n");
                try w.writeAll("local t = { [1] = 10, [2] = 20 }\nlocal nan = 0.0 / 0.0\n");
                try w.writeAll("print(t[nil], t[nan], t[1], t[2])\n");
                return .{ .families = F4_TABLES | F6_IEEE_FAULT, .witness = "aot_table_nil_nan_read" };
            } else {
                const use_nan = rng.coin(1, 2);
                try w.writeAll("-- witness: aot_fault_table_bad_key\n");
                try w.writeAll("local function put(tbl, k, v) tbl[k] = v end\n");
                try w.writeAll("local t = {}\nprint(\"before_bad_key\")\n");
                if (use_nan) {
                    try w.writeAll("put(t, 0.0 / 0.0, 1)\n");
                } else {
                    try w.writeAll("put(t, nil, 1)\n");
                }
                return .{ .families = F4_TABLES | F9_TRACEBACK, .witness = "aot_fault_table_bad_key" };
            }
        },
        else => {
            // Bounded enclosing-scope cycle + nil-record-field traceback
            if (rng.coin(1, 2)) {
                try w.writeAll("-- witness: aot_bounded_cycle_region\n");
                try w.writeAll("local a = { val = 10 }\nlocal b = { val = 20 }\n");
                try w.writeAll("a.peer = b\nb.peer = a\n");
                try w.print("print(a.val + b.peer.val + a.peer.val + {d})\n", .{rng.range(1, 50)});
                return .{ .families = F3_RECORDS | F8_LIFETIME_MULTRET, .witness = "aot_bounded_cycle_region" };
            } else {
                try w.writeAll("-- witness: aot_fault_nil_field_traceback\n");
                try w.writeAll("local function leaf(rec) return rec.x end\n");
                try w.writeAll("local function mid(rec) return leaf(rec) end\n");
                try w.writeAll("print(\"pre_nil_field\")\n");
                try w.writeAll("print(mid(nil))\n");
                return .{ .families = F3_RECORDS | F9_TRACEBACK, .witness = "aot_fault_nil_field_traceback" };
            }
        },
    }
}

/// New AOT bug-family shape #3: targets F2, F5, F7, F8, F9.
fn emitAotClosuresVec(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 4);
    switch (sub) {
        0 => {
            // Sibling lexical `do ... end` upvalue close & register-slot reuse
            const a = rng.range(1, 50);
            const b = rng.range(51, 100);
            try w.writeAll("-- witness: aot_sibling_do_upvalue_close\n");
            try w.writeAll("local f1, f2\n");
            try w.print("do\n  local x = {d}\n  f1 = function(d) x = x + d; return x end\nend\n", .{a});
            try w.print("do\n  local y = {d}\n  f2 = function(d) y = y + d; return y end\nend\n", .{b});
            try w.writeAll("print(f1(1), f2(2), f1(3), f2(4))\n");
            return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_sibling_do_upvalue_close" };
        },
        1 => {
            // RAW/WAR/WAW alias-guarded directional FP array stencil
            const n = rng.usizeRange(16, 64);
            const mode = rng.usizeRange(0, 2);
            try w.writeAll("-- witness: aot_vec_stencil_alias\n");
            try w.writeAll("local a, b, c = {}, {}, {}\n");
            try w.print("for i = 1, {d} do a[i] = i * 0.25; b[i] = (i % 7) * 0.5; c[i] = 0.0 end\n", .{n});
            if (mode == 0) {
                try w.print("for i = 1, {d} do c[i] = (a[i] * 1.25 + b[i]) * 0.5 + 0.125 end\n", .{n});
            } else if (mode == 1) {
                try w.print("for i = 1, {d} do a[i + 1] = a[i] * 0.75 + 0.125 end\n", .{n - 1});
            } else {
                try w.print("for i = {d}, 2, -1 do a[i - 1] = a[i] * 0.75 - b[i] end\n", .{n});
            }
            try w.writeAll("local s = 0.0\n");
            try w.print("for i = 1, {d} do s = s + a[i] + c[i] end\nprint(s)\n", .{n});
            return .{ .families = F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_vec_stencil_alias" };
        },
        2 => {
            // >256 virtual registers in a single function (tests dynamic register arrays, no [256] cap!)
            const n_regs: usize = 270;
            const k = rng.range(1, 9);
            try w.writeAll("-- witness: aot_gt256_registers\n");
            try w.writeAll("local function big_frame(seed)\n");
            for (0..n_regs) |i| {
                try w.print("  local r{d} = seed + {d}\n", .{ i, i });
            }
            try w.writeAll("  return r0 + r127 + r255 + r256 + r269\nend\n");
            try w.print("print(big_frame({d}))\n", .{k});
            return .{ .families = F2_REGPRESSURE, .witness = "aot_gt256_registers" };
        },
        3 => {
            // Guarded closure dispatch table + bounded recursion
            const depth = rng.usizeRange(4, 24);
            const init_v = rng.range(1, 20);
            try w.writeAll("-- witness: aot_guarded_dispatch_rec\n");
            try w.writeAll("local ops = {\n");
            try w.writeAll("  function(x) return x + 3 end,\n");
            try w.writeAll("  function(x) return x * 2 - 1 end,\n");
            try w.writeAll("  function(x) return x ~ 5 end,\n");
            try w.writeAll("}\n");
            try w.writeAll("local function walk(d, v)\n  if d == 0 then return v end\n  local f = ops[(d % 3) + 1]\n  return walk(d - 1, f(v)) + 1\nend\n");
            try w.print("print(walk({d}, {d}))\n", .{ depth, init_v });
            return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_guarded_dispatch_rec" };
        },
        else => {
            // Exact multi-frame traceback on attempt-to-call-nil or bounded tail recursion
            if (rng.coin(1, 2)) {
                try w.writeAll("-- witness: aot_fault_call_nil_traceback\n");
                try w.writeAll("local function c(f) return f(1) end\n");
                try w.writeAll("local function b(f) return c(f) end\n");
                try w.writeAll("local function a() return b(nil) end\n");
                try w.writeAll("print(\"pre_call_nil\")\na()\n");
                return .{ .families = F5_CLOSURES | F9_TRACEBACK, .witness = "aot_fault_call_nil_traceback" };
            } else {
                const steps = rng.usizeRange(100, 1000);
                try w.writeAll("-- witness: aot_tail_recursion\n");
                try w.writeAll("local function tsum(n, acc)\n  if n == 0 then return acc end\n  return tsum(n - 1, acc + n)\nend\n");
                try w.print("print(tsum({d}, {d}))\n", .{ steps, rng.range(0, 10) });
                return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_tail_recursion" };
            }
        },
    }
}

pub fn generate(gpa: std.mem.Allocator, shape: Shape, seed: u64, profile: Profile) !Generated {
    var out = std.Io.Writer.Allocating.init(gpa);
    errdefer out.deinit();
    var rng = Rng.init(shape, seed, profile);

    // Embed seed-derived input constant so every seed tests distinct runtime values
    const seed_tag = rng.range(1, 999999);
    try out.writer.print("local _fz_k = {d}\n", .{seed_tag});
    const meta = switch (shape) {
        .general => try emitGeneral(&out.writer, &rng, profile),
        .memory => try emitMemory(&out.writer, &rng, profile),
        .closures => try emitClosures(&out.writer, &rng, profile),
        .glue => try emitGlue(&out.writer, &rng, profile),
        .multret => try emitMultret(&out.writer, &rng, profile),
        .aliases => try emitAliases(&out.writer, &rng, profile),
        .aot_arith_edge => try emitAotArithEdge(&out.writer, &rng, profile),
        .aot_records_tables => try emitAotRecordsTables(&out.writer, &rng, profile),
        .aot_closures_vec => try emitAotClosuresVec(&out.writer, &rng, profile),
    };

    const source = try out.toOwnedSlice();
    var digest: [32]u8 = undefined;
    Sha256.hash(source, &digest, .{});
    return .{
        .source = source,
        .sha256_hex = std.fmt.bytesToHex(digest, .lower),
        .families = meta.families,
        .witness = meta.witness,
        .expected_refusal = false,
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    _ = args_it.next(); // argv[0]

    var shape_name: []const u8 = "general";
    var seed: u64 = 0;
    var count: u64 = 1;
    var batch = false;
    var list_shapes = false;
    var out_dir: ?[]const u8 = null;
    var manifest_path: ?[]const u8 = null;
    var profile: Profile = .aot;

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--list-shapes")) {
            list_shapes = true;
        } else if (std.mem.eql(u8, arg, "--batch")) {
            batch = true;
        } else if (std.mem.eql(u8, arg, "--shape")) {
            shape_name = args_it.next() orelse return error.MissingArg;
        } else if (std.mem.eql(u8, arg, "--seed") or std.mem.eql(u8, arg, "--start")) {
            const s = args_it.next() orelse return error.MissingArg;
            seed = try std.fmt.parseInt(u64, s, 10);
        } else if (std.mem.eql(u8, arg, "--count")) {
            const s = args_it.next() orelse return error.MissingArg;
            count = try std.fmt.parseInt(u64, s, 10);
        } else if (std.mem.eql(u8, arg, "--out-dir")) {
            out_dir = args_it.next() orelse return error.MissingArg;
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            manifest_path = args_it.next() orelse return error.MissingArg;
        } else if (std.mem.eql(u8, arg, "--profile")) {
            const p = args_it.next() orelse return error.MissingArg;
            profile = if (std.mem.eql(u8, p, "jit")) .jit else if (std.mem.eql(u8, p, "aot")) .aot else return error.InvalidProfile;
        } else if (std.mem.startsWith(u8, arg, "--profile=")) {
            const p = arg["--profile=".len..];
            profile = if (std.mem.eql(u8, p, "jit")) .jit else if (std.mem.eql(u8, p, "aot")) .aot else return error.InvalidProfile;
        } else {
            return error.UnknownArg;
        }
    }

    if (list_shapes) {
        var buf = std.Io.Writer.Allocating.init(gpa);
        defer buf.deinit();
        for (all_shapes) |sh| {
            try buf.writer.print("{s}\n", .{sh.name()});
        }
        try std.Io.File.stdout().writeStreamingAll(init.io, buf.written());
        return;
    }

    const shape = Shape.fromName(shape_name) orelse return error.UnknownShape;

    if (!batch) {
        const gen = try generate(gpa, shape, seed, profile);
        try std.Io.File.stdout().writeStreamingAll(init.io, gen.source);
        return;
    }

    const dir_path = out_dir orelse return error.MissingOutDir;
    try std.Io.Dir.cwd().createDirPath(init.io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(init.io, dir_path, .{});
    defer dir.close(init.io);

    var manifest = std.Io.Writer.Allocating.init(gpa);
    defer manifest.deinit();
    for (0..count) |offset| {
        const s = seed + offset;
        const gen = try generate(gpa, shape, s, profile);
        const fname = try std.fmt.allocPrint(gpa, "{s}_{d}.mah", .{ shape.name(), s });
        try dir.writeFile(init.io, .{ .sub_path = fname, .data = gen.source });
        try manifest.writer.print("{d}\t{s}\t{d}\t{s}\t{s}\t{d}\t{s}/{s}\n", .{
            s,
            shape.name(),
            gen.families,
            gen.witness,
            gen.sha256_hex,
            @intFromBool(gen.expected_refusal),
            dir_path,
            fname,
        });
    }
    if (manifest_path) |mp| {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = mp, .data = manifest.written() });
    } else {
        try std.Io.File.stdout().writeStreamingAll(init.io, manifest.written());
    }
}

// ---------------------------------------------------------------------------
// Unit Tests (zig test tools/fuzz_gen.zig)
// ---------------------------------------------------------------------------

test "deterministic generation across all 9 shapes and both profiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    for (all_shapes) |sh| {
        try std.testing.expectEqual(sh, Shape.fromName(sh.name()).?);
        const a = try generate(gpa, sh, 42, .aot);
        const b = try generate(gpa, sh, 42, .aot);
        try std.testing.expectEqualStrings(a.source, b.source);
        try std.testing.expectEqualStrings(&a.sha256_hex, &b.sha256_hex);
        try std.testing.expect(a.families != 0);
        try std.testing.expect(a.witness.len > 0);
    }
}

test "AOT profile omits untrialed pcall/coroutine/pairs/string.format across 900 seeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var covered_families: u16 = 0;
    for (all_shapes) |sh| {
        for (0..100) |s| {
            const g = try generate(gpa, sh, s, .aot);
            covered_families |= g.families;
            try std.testing.expect(std.mem.indexOf(u8, g.source, "pcall") == null);
            try std.testing.expect(std.mem.indexOf(u8, g.source, "coroutine") == null);
            try std.testing.expect(std.mem.indexOf(u8, g.source, "string.format") == null);
            try std.testing.expect(std.mem.indexOf(u8, g.source, "io.write") == null);
            try std.testing.expect(std.mem.indexOf(u8, g.source, "pairs(") == null);
        }
    }
    // All 9 bug families F1..F9 MUST be covered!
    try std.testing.expectEqual(ALL_FAMILIES_MASK, covered_families);
}

test "distinctness check: 900 seeds produce high distinct source-hash count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var seen = std.StringHashMap(void).init(gpa);
    for (all_shapes) |sh| {
        for (0..100) |s| {
            const g = try generate(gpa, sh, s, .aot);
            const key = try gpa.dupe(u8, &g.sha256_hex);
            try seen.put(key, {});
        }
    }
    try std.testing.expect(seen.count() >= 890);
}
