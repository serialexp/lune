//! Shared Differential Fuzzer Stage 1 — Deterministic Program Generator (Zig).
//!
//! Generates diverse, bounded, syntactically valid Mahina programs across 9
//! shapes (`general`, `memory`, `closures`, `glue`, `multret`, `aliases`,
//! `aot_arith_edge`, `aot_records_tables`, `aot_closures_vec`) with an explicit
//! `--profile=aot|jit` switch so `--profile=aot` avoids untrialed constructs
//! (`pcall`, `coroutine`, metamethods, `pairs`/`ipairs`/`next`, `string.format`,
//! `io.write`, varargs `...`, `<close>`, string building, `tostring`, `string.*`,
//! `table.*`, `raw*`, globals) while targeting all 9 audited bug families
//! (`F1`..`F9`) with explicit reachability witnesses. The refusals themselves are
//! probed by `tools/fuzz.mah`.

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
    const kind = rng.usizeRange(0, 2);
    if (kind == 1) {
        const n = rng.usizeRange(24, 120);
        const slots = rng.usizeRange(3, 11);
        const m1 = rng.range(1, 13);
        const b1 = rng.range(-30, 30);
        try w.writeAll("-- witness: memory_owns_children_nested\n");
        try w.writeAll("local q = {}\n");
        try w.print("for i = 1, {d} do\n", .{n});
        try w.print("  q[(i % {d}) + 1] = {{ x = {{ i * {d}, i + ({d}) }}, y = i + 1 }}\n", .{ slots, m1, b1 });
        try w.writeAll("end\n");
        try w.print("print(q[1].x[1], q[1].x[2], q[{d}].y)\n", .{slots});
        return .{ .families = F3_RECORDS | F4_TABLES | F8_LIFETIME_MULTRET, .witness = "memory_owns_children_nested" };
    } else if (kind == 2) {
        const n = rng.usizeRange(20, 120);
        const m1 = rng.range(1, 19);
        const pfx = rng.pick([]const u8, &.{ "k", "s_", "row", "p", "id" });
        try w.writeAll("-- witness: memory_factory_local_reclaim\n");
        try w.print("local function mk_arr(i) return {{ i * {d}, i + 1, i + 2 }} end\n", .{m1});
        if (profile == .jit) {
            try w.print("local function mk_str(i) return \"{s}\" .. i end\n", .{pfx});
        } else {
            try w.print("local function mk_rec(i) return {{ {s} = i, w = i * 0.5 }} end\n", .{pfx});
        }
        try w.writeAll("local s = 0\n");
        try w.print("for i = 1, {d} do\n  local a = mk_arr(i)\n", .{n});
        if (profile == .jit) {
            try w.writeAll("  local k = mk_str(i)\n  s = s + a[1] + a[3] + #k\n");
        } else {
            try w.print("  local k = mk_rec(i)\n  s = s + a[1] + a[3] + k.{s} + k.w\n", .{pfx});
        }
        try w.writeAll("end\nprint(s)\n");
        return .{ .families = F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "memory_factory_local_reclaim" };
    }
    const rounds = rng.usizeRange(2, 9);
    const len = rng.usizeRange(8, 48);
    const hole = rng.usizeRange(2, len - 1);
    const mul = rng.range(1, 19);
    const bias = rng.range(-50, 50);
    const init_tot = rng.range(-100, 100);
    const use_rot = rng.coin(1, 2);
    try w.writeAll("-- witness: memory_churn_lifetime\n");
    try w.print("local total = {d}\n", .{init_tot});
    try w.print("for r = 1, {d} do\n", .{rounds});
    try w.writeAll("  local t = {}\n");
    try w.print("  for i = 1, {d} do\n", .{len});
    try w.print("    t[i] = i * {d} + r + ({d})\n", .{ mul, bias });
    try w.writeAll("  end\n");
    try w.print("  t[{d}] = nil\n", .{hole});
    if (use_rot) {
        const slots = rng.usizeRange(3, 9);
        try w.writeAll("  local q = {}\n");
        const k = if (profile == .jit) "\"s\" .. j" else "{ j, r }";
        try w.print("  for j = 1, {d} do q[(j % {d}) + 1] = {{ v = j * {d}, k = {s} }} end\n", .{ len, slots, mul, k });
        try w.print("  total = total + q[1].v + #q[1].k\n", .{});
    }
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
    const n_fns = rng.usizeRange(3, 12);
    const step = rng.range(1, 29);
    const base = rng.range(-100, 100);
    const extra = rng.range(-40, 40);
    const rounds = rng.usizeRange(1, 4);
    const op_ch = rng.pick([]const u8, &.{ "+", "-" });
    try w.writeAll("-- witness: closures_upvalue_sibling\n");
    try w.print("local function make_acc(init, bias)\n  local s = init\n  return function(x)\n    s = s {s} (x * {d} + bias)\n    return s\n  end\nend\n", .{ op_ch, step });
    try w.writeAll("local fns = {}\n");
    try w.print("for i = 1, {d} do\n", .{n_fns});
    try w.print("  local k = i * {d} + ({d})\n", .{ rng.range(1, 7), base });
    try w.print("  local a = make_acc(k, {d})\n", .{extra});
    try w.print("  fns[i] = function(v) return a(v) + k + ({d}) end\n", .{rng.range(-15, 15)});
    try w.writeAll("end\n");
    try w.print("local sum = {d}\n", .{rng.range(-50, 50)});
    try w.print("for r = 1, {d} do\n", .{rounds});
    try w.print("  for i = 1, {d} do\n", .{n_fns});
    try w.writeAll("    sum = sum + fns[i](i + r)\n");
    try w.writeAll("  end\nend\n");
    if (profile == .jit and rng.coin(1, 3)) {
        try w.writeAll("local ok, v = pcall(fns[1], 3)\nprint(ok, v, sum)\n");
    } else {
        try w.writeAll("print(sum)\n");
    }
    return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "closures_upvalue_sibling" };
}

fn emitGlue(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const n = rng.usizeRange(12, 72);
    const c1 = rng.range(-17, 17);
    const c2 = rng.range(-40, 40);
    const s_init = rng.range(-100, 100);
    const scale = rng.pick([]const u8, &.{ "0.125", "0.25", "0.5", "0.75", "1.25", "-0.25", "-0.5" });
    const f_bias = rng.pick([]const u8, &.{ "0.0", "0.5", "-0.5", "1.25", "-2.25" });
    const mod_k = rng.pick(i64, &.{ 3, 5, 7, 11, 13 });
    try w.writeAll("-- witness: glue_multi_loop_handoff\n");
    try w.writeAll("local a = {}\n");
    try w.print("for i = 1, {d} do a[i] = i * ({d}) + ({d}) + (i % {d}) end\n", .{ n, c1, c2, mod_k });
    try w.print("local s1 = {d}\n", .{s_init});
    try w.print("for i = 1, {d} do s1 = s1 + a[i] end\n", .{n});
    try w.print("local f = {s}\n", .{f_bias});
    try w.print("for i = 1, {d} do\n  local x = a[i] * ({s})\n  if x > 0.0 then f = f + x else f = f - x end\nend\n", .{ n, scale });
    try w.writeAll("print(s1, f)\n");
    return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "glue_multi_loop_handoff" };
}

fn emitMultret(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const n_ret = rng.pick(usize, &.{ 3, 4, 5, 7, 9, 13, 17, 25, 36 });
    const seed_v = rng.range(-500, 500);
    const mul = rng.range(1, 13);
    const step = rng.range(1, 9);
    const off = rng.range(-30, 30);
    const extra_arg = rng.range(-40, 40);
    try w.writeAll("-- witness: multret_open_span\n");
    try w.writeAll("local function fan(x)\n  return ");
    for (0..n_ret) |i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("x + {d}", .{@as(i64, @intCast(i + 1)) * step + off});
    }
    try w.writeAll("\nend\n");
    try w.print("local function tail_fan(x)\n  return fan(x * {d} + ({d}))\nend\n", .{ mul, extra_arg });
    try w.print("local t = {{ {d}, tail_fan({d}) }}\n", .{ seed_v, seed_v + rng.range(-10, 10) });
    try w.writeAll("local s = 0\nfor i = 1, #t do s = s + t[i] end\n");
    try w.print("local a, b, c, d = tail_fan({d})\n", .{seed_v + rng.range(1, 25)});
    try w.writeAll("print(#t, s, a, b, c, d)\n");
    return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "multret_open_span" };
}

fn emitAliases(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 3);
    switch (sub) {
        0 => {
            const n = rng.usizeRange(12, 64);
            const shift = rng.usizeRange(1, 5);
            const dir_back = rng.coin(1, 2);
            const center = rng.range(-30, 30);
            const init_sc = rng.pick([]const u8, &.{ "0.25", "0.5", "0.75", "1.25", "-0.5" });
            const k1 = rng.pick([]const u8, &.{ "0.5", "0.75", "0.25", "1.25", "-0.75" });
            const k2 = rng.pick([]const u8, &.{ "0.125", "-0.125", "0.375", "0.625", "-0.25" });
            const acc0 = rng.range(-20, 20);
            try w.writeAll("-- witness: aliases_shared_table\n");
            try w.writeAll("local a = {}\n");
            try w.print("for i = 1, {d} do a[i] = (i - ({d})) * ({s}) end\n", .{ n, center, init_sc });
            try w.writeAll("local b = a\n");
            if (dir_back) {
                try w.print("for i = {d}, {d}, -1 do\n  b[i - {d}] = b[i] * ({s}) + ({s})\nend\n", .{ n, shift + 1, shift, k1, k2 });
            } else {
                try w.print("for i = 1, {d} do\n  b[i + {d}] = a[i] * ({s}) + ({s})\nend\n", .{ n - shift, shift, k1, k2 });
            }
            try w.print("local acc = {d}.0\n", .{acc0});
            try w.print("for i = 1, {d} do acc = acc + a[i] end\n", .{n});
            if (profile == .jit and rng.coin(1, 3)) {
                try w.writeAll("local ok = pcall(function() return acc end)\nprint(ok, acc)\n");
            } else {
                try w.writeAll("print(acc)\n");
            }
            return .{ .families = F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aliases_shared_table" };
        },
        1 => {
            // F1: Local alias growth & promotion in loops across dense_i64, dense_f64, bool_*
            const kind = rng.usizeRange(0, 2);
            const n = rng.usizeRange(48, 220);
            const gap = rng.usizeRange(40, 180);
            const kmod = rng.usizeRange(2, 9);
            const cval = rng.range(1, 99);
            const do_promo = rng.coin(1, 3);
            try w.writeAll("-- witness: aliases_local_growth_promo\n");
            try w.writeAll("local t = {}\nlocal u = t\n");
            if (kind == 0) {
                try w.print("for i = 1, {d} do\n  t[i] = i * {d} + {d}\n  u[i + {d}] = {d}\n", .{ n, kmod, cval, gap, cval + 3 });
                if (do_promo) try w.print("  if i == {d} then u[-2] = {d} end\n", .{ n / 2, cval });
                try w.writeAll("end\n");
                try w.print("print(t[1], t[{d}], t[{d}], #t)\n", .{ n, n + gap });
            } else if (kind == 1) {
                const sc = rng.pick([]const u8, &.{ "0.25", "0.5", "0.75", "1.25", "1.5" });
                try w.print("for i = 1, {d} do\n  t[i] = i * ({s}) + {d}.5\n  u[i + {d}] = {d}.25\n", .{ n, sc, cval, gap, cval });
                if (do_promo) try w.print("  if i == {d} then u[0] = {d}.5 end\n", .{ n / 2, cval });
                try w.writeAll("end\n");
                try w.print("print(t[1], t[{d}], t[{d}], #t)\n", .{ n, n + gap });
            } else {
                if (rng.coin(1, 2)) try w.print("t[{d}] = nil\n", .{rng.usizeRange(2, 12)});
                try w.print("for i = 1, {d} do\n  local b = (i % {d}) == 0\n  t[i] = b\n  u[i + {d}] = not b\n", .{ n, kmod, gap });
                if (do_promo) try w.print("  if i == {d} then u[-1] = true end\n", .{n / 2});
                try w.writeAll("end\nlocal c = 0\n");
                try w.print("for i = 1, {d} do if t[i] then c = c + 1 end end\nprint(c, t[1], t[{d}], #t)\n", .{ n + gap, n + gap });
            }
            return .{ .families = F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aliases_local_growth_promo" };
        },
        2 => {
            // F1: Parameter alias f(t, t, n) + disjoint f(t1, t2, n) across dense_i64, dense_f64, bool_*
            const kind = rng.usizeRange(0, 2);
            const read_mode = rng.coin(1, 2);
            const n = rng.usizeRange(64, 280);
            const kmod = rng.usizeRange(2, 7);
            const cval = rng.range(1, 50);
            try w.writeAll("-- witness: aliases_param_growth\n");
            if (kind == 0) {
                try w.writeAll("local function work(a, b, n)\n  local s = 0\n  for i = 1, n do\n");
                if (read_mode) {
                    try w.print("    s = s + (a[i] or 0)\n    b[i + n] = i + {d}\n", .{cval});
                } else {
                    try w.print("    local v = i * {d} + {d}\n    a[i] = v\n    b[i + n] = v + 1\n    s = s + v\n", .{ kmod, cval });
                }
                try w.writeAll("  end\n  return s\nend\nlocal t = {}\n");
                if (read_mode) try w.print("for i = 1, {d} do t[i] = i + {d} end\n", .{ n, cval });
                try w.print("local r1 = work(t, t, {d})\nlocal d1, d2 = {{}}, {{}}\n", .{n});
                if (read_mode) try w.print("for i = 1, {d} do d1[i] = i * 2 end\n", .{n});
                try w.print("local r2 = work(d1, d2, {d})\nprint(r1, r2, #t, #d2)\n", .{n});
            } else if (kind == 1) {
                const sc = rng.pick([]const u8, &.{ "0.25", "0.5", "0.75", "1.25" });
                try w.writeAll("local function work(a, b, n)\n  local s = 0.0\n  for i = 1, n do\n");
                if (read_mode) {
                    try w.print("    s = s + (a[i] or 0.0)\n    b[i + n] = i * ({s})\n", .{sc});
                } else {
                    try w.print("    local v = i * ({s}) + {d}.5\n    a[i] = v\n    b[i + n] = v + 0.25\n    s = s + v\n", .{ sc, cval });
                }
                try w.writeAll("  end\n  return s\nend\nlocal t = {}\n");
                if (read_mode) try w.print("for i = 1, {d} do t[i] = i + 0.5 end\n", .{n});
                try w.print("local r1 = work(t, t, {d})\nlocal d1, d2 = {{}}, {{}}\n", .{n});
                if (read_mode) try w.print("for i = 1, {d} do d1[i] = i * 0.5 end\n", .{n});
                try w.print("local r2 = work(d1, d2, {d})\nprint(r1, r2, #t, #d2)\n", .{n});
            } else {
                try w.writeAll("local function work(a, b, n)\n  local c = 0\n  for i = 1, n do\n");
                if (read_mode) {
                    try w.writeAll("    if a[i] then c = c + 1 end\n    b[i + n] = false\n");
                } else {
                    try w.print("    local v = (i % {d}) == 0\n    a[i] = v\n    b[i + n] = v\n    if v then c = c + 1 end\n", .{kmod});
                }
                try w.writeAll("  end\n  return c\nend\nlocal t = {}\n");
                if (read_mode) try w.print("for i = 1, {d} do t[i] = true end\n", .{n});
                try w.print("local r1 = work(t, t, {d})\nlocal d1, d2 = {{}}, {{}}\n", .{n});
                if (read_mode) try w.print("for i = 1, {d} do d1[i] = (i % 2 == 0) end\n", .{n});
                try w.print("local r2 = work(d1, d2, {d})\nprint(r1, r2, #t, #d2)\n", .{n});
            }
            return .{ .families = F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aliases_param_growth" };
        },
        else => {
            // F1: Field alias s.a[i + gap] = ... across dense_i64, dense_f64, bool_*
            const kind = rng.usizeRange(0, 2);
            const n = rng.usizeRange(48, 180);
            const gap = rng.usizeRange(50, 150);
            const cval = rng.range(1, 80);
            try w.writeAll("-- witness: aliases_field_growth\n");
            try w.writeAll("local t = {}\nlocal s = { a = t }\n");
            if (kind == 0) {
                try w.print("for i = 1, {d} do\n  t[i] = i + {d}\n  s.a[i + {d}] = {d}\nend\nprint(t[2], t[{d}], #t)\n", .{ n, cval, gap, cval + 5, n });
            } else if (kind == 1) {
                const sc = rng.pick([]const u8, &.{ "0.25", "0.5", "0.75", "1.5" });
                try w.print("for i = 1, {d} do\n  t[i] = i * ({s}) + {d}.5\n  s.a[i + {d}] = {d}.25\nend\nprint(t[2], t[{d}], #t)\n", .{ n, sc, cval, gap, cval, n });
            } else {
                const kmod = rng.usizeRange(2, 6);
                try w.print("for i = 1, {d} do\n  local v = (i % {d}) == 0\n  t[i] = v\n  s.a[i + {d}] = not v\nend\nprint(t[2], t[{d}], #t)\n", .{ n, kmod, gap, n + gap });
            }
            return .{ .families = F3_RECORDS | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aliases_field_growth" };
        },
    }
}

/// New AOT bug-family shape #1: targets F1, F6, F9 (+ F2) including H3 trig/log2arg and L1 bitstr.
fn emitAotArithEdge(w: *std.Io.Writer, rng: *Rng, _: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 6);
    switch (sub) {
        0 => {
            // Pow edges + exact int/frac + negative base + +-0.0 + sqrt
            const base_i = rng.range(-12, 16);
            const exp_s = rng.pick([]const u8, &.{ "-3", "-2", "-1", "0", "0.5", "1", "2", "3", "4", "1.5", "2.5" });
            const fbase_i = rng.range(1, 64);
            const fbase_frac = rng.pick([]const u8, &.{ "0", "25", "5", "75" });
            const p_odd = rng.pick(i64, &.{ 1, 3, 5 });
            const p_even = rng.pick(i64, &.{ 2, 4, 6 });
            try w.writeAll("-- witness: aot_arith_pow_edges\n");
            try w.print("local a = ({d}) ^ ({s})\n", .{ base_i, exp_s });
            try w.print("local b = ({d}.{s}) ^ 0.5\n", .{ fbase_i, fbase_frac });
            try w.print("local c = ({d}.{s}) ^ (-0.5)\n", .{ fbase_i, fbase_frac });
            try w.print("local d = (-0.0) ^ {d}\nlocal e = (-0.0) ^ {d}\n", .{ p_odd, p_even });
            try w.writeAll("print(a == a, a, b, c, 1.0 / d > 0, 1.0 / e > 0)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_pow_edges" };
        },
        1 => {
            // Bitwise shifts (<<, >>, overshift, negative shift) + floor/ceil + tonumber + constant divmod
            const a = rng.range(-1000000, 1000000);
            const sh = rng.pick(i64, &.{ -128, -64, -63, -5, -1, 0, 1, 5, 31, 62, 63, 64, 128 });
            const base = rng.pick(usize, &.{ 2, 8, 10, 16, 36 });
            const d_k = rng.pick(i64, &.{ -13, -8, -7, -3, -1, 1, 3, 7, 8, 13, 41 });
            try w.writeAll("-- witness: aot_arith_shift_floor_tonumber\n");
            try w.print("local a = {d}\nlocal sh = {d}\n", .{ a, sh });
            try w.writeAll("local s1 = a << sh\nlocal s2 = a >> sh\n");
            try w.print("local q, r = a // ({d}), a % ({d})\n", .{ d_k, d_k });
            try w.print("local f1 = math.floor({d}.75)\nlocal f2 = math.ceil({d}.25)\n", .{ rng.range(-500, 500), rng.range(-500, 500) });
            try w.print("local tn = tonumber(\"{d}\", {d})\n", .{ rng.range(10, 99), if (base < 10) @as(usize, 10) else base });
            try w.writeAll("print(s1, s2, q, r, f1, f2, tn)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_shift_floor_tonumber" };
        },
        2 => {
            // Mixed int/float for-loop bounds (including fractional, negative step, huge float)
            const start = rng.range(-25, 25);
            const lim_s = rng.pick([]const u8, &.{ "12.5", "12.0", "-12.5", "0.0", "1e100", "-1e100", "0.0/0.0", "19.75", "-19.25" });
            const step = rng.pick(i64, &.{ 1, 2, 3, 4, -1, -2, -3, -4 });
            const cap = rng.usizeRange(10, 40);
            try w.writeAll("-- witness: aot_arith_mixed_for_limit\n");
            try w.print("local cnt = 0\nlocal sum = {d}\n", .{rng.range(-50, 50)});
            try w.print("for i = {d}, {s}, {d} do\n  cnt = cnt + 1\n  sum = sum + i\n  if cnt >= {d} then break end\nend\n", .{ start, lim_s, step, cap });
            try w.writeAll("print(cnt, sum)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_arith_mixed_for_limit" };
        },
        3 => {
            // Intentional runtime error parity: bitwise on float/string or int div-by-zero
            const which = rng.usizeRange(0, 2);
            const pre_v = rng.range(1, 99999);
            if (which == 0) {
                const fv = rng.range(-50, 50);
                try w.writeAll("-- witness: aot_fault_bitwise_float\n");
                try w.writeAll("local function inner(x) return x & 1 end\n");
                try w.print("print(\"before\", {d})\n", .{pre_v});
                try w.print("print(inner({d}.5))\n", .{fv});
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_fault_bitwise_float" };
            } else if (which == 1) {
                const num = rng.range(-1000, 1000);
                try w.writeAll("-- witness: aot_fault_div_zero\n");
                try w.writeAll("local function div_helper(a, b) return a // b end\n");
                try w.print("print(\"pre\", {d})\n", .{pre_v});
                try w.print("print(div_helper({d}, 0))\n", .{num});
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_fault_div_zero" };
            } else {
                const snum = rng.range(0, 999);
                try w.writeAll("-- witness: aot_fault_bitwise_string\n");
                try w.print("print(\"bitstr\", {d})\n", .{pre_v});
                try w.print("print(\"{d}\" | 0)\n", .{snum});
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_fault_bitwise_string" };
            }
        },
        4 => {
            // *_kr register pressure: chain of many live temporaries + constant operands
            const k = rng.range(-5000, 5000);
            const m = rng.range(2, 7);
            const bias = rng.range(1, 31);
            const d = rng.pick(i64, &.{ 2, 3, 5, 7 });
            try w.writeAll("-- witness: aot_arith_kr_pressure\n");
            try w.print("local x0 = {d}\n", .{k});
            for (1..24) |i| {
                try w.print("local x{d} = (x{d} * {d} + {d}) - (x{d} // {d})\n", .{ i, i - 1, m, @as(i64, @intCast(i)) + bias, i - 1, d });
            }
            try w.writeAll("local total = 0\n");
            for (0..24) |i| {
                try w.print("total = total + x{d}\n", .{i});
            }
            try w.writeAll("print(total, x23)\n");
            return .{ .families = F1_ARITH | F2_REGPRESSURE, .witness = "aot_arith_kr_pressure" };
        },
        5 => {
            // Trialed math library edges: floor/ceil/abs/sqrt/min/max/fmod + fractional pow
            const x_int = rng.range(-200, 200);
            const x_frac = rng.usizeRange(0, 999);
            const p_base = rng.range(1, 250);
            const p_exp = rng.pick([]const u8, &.{ "-2.5", "-1.5", "-0.5", "0.5", "1.5", "2.5", "3.25" });
            const mod_d = rng.pick([]const u8, &.{ "3.5", "-3.5", "0.25", "7.0", "-1.25" });
            const y_int = rng.range(-200, 200);
            try w.writeAll("-- witness: aot_math_trialed_edges\n");
            try w.print("local x = {d}.{d:0>3}\n", .{ x_int, x_frac });
            try w.print("local y = {d}.5\n", .{y_int});
            try w.print("local p = ({d}.25) ^ ({s})\n", .{ p_base, p_exp });
            try w.print("print(math.floor(x), math.ceil(x), math.abs(x), math.sqrt(math.abs(x)), math.min(x, y), math.max(x, y), math.fmod(x, {s}), p)\n", .{mod_d});
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_math_trialed_edges" };
        },
        else => {
            // Strict IEEE-754 non-FMA and -0.0 / NaN comparison polarity
            const c = rng.pick([]const u8, &.{ "1.0000000000000002", "1.3333333333333333", "0.1", "0.3", "0.7", "2.3333333333333335" });
            const b_i = rng.range(2, 29);
            const d_i = rng.range(-50, 50);
            try w.writeAll("-- witness: aot_ieee_nonfma_polarity\n");
            try w.print("local a = {s}\nlocal b = {d}.0\nlocal c = -a * b\n", .{ c, b_i });
            try w.print("local r = (a * b) + c + ({d}.0 * 0.0)\n", .{d_i});
            try w.writeAll("local z = -0.0\nlocal nan = 0.0 / 0.0\n");
            try w.writeAll("local c1 = (z < 0.0) and 1 or 0\n");
            try w.writeAll("local c2 = (nan < 1.0) and 1 or 0\n");
            try w.writeAll("local c3 = (1.0 < nan) and 1 or 0\n");
            try w.writeAll("print(r, c1, c2, c3, 1.0 / z < 0)\n");
            return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_ieee_nonfma_polarity" };
        },
    }
}

/// New AOT bug-family shape #2: targets F2, F3, F4, F8, F9 including C2 (recursive rec alias) & C3 (a loop-local
/// value kept through a second name).
fn emitAotRecordsTables(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, if (profile == .aot) 12 else 10);
    switch (sub) {
        12 => {
            // B1-B7 boolean arrays: 1-bit/2-bit/1-byte bulk fills, periodic strides 2..73, holes + #t + reuse
            const n = rng.pick(usize, &.{ 1, 7, 31, 32, 63, 64, 65, 127, 128, 193, 256, 257, 513 });
            const step1 = rng.pick(usize, &.{ 2, 3, 4, 5, 7, 8, 15, 16, 17, 31, 32, 33, 63, 64, 65, 73 });
            const start1 = rng.usizeRange(1, if (n > 5) 5 else n);
            const rounds = rng.usizeRange(2, 6);
            const cut = rng.usizeRange(1, n);
            try w.writeAll("-- witness: aot_bool_array_b1_b7\n");
            try w.writeAll("local total = 0\n");
            try w.print("for r = 1, {d} do\n", .{rounds});
            try w.print("  local sz = (r % 2 == 1) and {d} or {d}\n", .{ n, if (n > 17) n / 2 else n });
            try w.writeAll("  local a = {}\n");
            try w.writeAll("  for i = 1, sz do a[i] = true end\n");
            try w.print("  for i = {d}, sz, {d} do a[i] = false end\n", .{ start1, step1 });
            try w.writeAll("  local b = {}\n");
            try w.writeAll("  for i = 1, sz do b[i] = true end\n");
            try w.print("  for i = {d}, sz, {d} do b[i] = nil end\n", .{ start1, step1 });
            try w.print("  local kcut = ({d} <= sz) and {d} or sz\n", .{ cut, cut });
            try w.writeAll("  b[kcut] = false\n");
            try w.writeAll("  local ca, cb = 0, 0\n");
            try w.writeAll("  for i = 1, sz do\n    if a[i] then ca = ca + 1 end\n    if b[i] == true then cb = cb + 1 end\n  end\n");
            try w.writeAll("  total = total + ca + cb + #a + #b\nend\n");
            try w.writeAll("print(total)\n");
            return .{ .families = F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_bool_array_b1_b7" };
        },
        11 => {
            // Loop-local boolean tables: `#t` over random holes, and a set whose keys grow every round
            const rounds = rng.usizeRange(8, 30);
            const step = rng.usizeRange(1, 4);
            const start = rng.usizeRange(1, 6);
            const cut = rng.usizeRange(1, 9);
            const stride = rng.pick([]const u8, &.{ "7", "1000", "5003", "70001" });
            try w.writeAll("-- witness: aot_loop_bool_border\n");
            try w.print("for r = 1, {d} do\n  local t, seen = {{}}, {{}}\n", .{rounds});
            try w.print("  for i = {d}, r * 3, {d} do t[i] = i % 3 == 0 end\n  local a = #t\n", .{ start, step });
            try w.print("  if r * 3 > {d} then t[r * 3 - {d}] = nil end\n  local b = #t\n", .{ cut, cut });
            try w.print("  t[r + {d}] = true\n  t[1] = false\n  local c = 0\n", .{cut});
            try w.print("  for j = 1, 12 do\n    local k = r * {s} + j % 5\n", .{stride});
            try w.writeAll("    if not seen[k] then seen[k] = true c = c + 1 end\n  end\n");
            try w.print("  print(a, b, #t, c, seen[r], seen[r * {s}])\nend\n", .{stride});
            return .{ .families = F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_loop_bool_border" };
        },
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
            const bsub = rng.usizeRange(0, 2);
            if (bsub == 0) {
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
            } else if (bsub == 1) {
                // F2: Hole-heavy overwrites of hash-resident keys at VM_ASIZE with #t (bool_1byte, bool_2bit, dense/dyn)
                const base = rng.pick(usize, &.{ 4, 8, 16, 32, 64 });
                const extra_k = rng.usizeRange(base + 10, base + 400);
                const del_k = base - rng.usizeRange(1, if (base > 4) 3 else 1);
                const ow_val = if (rng.coin(1, 2)) "true" else "false";
                const use_loop = rng.coin(1, 2);
                const k_hi = base + rng.usizeRange(2, 12);
                try w.writeAll("-- witness: aot_border_overwrite_vm_asize\n");
                try w.writeAll("local t = {}\n");
                if (use_loop) {
                    // 2-bit bulk/loop bool table
                    try w.print("for i = {d}, {d}, -1 do t[i] = true end\n", .{ base, base / 2 + 1 });
                } else {
                    // 1-byte scalar bool table
                    try w.print("t[{d}] = true\nt[{d}] = true\nt[{d}] = true\nt[{d}] = true\n", .{ base, base - 1, base - 2, if (base > 3) base - 3 else 1 });
                }
                try w.print("t[{d}] = true\nt[{d}] = {s}\nt[{d}] = nil\nlocal b1 = #t\n", .{ extra_k, base, ow_val, del_k });
                try w.print("t[{d}] = false\nt[{d}] = nil\nt[1] = true\nprint(b1, #t, t[{d}], t[{d}])\n", .{ k_hi, base, base, del_k });
                return .{ .families = F4_TABLES, .witness = "aot_border_overwrite_vm_asize" };
            } else {
                // F3: In-place promotion of tracked bool/dense tables (neg / zero / >16M / non-kind) followed by #t
                const pkind = rng.usizeRange(0, 3); // 0=bool_1byte, 1=bool_2bit, 2=dense_i64, 3=dense_f64
                const pmode = rng.usizeRange(0, 2); // 0=neg, 1=zero, 2=>16M
                const k1 = rng.usizeRange(2, 12);
                const k2 = rng.usizeRange(13, 30);
                const k3 = rng.usizeRange(31, 60);
                const kbig = rng.usizeRange(200, 900);
                const kpost = rng.usizeRange(2, 40);
                const neg_off = rng.usizeRange(2, 9);
                const huge_k = 20000000 + rng.usizeRange(1, 500);
                try w.writeAll("-- witness: aot_tracked_promote_border\n");
                if (pmode == 0) {
                    try w.print("local pk = -({d})\n", .{neg_off});
                } else if (pmode == 1) {
                    try w.writeAll("local pk = 1 - 1\n");
                } else {
                    try w.print("local pk = {d}\n", .{huge_k});
                }
                try w.writeAll("local t = {}\n");
                if (pkind == 0) {
                    try w.print("t[{d}] = true\nt[{d}] = true\nt[{d}] = true\nt[{d}] = true\nt[{d}] = nil\n", .{ k1, k2, k3, kbig, k2 });
                    try w.writeAll("local b0 = #t\nt[pk] = true\n");
                    try w.print("t[{d}] = false\nt[{d}] = nil\nprint(b0, #t, t[pk])\n", .{ kpost, k1 });
                } else if (pkind == 1) {
                    try w.print("for i = {d}, {d}, 2 do t[i] = true end\nt[{d}] = nil\nt[{d}] = false\n", .{ k1, k3, k1 + 2, kbig });
                    try w.writeAll("local b0 = #t\nt[pk] = false\n");
                    try w.print("for i = 1, {d}, 3 do t[i] = true end\nt[{d}] = nil\nprint(b0, #t, t[pk])\n", .{ kpost + 4, k3 });
                } else if (pkind == 2) {
                    try w.print("for i = 1, {d} do t[i] = i * 3 end\nt[{d}] = nil\nt[{d}] = 99\n", .{ k2, k1, kbig });
                    try w.writeAll("local b0 = #t\nt[pk] = 77\n");
                    try w.print("t[{d}] = 11\nt[{d}] = nil\nprint(b0, #t, t[pk])\n", .{ kpost, k2 });
                } else {
                    try w.print("for i = 1, {d} do t[i] = i + 0.5 end\nt[{d}] = nil\nt[{d}] = 9.5\n", .{ k2, k1, kbig });
                    try w.writeAll("local b0 = #t\nt[pk] = 7.25\n");
                    try w.print("t[{d}] = 1.25\nt[{d}] = nil\nprint(b0, #t, t[pk])\n", .{ kpost, k2 });
                }
                return .{ .families = F4_TABLES, .witness = "aot_tracked_promote_border" };
            }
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
                const v1 = rng.range(-500, 500);
                const v2 = rng.range(-500, 500);
                try w.writeAll("-- witness: aot_table_nil_nan_read\n");
                try w.print("local t = {{ [1] = {d}, [2] = {d} }}\nlocal nan = 0.0 / 0.0\n", .{ v1, v2 });
                try w.writeAll("print(t[nil], t[nan], t[1], t[2])\n");
                return .{ .families = F4_TABLES | F6_IEEE_FAULT, .witness = "aot_table_nil_nan_read" };
            } else {
                const use_nan = rng.coin(1, 2);
                const tag = rng.range(1, 99999);
                try w.writeAll("-- witness: aot_fault_table_bad_key\n");
                try w.writeAll("local function put(tbl, k, v) tbl[k] = v end\n");
                try w.print("local t = {{}}\nprint(\"before_bad_key\", {d})\n", .{tag});
                if (use_nan) {
                    try w.print("put(t, 0.0 / 0.0, {d})\n", .{rng.range(1, 99)});
                } else {
                    try w.print("put(t, nil, {d})\n", .{rng.range(1, 99)});
                }
                return .{ .families = F4_TABLES | F9_TRACEBACK, .witness = "aot_fault_table_bad_key" };
            }
        },
        4 => {
            // C2: Recursive record overwrite with outer frame alias (must never UAF!)
            const depth = rng.usizeRange(2, 8);
            const mult = rng.range(2, 13);
            const add_k = rng.range(1, 50);
            try w.writeAll("-- witness: aot_c2_rec_recursive_alias\n");
            try w.writeAll("local function step(n, parent)\n");
            try w.print("  local cur = {{ a = n * {d}, b = n + {d} }}\n", .{ mult, add_k });
            try w.writeAll("  if n <= 0 then return cur.a + parent.b end\n");
            try w.writeAll("  local r = step(n - 1, cur)\n");
            try w.print("  cur = {{ a = n + 1, b = n + 2 }}\n", .{});
            try w.writeAll("  return r + cur.a + parent.a\n");
            try w.writeAll("end\n");
            try w.print("local root = {{ a = {d}, b = {d} }}\nprint(step({d}, root))\n", .{ rng.range(1, 50), rng.range(1, 50), depth });
            return .{ .families = F3_RECORDS | F8_LIFETIME_MULTRET, .witness = "aot_c2_rec_recursive_alias" };
        },
        5 => {
            // C3: Loop-local value kept through a second name in an escaping table (must never be reclaimed!)
            const n = rng.usizeRange(6, 28);
            const pfx = rng.pick([]const u8, &.{ "k", "item_", "row", "id_", "v" });
            const off = rng.range(1, 500);
            if (profile == .aot) {
                try w.writeAll("-- witness: aot_c3_loop_record_second_name\n");
                try w.writeAll("local function same(x) return x end\nlocal out = {}\n");
                try w.print("for i = 1, {d} do\n  local s = {{ {s} = i + {d} }}\n", .{ n, pfx, off });
                try w.writeAll("  out[i] = same(s)\nend\n");
                try w.print("print(out[1].{s}, out[{d}].{s}, out[{d}].{s}, #out)\n", .{ pfx, n / 2, pfx, n, pfx });
                return .{ .families = F3_RECORDS | F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_c3_loop_record_second_name" };
            }
            try w.writeAll("-- witness: aot_c3_str_scratch_tostring\n");
            try w.writeAll("local out = {}\n");
            try w.print("for i = 1, {d} do\n", .{n});
            try w.print("  local s = \"{s}\" .. (i + {d})\n", .{ pfx, off });
            try w.writeAll("  out[i] = tostring(s)\n");
            try w.writeAll("end\n");
            try w.print("print(out[1], out[{d}], out[{d}], #out)\n", .{ n / 2, n });
            return .{ .families = F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_c3_str_scratch_tostring" };
        },
        6 => {
            // Second-reference record aliasing via record field, append, and set_list
            const n = rng.usizeRange(12, 48);
            const slots = rng.usizeRange(3, 7);
            const pick1 = rng.usizeRange(1, 5);
            const pick2 = rng.usizeRange(6, n);
            const mul = rng.range(2, 11);
            try w.writeAll("-- witness: aot_alias_rec_field_append_setlist\n");
            try w.writeAll("local q, pairs_t = {}, {}\n");
            try w.print("for i = 1, {d} do q[i] = {{ a = i, b = i * {d} }} end\n", .{ slots, mul });
            try w.print("for i = 1, {d} do\n", .{n});
            try w.print("  local idx = (i % {d}) + 1\n", .{slots});
            try w.print("  q[idx] = {{ a = i, b = i * {d} }}\n", .{mul});
            try w.print("  if i == {d} then q.best = q[idx] end\n", .{pick1});
            const append = if (profile == .jit) "table.insert(q, q[idx])" else "q[#q + 1] = q[idx]";
            try w.print("  if i == {d} then {s} end\n", .{ pick2, append });
            try w.writeAll("  pairs_t[i] = { q[idx], i }\n");
            try w.writeAll("end\n");
            try w.print("print(q[1].a, q.best.a, q[{d}].a, q[{d}].b, pairs_t[{d}][1].a, pairs_t[{d}][1].b)\n", .{ slots + 1, slots + 1, pick1, pick2 });
            return .{ .families = F3_RECORDS | F4_TABLES | F8_LIFETIME_MULTRET, .witness = "aot_alias_rec_field_append_setlist" };
        },
        7 => {
            // Second-reference aliasing via local copy, table key, call arg, and dual-table overwrite
            const n = rng.usizeRange(16, 48);
            const m1 = rng.usizeRange(3, 6);
            const m2 = rng.usizeRange(5, 9);
            const pfx = rng.pick([]const u8, &.{ "name", "key_", "tag", "str_" });
            const witness = if (profile == .jit) "aot_alias_str_key_call_dual" else "aot_alias_table_key_call_dual";
            try w.print("-- witness: {s}\n", .{witness});
            try w.writeAll("local q, o, b, seen, keep, kn = {}, {}, {}, {}, {}, 0\n");
            try w.writeAll("local function put(x) kn = kn + 1 keep[kn] = x end\n");
            try w.print("for i = 1, {d} do\n", .{n});
            try w.print("  local prev = q[(i % {d}) + 1]\n", .{m1});
            try w.writeAll("  if prev then seen[prev] = i end\n");
            if (profile == .jit) {
                try w.print("  put(prev or \"none\")\n  local s = \"{s}\" .. i\n", .{pfx});
            } else {
                try w.print("  put(prev or q)\n  local s = {{ {s} = i }}\n", .{pfx});
            }
            try w.print("  q[(i % {d}) + 1] = s\n  b[(i % {d}) + 1] = s\n  o[i] = s\n", .{ m1, m2 });
            try w.writeAll("end\n");
            if (profile == .jit) {
                try w.print("print(o[1], o[{d}], b[1], keep[1], keep[{d}], seen[\"{s}1\"], seen[\"{s}{d}\"])\n", .{ n, n, pfx, pfx, n });
            } else {
                try w.print("print(o[1].{s}, o[{d}].{s}, b[1].{s}, keep[1] == q, keep[{d}].{s}, seen[o[1]], seen[o[{d}]])\n", .{ pfx, n, pfx, pfx, n, pfx, n });
            }
            return .{ .families = F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = witness };
        },
        8 => {
            // Second-reference aliasing via closure upvalue capture and an outer name (JIT: a global, rawget/rawset)
            const n = rng.usizeRange(10, 36);
            const slots = rng.usizeRange(3, 6);
            const pfx = rng.pick([]const u8, &.{ "u", "cap_", "g_" });
            if (profile == .aot) {
                try w.writeAll("-- witness: aot_alias_upval_outer\n");
                try w.writeAll("local q, out, fns, keep = {}, {}, {}, nil\n");
                try w.print("for i = 1, {d} do\n  local idx = (i % {d}) + 1\n  local s = {{ {s} = i }}\n", .{ n, slots, pfx });
                try w.print("  q[idx] = s\n  fns[i] = function() return s.{s} end\n", .{pfx});
                try w.writeAll("  if i == 2 then keep = q[idx] end\n  out[i] = q[idx]\nend\n");
                try w.print("print(fns[1](), fns[{d}](), keep.{s}, out[1].{s}, out[{d}].{s}, keep == out[2])\n", .{ n, pfx, pfx, n, pfx });
                return .{ .families = F3_RECORDS | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_alias_upval_outer" };
            }
            try w.writeAll("-- witness: aot_alias_upval_global_raw\n");
            try w.writeAll("local q, out, fns = {}, {}, {}\n");
            try w.print("for i = 1, {d} do\n", .{n});
            try w.print("  local idx = (i % {d}) + 1\n", .{slots});
            try w.print("  local s = \"{s}\" .. i\n", .{pfx});
            try w.writeAll("  rawset(q, idx, s)\n");
            try w.writeAll("  fns[i] = function() return s end\n");
            try w.writeAll("  if i == 2 then G_KEEP_ALIAS = rawget(q, idx) end\n");
            try w.writeAll("  rawset(out, i, rawget(q, idx))\n");
            try w.writeAll("end\n");
            try w.print("print(fns[1](), fns[{d}](), G_KEEP_ALIAS, rawget(out, 1), rawget(out, {d}))\n", .{ n, n });
            return .{ .families = F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_alias_upval_global_raw" };
        },
        9 => {
            const va = rng.range(-200, 200);
            const vb = rng.range(-200, 200);
            try w.writeAll("-- witness: aot_bounded_cycle_region\n");
            try w.print("local a = {{ val = {d} }}\nlocal b = {{ val = {d} }}\n", .{ va, vb });
            try w.writeAll("a.peer = b\nb.peer = a\n");
            try w.print("print(a.val + b.peer.val + a.peer.val + {d})\n", .{rng.range(1, 500)});
            return .{ .families = F3_RECORDS | F8_LIFETIME_MULTRET, .witness = "aot_bounded_cycle_region" };
        },
        else => {
            const tag = rng.range(1, 99999);
            try w.writeAll("-- witness: aot_fault_nil_field_traceback\n");
            try w.writeAll("local function leaf(rec) return rec.x end\n");
            try w.writeAll("local function mid(rec) return leaf(rec) end\n");
            try w.print("print(\"pre_nil_field\", {d})\n", .{tag});
            try w.writeAll("print(mid(nil))\n");
            return .{ .families = F3_RECORDS | F9_TRACEBACK, .witness = "aot_fault_nil_field_traceback" };
        },
    }
}

/// New AOT bug-family shape #3: targets F2, F5, F7, F8, F9 including C1 (vec edge cases) & C5 (100..1000 recursion).
fn emitAotClosuresVec(w: *std.Io.Writer, rng: *Rng, profile: Profile) !EmitMeta {
    const sub = rng.usizeRange(0, 5);
    switch (sub) {
        0 => {
            // Sibling lexical `do ... end` upvalue close & register-slot reuse
            const a = rng.range(-500, 500);
            const b = rng.range(-500, 500);
            const d1 = rng.range(1, 20);
            const d2 = rng.range(1, 20);
            try w.writeAll("-- witness: aot_sibling_do_upvalue_close\n");
            try w.writeAll("local f1, f2\n");
            try w.print("do\n  local x = {d}\n  f1 = function(d) x = x + d; return x end\nend\n", .{a});
            try w.print("do\n  local y = {d}\n  f2 = function(d) y = y + d; return y end\nend\n", .{b});
            try w.print("print(f1({d}), f2({d}), f1({d}), f2({d}))\n", .{ d1, d2, d1 + 2, d2 + 3 });
            return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_sibling_do_upvalue_close" };
        },
        1 => {
            // RAW/WAR/WAW alias-guarded directional FP array stencil + C1 vectorizer traps (move, store-before-compute, live post-loop temp)
            const n = rng.usizeRange(16, 72);
            const mode = rng.usizeRange(0, 62);
            const sc = rng.pick([]const u8, &.{ "0.25", "0.5", "0.75", "1.25", "1.5" });
            const k1 = rng.pick([]const u8, &.{ "0.75", "1.25", "0.5", "1.5", "-0.75" });
            const k2 = rng.pick([]const u8, &.{ "0.125", "0.25", "-0.125", "0.375" });
            try w.writeAll("-- witness: aot_vec_stencil_alias\n");
            try w.writeAll("local a, b, c = {}, {}, {}\n");
            try w.print("for i = 1, {d} do a[i] = i * ({s}); b[i] = (i % {d}) * 0.5; c[i] = 0.0 end\n", .{ n, sc, rng.usizeRange(3, 11) });
            if (mode == 0) {
                try w.print("for i = 1, {d} do c[i] = (a[i] * ({s}) + b[i]) * 0.5 + ({s}) end\n", .{ n, k1, k2 });
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + a[i] + c[i] end\nprint(s)\n", .{n});
            } else if (mode == 1) {
                try w.print("for i = 1, {d} do a[i + 1] = a[i] * ({s}) + ({s}) end\n", .{ n - 1, k1, k2 });
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + a[i] end\nprint(s)\n", .{n});
            } else if (mode == 2) {
                try w.print("for i = {d}, 2, -1 do a[i - 1] = a[i] * ({s}) - b[i] end\n", .{ n, k1 });
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + a[i] end\nprint(s)\n", .{n});
            } else if (mode == 3) {
                // C1a: live post-loop temporary inside vector-shaped loop
                try w.writeAll("local last = 0.0\n");
                try w.print("for i = 1, {d} do last = a[i] * ({s}); c[i] = last end\n", .{ n, k1 });
                try w.print("print(last, c[{d}])\n", .{n});
            } else if (mode == 4) {
                // C1b: store-before-compute delay filter (`c[i] = prev; prev = a[i] + b[i]`)
                try w.print("local prev = {s}\n", .{k2});
                try w.print("for i = 1, {d} do c[i] = prev; prev = a[i] + b[i] end\n", .{n});
                try w.print("print(prev, c[1], c[{d}])\n", .{n});
            } else if (mode == 5) {
                // C1c: extra `.move` updating outer accumulator inside vector-shaped loop
                try w.writeAll("local seen = 0.0\n");
                try w.print("for i = 1, {d} do local v = a[i] + b[i]; c[i] = v; seen = v end\n", .{n});
                try w.print("print(seen, c[{d}])\n", .{n});
            } else if (mode == 6) {
                // Freeze #6 Target 1: simd_int_lane + shifted-iv inline helper (`i - 1` / `i + 1`) + bitwise/mul
                const m1 = rng.range(2, 9);
                const sh = rng.usizeRange(1, 3);
                try w.print("local function h(x, y, idx) local u = x[idx]; local v = y[idx]; return (u * {d} + v) ~ (u >> {d}) end\n", .{ m1, sh });
                try w.writeAll("local ia, ib, ic = {}, {}, {}\n");
                try w.print("for i = 1, {d} do ia[i] = i * 5 - 7; ib[i] = i * 3 + 2; ic[i] = 0 end\n", .{n});
                try w.writeAll("local is = 0\n");
                try w.print("for i = 2, {d} do local r = h(ia, ib, i - 1); ic[i] = r; is = is + r end\n", .{n});
                try w.print("print(is, ic[2], ic[{d}])\n", .{n});
                return .{ .families = F1_ARITH | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f6_simd_shifted_inline" };
            } else if (mode == 7) {
                // Freeze #6: 2D row-array (`local row = m[i]`) + 2D flat `base + j`
                const rows = rng.usizeRange(4, 9);
                const cols = rng.usizeRange(5, 13);
                const seed_k = rng.range(1, 17);
                try w.writeAll("local mat = {}\n");
                try w.print("for i = 1, {d} do local r = {{}}; for j = 1, {d} do r[j] = i * {d} + j end; mat[i] = r end\n", .{ rows, cols, seed_k });
                try w.writeAll("local s1 = 0\n");
                try w.print("for i = 1, {d} do local r = mat[i]; for j = 1, {d} do s1 = s1 + r[j] end end\n", .{ rows, cols });
                try w.writeAll("local flat = {}\n");
                try w.print("for i = 1, {d} do flat[i] = i * 2 + {d} end\n", .{ rows * cols, seed_k });
                try w.writeAll("local s2 = 0\n");
                try w.print("for i = 0, {d} do local base = i * {d}; for j = 1, {d} do s2 = s2 + flat[base + j] end end\n", .{ rows - 1, cols, cols });
                try w.writeAll("print(s1, s2)\n");
                return .{ .families = F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f6_2d_row_and_base_reg" };
            } else if (mode == 8) {
                // Freeze #6: reverse `for i = n, 1, -1` + `break` early exit + reused-slot arbitrary read
                const lim = rng.usizeRange(12, n);
                const mul_k = rng.usizeRange(3, 13);
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = {d}, 1, -1 do\n  local j = ((i * {d}) % {d}) + 1\n  s = s + a[i] + a[j]\n  if i == 3 then break end\nend\nprint(s)\n", .{ lim, mul_k, n });
                return .{ .families = F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f6_reverse_for_break_reused" };
            } else if (mode == 9) {
                // Freeze #6: 0-ULP pow/floordiv/floor/ceil/abs/min/max AVX2 + dynamic int pow
                const exp_k = rng.range(-8, 8);
                try w.writeAll("local s1, s2, s3 = 0.0, 0.0, 0.0\n");
                try w.print("for i = 1, {d} do\n  local x = math.min(math.max(math.abs(a[i]) + 0.5, 1.0), 6.0)\n  c[i] = x\n  s1 = s1 + (x ^ -1) + (x ^ -0.5) + (x // 0.75)\n  s2 = s2 + math.floor(a[i]) + math.ceil(b[i])\n  s3 = s3 + (x ^ {d})\nend\nprint(s1, s2, s3, c[{d}])\n", .{ n, exp_k, n });
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f6_pow_math_vec" };
            } else if (mode == 10) {
                // Freeze #6: canonical RecordSchema + `.self_upval`/`.inline_closure_upval` + 2-level call chain
                const step_v = rng.pick([]const u8, &.{ "0.25", "0.5", "0.125", "0.75" });
                try w.writeAll("local function clmp(v) if v > 50.0 then return 50.0 elseif v < -50.0 then return -50.0 end return v end\n");
                try w.writeAll("local r1 = { x = 1.0, y = 2.0 }\nlocal r2 = { x = 3.0, y = 4.0 }\n");
                try w.print("local function upd(d) r1.x = clmp(r1.x + d); r1.y = r1.y + r1.x * ({s}); return r1.x + r1.y end\n", .{step_v});
                try w.writeAll("local tot = 0.0\n");
                try w.print("for i = 1, {d} do local r = (i % 2 == 0) and r1 or r2; tot = tot + upd(a[i] * 0.1) + r.x + r.y end\nprint(tot, r1.x, r1.y)\n", .{n});
                return .{ .families = F3_RECORDS | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f6_record_closure_chain" };
            } else if (mode == 11) {
                // Freeze #7 Targets 2 & 4: AVX2 stencil scalar tail with local copy (`fwd_b`) + 3-phase OOB split
                const m1 = rng.range(2, 7);
                const bias = rng.range(-11, 11);
                try w.writeAll("local ia, ib = {}, {}\n");
                try w.print("for i = 1, {d} do ia[i] = i * {d} + ({d}); ib[i] = 0 end\n", .{ n, m1, bias });
                try w.print("for i = 2, {d} do local l = ia[i - 1]; local c = ia[i]; local r = ia[i + 1]; ib[i] = (l + c) * 2 - r + l end\n", .{n - 1});
                try w.writeAll("local s1, s2 = 0, 0.0\n");
                try w.print("for i = 1, {d} do local l = ib[i - 1] or 0; local r = ib[i + 1] or 0; s1 = s1 + l + ib[i] + r end\n", .{n});
                try w.print("for i = 1, {d} do local v = a[i - 1] or 0.0; s2 = s2 + v end\n", .{n});
                try w.print("print(s1, s2, ib[2], ib[{d}])\n", .{n - 1});
                return .{ .families = F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f7_stencil_tail_and_oob_split" };
            } else if (mode == 12) {
                // Freeze #7 Targets 3 & 5: polymorphic 2-shape `.record` union + `TAG_TABLE|TAG_NIL` field access + mixed int/float `.boxed9`
                const k = rng.range(1, 13);
                try w.writeAll("local function upd_poly(r, d) r.x = r.x + d; return r.x + r.y + (r.z or 7) end\n");
                try w.writeAll("local p1 = { x = 1, y = 2 }\nlocal p2 = { x = 3, y = 4, z = 5 }\n");
                try w.writeAll("local arr = {}\n");
                try w.print("for i = 1, {d} do arr[i] = (i % 2 == 0) and p1 or p2 end\n", .{n});
                try w.writeAll("local tot = 0\n");
                try w.print("for i = 1, {d} do local r = arr[i]; if r ~= nil then tot = tot + upd_poly(r, {d}) end end\n", .{ n + 4, k });
                try w.writeAll("local mx = {}\n");
                try w.print("for i = 1, {d} do mx[i] = 0 end\n", .{n});
                try w.print("for i = 1, {d} do mx[i] = i * 0.25 end\n", .{n});
                try w.writeAll("local mf = 0.0\n");
                try w.print("for i = 1, {d} do mf = mf + mx[i] end\nprint(tot, mf, p1.x, p2.x)\n", .{n});
                return .{ .families = F3_RECORDS | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f7_poly_record_boxed9" };
            } else if (mode == 13) {
                // Freeze #8 Target A: fractional pow fast paths (0.25, 0.3, 0.75, 1.5, -1.5, 2.5, 1/3, -0.7) + float // and %
                const fexp = rng.pick([]const u8, &.{ "0.25", "0.3", "0.75", "1.5", "-1.5", "2.5", "-0.7" });
                try w.writeAll("local s1, s2 = 0.0, 0.0\n");
                try w.print("for i = 1, {d} do\n  local x = a[i] + 1.25\n  s1 = s1 + (x ^ ({s})) + (i ^ 0.25) + (x ^ (1.0 / 3.0))\n  s2 = s2 + (x // 1.25) + (x % 0.75)\nend\nprint(s1, s2)\n", .{ n, fexp });
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f8_pow_frac_and_poly_flt" };
            } else if (mode == 14) {
                // Freeze #8 Target B: forward/reverse dense recurrence forwarding + ping-pong a, b = b, a
                const rounds = rng.usizeRange(2, 6);
                try w.print("for i = 2, {d} do a[i] = a[i - 1] * ({s}) + b[i] end\n", .{ n, k1 });
                try w.print("for i = {d}, 1, -1 do a[i] = a[i + 1] * 0.5 + ({s}) end\n", .{ n - 1, k2 });
                try w.print("for r = 1, {d} do\n  for i = 2, {d} do c[i] = (a[i - 1] + a[i] + a[i + 1]) * 0.25 end\n  a, c = c, a\nend\n", .{ rounds, n - 1 });
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + a[i] end\nprint(s, a[2], a[{d}])\n", .{ n, n - 1 });
                return .{ .families = F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f8_recur_fwd_and_pingpong" };
            } else if (mode == 15) {
                // Freeze #8 Target C: for_norm_flt_limit + scalar_int_for_guard + counted_while TAG_NUM guard
                const lim_i = rng.usizeRange(12, 48);
                const use_f = rng.usizeRange(0, 1);
                const st_f = rng.pick([]const u8, &.{ "0.5", "0.25", "1.0", "1.5" });
                try w.print("local lim = ({d} == 1) and ({d} + 0.5) or {d}\n", .{ use_f, lim_i, lim_i });
                try w.writeAll("local s1, s2, s3 = 0, 0, 0\n");
                try w.print("for x = 0.0, {d}, {s} do s1 = s1 + 1 end\n", .{ lim_i, st_f });
                try w.writeAll("for i = lim, 1, -1 do s2 = s2 + i * 3 - 1 end\n");
                try w.writeAll("local j = 1\nwhile j <= lim do s3 = s3 + j * 2 + 1; j = j + 1 end\n");
                try w.writeAll("print(s1, s2, s3)\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_f8_for_flt_limit_and_sifg" };
            } else if (mode == 16) {
                // Freeze #8 Target C: loop-varying idiv/mod + AVX2 int_to_f64(inv + j) + 4-op Horner
                const base_i = rng.range(-40, 40);
                const num_i = rng.range(-500, 500);
                try w.writeAll("local q, r, hf = 0, 0, 0.0\n");
                try w.print("for d = 1, {d} do q = q + ({d} // d) + ({d} // (-d)); r = r + ({d} % d) + ({d} % (-d)) end\n", .{ n, num_i, num_i, num_i, num_i });
                try w.print("local inv = {d}\nfor j = 1, {d} do local x = (inv + j) * 0.125; hf = hf + (((x * 0.25 + 0.5) * x - 0.75) * x + 1.0) end\n", .{ base_i, n });
                try w.writeAll("print(q, r, hf)\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f8_div_vary_and_vec_f64" };
            } else if (mode == 17) {
                // Freeze #9 Target 2A: AVX2 fp_floor/fp_ceil (-0.0 normalization!) + .pow with const local + ^0/^1 + get_global math in helper
                const e1 = rng.pick([]const u8, &.{ "0.0", "1.0", "2.0", "0.5", "-0.5", "-1.0" });
                try w.writeAll("local function fl_step(x) return math.floor(x * 1.25 - 0.5) + math.ceil(x * 0.75) end\n");
                try w.print("local e = {s}\nlocal s = 0.0\n", .{e1});
                try w.print("for i = 1, {d} do\n  local x = a[i] + 0.5\n  c[i] = fl_step(x) + (x ^ e) + (x ^ 0) + (x ^ 1)\n  s = s + c[i]\nend\n", .{n});
                try w.writeAll("local negz = -0.0\nprint(s, 1.0 / math.floor(negz), 1.0 / math.ceil(negz), c[1])\n");
                return .{ .families = F1_ARITH | F5_CLOSURES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f9_vec_floor_ceil_and_const_pow" };
            } else if (mode == 18) {
                // Freeze #9 Target 2B: guarded inline_math (min/max/sqrt/abs/floor/ceil/fmod) on float|nil & int|nil + c_fmod_f64 parity
                const d_i = rng.range(-13, 13);
                const d_nz: i64 = if (d_i == 0) 7 else d_i;
                try w.writeAll("local ia = {}\n");
                try w.print("for i = 1, {d} do ia[i] = (i - 10) * 3 end\n", .{n});
                try w.writeAll("local sf, si = 0.0, 0\n");
                try w.print("for i = 1, {d} do\n  local j = ((i * 7) % {d}) + 1\n  local x = a[j]\n  local y = b[j] + 0.5\n  sf = sf + math.min(x, y) + math.max(x, y) + math.sqrt(math.abs(x) + 1.0) + math.fmod(x - 5.0, 2.75)\n  si = si + math.fmod(ia[j], {d}) + math.abs(ia[j])\nend\n", .{ n, n, d_nz });
                try w.writeAll("print(sf, si, math.fmod(-7.5, 2.0), math.fmod(7.5, -2.0))\n");
                return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_f9_guarded_inline_math_and_fmod" };
            } else if (mode == 19) {
                // Freeze #9 Target 2C: 2-hop inlined leaf with pow + float // + % + math.fmod + upval array/record + XMM carried reclamation
                try w.writeAll("local st = { gain = 1.25, bias = 0.5 }\n");
                try w.writeAll("local function inner_k(x) return (x ^ 0.5) + (x // 1.5) + math.fmod(x, 2.25) end\n");
                try w.writeAll("local function outer_k(i) local x = a[i] + 1.0; return inner_k(x) * st.gain + st.bias end\n");
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + outer_k(i) end\n", .{n});
                try w.print("for i = 2, {d} do a[i] = ((a[i] + a[i - 1]) * 0.5) ^ 0.5 + 0.5 end\n", .{n});
                try w.print("print(s, a[{d}])\n", .{n});
                return .{ .families = F1_ARITH | F3_RECORDS | F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aot_f9_inline_pow_fmod_and_carried_xmm" };
            } else if (mode == 20) {
                // Freeze #10: tail-call & nested open-arg inline_math + closure upval + O(N) diamond if/else in pure callee
                const lo_s = rng.pick([]const u8, &.{ "-1.5", "-2.25", "0.25" });
                const hi_s = rng.pick([]const u8, &.{ "2.5", "3.75", "5.0" });
                try w.print("local sc, lo, hi = {s}, {s}, {s}\n", .{ sc, lo_s, hi_s });
                try w.writeAll("local function clamp(x) return math.min(hi, math.max(lo, x)) end\n");
                try w.writeAll("local function step(x)\n  local y = clamp(x * sc - 1.0)\n  if y > 0.5 then y = math.sqrt(math.abs(y) + 1.0) else y = y * 0.5 - 0.25 end\n  if y < 0.0 then y = y * 1.25 else y = y + 0.25 end\n  return math.sqrt(math.abs(y) + 0.5)\nend\n");
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + step(a[i]) end\n", .{n});
                try w.writeAll("print(s, clamp(-9.0), clamp(9.0))\n");
                return .{ .families = F1_ARITH | F5_CLOSURES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f10_tail_open_math_and_diamond_if" };
            } else if (mode == 21) {
                // Freeze #10: AVX2 pow5/pow6/pow_neg3/pow_neg4 + emitPowF64 fractional |yi|<=16 0-ULP parity
                const ef = rng.pick([]const u8, &.{ "0.25", "1.25", "2.75", "5.5", "11.25", "15.75", "-2.5", "-7.25", "-15.5" });
                try w.writeAll("local s1, s2 = 0.0, 0.0\n");
                try w.print("for i = 1, {d} do local x = math.abs(a[i]) + 0.5; s1 = s1 + (x ^ 5) + (x ^ 6) + (x ^ -3) + (x ^ -4) end\n", .{n});
                try w.print("local e = {s}\nfor i = 1, {d} do local x = math.abs(a[i]) + 0.5; s2 = s2 + (x ^ e) end\n", .{ ef, n });
                try w.writeAll("local z = -0.0\nprint(s1, s2, 1.0 / (z ^ 5), 1.0 / (z ^ 6), (-2.0) ^ -3)\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f10_pow_ext_and_frac_0ulp" };
            } else if (mode == 22) {
                // Freeze #10: 3-return and 4-return inlined leaf helpers with tail-wrap and missing-arg nil padding
                try w.writeAll("local function quad(x, y) local p = x + 1.25; local q = (y or 2.5) * 0.5; return p, q, p * q, p - q end\n");
                try w.writeAll("local function wrap4(x, y) return quad(x, y) end\n");
                try w.writeAll("local function tri(x) return x + 1, x * 3, x - 2 end\n");
                try w.writeAll("local s, ti = 0.0, 0\n");
                try w.print("for i = 1, {d} do local r1, r2, r3, r4 = wrap4(a[i], b[i]); s = s + r1 + r2 + r3 + r4; local k1, k2, k3 = tri(i); ti = ti + k1 + k2 + k3 end\n", .{n});
                try w.writeAll("local u1, u2, u3, u4 = quad(1.5)\nprint(s, ti, u1, u2, u3, u4)\n");
                return .{ .families = F1_ARITH | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f10_ret3_ret4_leaf_inline" };
            } else if (mode == 23) {
                // Freeze #10: tonumber dual int|float invariant in AVX2 math.min/max + pure_flt_poly pow/div
                const p_str = rng.pick([]const u8, &.{ "2.5", "3.25", "2", "4" });
                try w.print("local p = tonumber(\"{s}\")\nlocal s1, s2 = 0.0, 0.0\n", .{p_str});
                try w.print("for i = 1, {d} do local x = math.max(a[i], p) - math.min(a[i], p); s1 = s1 + math.sqrt(x + 1.0) + math.abs(x - p) end\n", .{n});
                try w.print("for i = 1, {d} do local x = math.abs(a[i]) + 1.0; s2 = s2 + (x ^ p) + (x / p) end\n", .{n});
                try w.writeAll("print(s1, s2, math.max(1.5, p), math.min(5.5, p))\n");
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f10_tonum_dual_inv_and_poly_pow" };
            } else if (mode == 24) {
                // Freeze #10: pure callee constant-bound inner for (Horner w/ upval dense coef[k] & Newton) + tbl_idx helper
                try w.writeAll("local coef = { 0.1, -0.2, 0.3, -0.4, 0.5, -0.6, 0.7, 0.8 }\n");
                try w.writeAll("local function horner(x) local acc = 0.0; for k = 8, 1, -1 do acc = acc * x + coef[k] end; return acc end\n");
                try w.writeAll("local function newton(v) local x = v * 0.5 + 0.5; for k = 1, 5 do x = (2.0 * x + v / (x * x)) * (1.0 / 3.0) end; return x end\n");
                try w.writeAll("local function eval_t(t, idx) local x = math.abs(t[idx]) + 1.0; return (x ^ 0.5) + (x ^ 2) * 0.25 end\n");
                try w.writeAll("local s1, s2, s3 = 0.0, 0.0, 0.0\n");
                try w.print("for i = 1, {d} do local x = math.abs(a[i]) + 1.0; s1 = s1 + horner(x * 0.1); s2 = s2 + newton(x); s3 = s3 + eval_t(a, i) end\n", .{n});
                try w.writeAll("print(s1, s2, s3)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aot_f10_callee_inner_for_and_upval_tbl" };
            } else if (mode == 25) {
                // Freeze #11: record ctor_fields w/ nested {} + shifted record-field & upval array hoisting
                try w.print("local cfg = {{ x = {{}}, y = {{}}, out = {{}}, gain = {s} }}\n", .{k1});
                try w.print("for i = 1, {d} do cfg.x[i] = a[i]; cfg.y[i] = b[i]; cfg.out[i] = 0.0 end\n", .{n});
                try w.print("for i = 2, {d} do cfg.out[i] = cfg.x[i] * cfg.gain + cfg.y[i - 1] end\n", .{n});
                try w.writeAll("local uv = {}\n");
                try w.print("for i = 1, {d} do uv[i] = a[i] + 1.0 end\n", .{n});
                try w.print("local function sweep(m) local s = 0.0; for i = 2, m do uv[i] = uv[i - 1] * 0.25 + uv[i] * 0.75; s = s + uv[i] + cfg.out[i] end; return s end\n", .{});
                try w.print("print(sweep({d}), cfg.out[{d}], uv[{d}])\n", .{ n, n, n });
                return .{ .families = F1_ARITH | F3_RECORDS | F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aot_f11_rec_field_and_upval_hoist" };
            } else if (mode == 26) {
                // Freeze #11: 2D matrix .get_index2 row hoisting + flat affine 2*i-1 / 2*i indexing
                const rows = rng.usizeRange(4, 9);
                const cols = rng.usizeRange(8, 20);
                try w.writeAll("local mat = {}\n");
                try w.print("for r = 1, {d} do local row = {{}}; for k = 1, {d} do row[k] = r * 0.5 + k * ({s}) end; mat[r] = row end\n", .{ rows, cols, sc });
                try w.writeAll("local ms = 0.0\n");
                try w.print("for r = 1, {d} do for k = 1, {d} do ms = ms + mat[r][k] end end\n", .{ rows, cols });
                const half = n / 2;
                try w.writeAll("local pairs_arr = {}\n");
                try w.print("for i = 1, {d} do pairs_arr[2 * i - 1] = a[i]; pairs_arr[2 * i] = b[i] end\n", .{half});
                try w.writeAll("local ps = 0.0\n");
                try w.print("for i = 1, {d} do ps = ps + pairs_arr[2 * i - 1] * ({s}) - pairs_arr[2 * i] end\n", .{ half, k1 });
                try w.writeAll("print(ms, ps)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f11_mat_index2_row_hoist" };
            } else if (mode == 27) {
                // Freeze #11: direct_reg_abi (0/1/2-arg self-recursive & upval closure) + needs_all_res elision vs multi-res sibling
                const exp_k = rng.usizeRange(3, 7);
                const bias = rng.range(1, 15);
                try w.writeAll("local function ipow(x, e) if e <= 0 then return 1.0 end; if e == 1 then return x end; local h = ipow(x, e // 2); if e % 2 == 0 then return h * h else return h * h * x end end\n");
                try w.print("local function bump(x) return x + {d} end\n", .{bias});
                try w.writeAll("local function both(x, y) return x + y, x - y end\n");
                try w.writeAll("local sp, sm, sb = 0.0, 0.0, 0\n");
                try w.print("for i = 1, {d} do sp = sp + ipow(1.0 + (i % 5) * 0.1, {d}); local u, v = both(a[i], b[i]); sm = sm + u - v; sb = sb + bump(i) end\n", .{ n, exp_k });
                try w.writeAll("print(sp, sm, sb)\n");
                return .{ .families = F1_ARITH | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f11_direct_reg_abi_rec" };
            } else if (mode == 28) {
                // Freeze #11: dynamic step for (+1/-1/+2/0.5) + in_place_rw swap + gather a[idx[i]]
                const step_s = rng.pick([]const u8, &.{ "1", "2", "-1", "-2", "0.5" });
                try w.print("local st = tonumber(\"{s}\")\n", .{step_s});
                try w.writeAll("local idx = {}\n");
                try w.print("for i = 1, {d} do idx[i] = ((i * 5) % {d}) + 1 end\n", .{ n, n });
                try w.print("local s1 = 0.0\nlocal lo = 1\nlocal hi = {d}\nif st < 0 then lo, hi = hi, lo end\n", .{n});
                try w.writeAll("for i = lo, hi, st do local k = math.floor(i); if k >= 1 and k <= #a then s1 = s1 + a[k] end end\n");
                try w.print("for i = 1, {d} do local j = idx[i]; local tmp = a[i]; a[i] = a[j]; a[j] = tmp end\n", .{n});
                try w.writeAll("local s2 = 0.0\n");
                try w.print("for i = 1, {d} do s2 = s2 + a[idx[i]] end\nprint(s1, s2)\n", .{n});
                return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f11_dyn_step_and_swap_inplace" };
            } else if (mode == 29) {
                // Freeze #11: >60-PC hoisted_fast_version body + int|float math.floor cmp + early break
                try w.writeAll("local acc = 0.0\nlocal hits = 0\n");
                try w.print("for i = 1, {d} do\n", .{n});
                try w.writeAll("  local x = a[i] + b[i]\n");
                try w.writeAll("  local y = math.floor(x * 1.5)\n");
                try w.writeAll("  local z = x * 0.5 + 1.0\n");
                try w.writeAll("  local w1 = z * z - x * 0.25\n");
                try w.writeAll("  local w2 = w1 + b[i] * 0.75\n");
                try w.writeAll("  local w3 = w2 * 0.5 + a[i]\n");
                try w.writeAll("  local w4 = w3 - z * 0.125\n");
                try w.writeAll("  if y == x or y < z then hits = hits + 1; c[i] = w4 + 1.0 else c[i] = w4 - 1.0 end\n");
                try w.writeAll("  acc = acc + c[i]\n");
                try w.writeAll("  if acc > 1000000.0 then break end\n");
                try w.writeAll("end\nprint(acc, hits, c[1])\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_f11_big_body_and_int_flt_cmp" };
            } else if (mode == 30) {
                // Freeze #12 Pass 1: dead tag-store elimination + float load_const + partial-return join
                try w.writeAll("local function maybe_f(flag, x)\n  if flag then return x * 1.25 + 0.5 end\nend\n");
                try w.writeAll("local s = 0.0\nlocal cnt = 0\n");
                try w.print("for i = 1, {d} do\n", .{n});
                try w.writeAll("  local v = maybe_f((i % 2) == 0, a[i])\n");
                try w.writeAll("  if v ~= nil then s = s + v; cnt = cnt + 1 end\n");
                try w.writeAll("  c[i] = a[i] * 0.75 + 1.5\n");
                try w.writeAll("end\nprint(s, cnt, c[1], maybe_f(false, 2.0))\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f12_dead_tag_and_load_const" };
            } else if (mode == 31) {
                // Freeze #12 Pass 2: 8 simultaneous hoisted dense arrays + hoisted_f64_consts + direct RIP SSE2
                try w.writeAll("local d, e, f, g, h = {}, {}, {}, {}, {}\n");
                try w.print("for i = 1, {d} do d[i] = a[i] * 0.5; e[i] = b[i] * 0.25; f[i] = i * 0.125; g[i] = i * 0.75; h[i] = 0.0 end\n", .{n});
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do\n", .{n});
                try w.writeAll("  local v = (a[i] + b[i]) * 0.125 + (c[i] + d[i]) * 0.125 + (e[i] - f[i]) * 0.125 + g[i] * 0.125\n");
                try w.writeAll("  h[i] = v; s = s + v\n");
                try w.writeAll("end\nprint(s, h[1], h[#h])\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f12_eight_arrays_const_pin" };
            } else if (mode == 32) {
                // Freeze #12 Pass 3: mutable captured-local & upvalue cell promotion + early-exit flush
                try w.writeAll("local acc = 0.0\nlocal cnt = 0\n");
                try w.writeAll("local function sweep(m)\n  for i = 1, m do acc = acc + a[i] * b[i]; cnt = cnt + 1 end\n  return acc\nend\n");
                try w.print("for i = 1, {d} do acc = acc + a[i]; cnt = cnt + 2 end\n", .{n});
                try w.print("local r1 = sweep({d})\n", .{n});
                try w.print("for i = 1, {d} do acc = acc + 0.5; if i == 7 then break end end\n", .{n});
                try w.writeAll("print(r1, acc, cnt)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f12_promoted_cells_upvals" };
            } else if (mode == 33) {
                // Freeze #12 Pass 4: 4-arg unboxed-float direct_reg_abi + direct_ret_float + cross-call in_place_rw
                const kdepth = rng.usizeRange(2, 5);
                try w.writeAll("local function rec4(x, y, z, k)\n  if k <= 0 then return x * 0.5 + y - z * 0.25 end\n  return rec4(x + 0.125, y * 0.99, z + 0.25, k - 1)\nend\n");
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do\n", .{n});
                try w.print("  local v = rec4(1.0 + i * 0.01, 2.0, 0.5, {d})\n", .{kdepth});
                try w.writeAll("  a[i] = a[i] + v; s = s + v\n");
                try w.writeAll("end\nprint(s, a[1], a[#a])\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f12_direct_abi_4arg_f64_ret" };
            } else if (mode == 34) {
                // Freeze #12 Pass 4+5: multi-block fast-loop inlined call refinement + 3-insn for backedge + INT64 boundaries
                try w.writeAll("local function bump(x, y, z, w)\n  if x > y then return x * 0.75 + z - w * 0.25 else return y * 0.5 + w + z * 0.125 end\nend\n");
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do local v = bump(a[i], b[i], s * 1e-4, 1.25); a[i] = v; s = s + v end\n", .{n});
                try w.writeAll("local c1 = 0\nfor i = math.maxinteger - 2, math.maxinteger, 1 do c1 = c1 + 1 end\n");
                try w.writeAll("local c2 = 0\nfor i = math.mininteger + 2, math.mininteger, -1 do c2 = c2 + 1 end\n");
                try w.writeAll("print(s, a[1], c1, c2)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F6_IEEE_FAULT, .witness = "aot_f12_fast_inline_multiblk_edge" };
            } else if (mode == 35) {
                // Freeze #13: nested inline call tag-spill soundness + caller XMM arg aliasing
                try w.writeAll("local function leaf(x, y, z)\n  if z > 0.0 then return x * 1.25 + y * 0.5 + z else return x * 0.75 - y * 0.25 - z end\nend\n");
                try w.writeAll("local function mid(x, y, z)\n  local u = leaf(x + 0.5, y - 0.25, z)\n  return u + leaf(u, x * 0.5, -z)\nend\n");
                try w.writeAll("local s = 0.0\n");
                try w.print("for i = 1, {d} do local v = mid(a[i], b[i], (i % 3) - 1.0); c[i] = v; s = s + v end\n", .{n});
                try w.writeAll("print(s, c[1], c[#c])\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f13_nested_inline_tag_spill" };
            } else if (mode == 36) {
                // Freeze #13: VecReduce allow_int_entry (0/3/N iter) + 6-term reduction + .load_nil if/else sub
                try w.writeAll("local d, e, f = {}, {}, {}\n");
                try w.print("for i = 1, {d} do d[i] = a[i] * 0.5; e[i] = b[i] + 0.25; f[i] = i * 0.125 end\n", .{n});
                try w.writeAll("local s0 = 0\nfor i = 1, 0 do s0 = s0 + a[i] end\n");
                try w.writeAll("local s3 = 0\nfor i = 1, 3 do s3 = s3 + a[i] end\n");
                try w.writeAll("local s6 = 0\n");
                try w.print("for i = 1, {d} do s6 = s6 + a[i] + b[i] + c[i] + d[i] + e[i] + f[i] end\n", .{n});
                try w.writeAll("local ssub = 0\n");
                try w.print("for i = 1, {d} do local t = nil; if a[i] > b[i] then t = d[i] else t = e[i] end; ssub = ssub - t end\n", .{n});
                try w.writeAll("print(s0, s3, s6, ssub)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f13_int_entry_f64_reduce_6term" };
            } else if (mode == 37) {
                // Freeze #13: VecArrSource (.upval, .record_field, .tbl_row via get_index & get_index2)
                try w.writeAll("local rec = { xs = a, ys = c, k = 0.75 }\n");
                try w.writeAll("local function run_uv(m)\n  local s = 0\n  for i = 1, m do s = s + a[i] * b[i] end\n  return s\nend\n");
                try w.writeAll("local function run_rec(r, m)\n  local s = 0\n  for i = 1, m do local v = r.xs[i] * r.k + 0.25; r.ys[i] = v; s = s + v end\n  return s\nend\n");
                try w.writeAll("local mat = { a, b, c }\nlocal sm = 0\n");
                try w.print("for r = 1, 3 do for j = 1, {d} do sm = sm + mat[r][j] * 0.5 end end\n", .{n});
                try w.print("print(run_uv({d}), run_rec(rec, {d}), sm, c[1])\n", .{ n, n });
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aot_f13_vec_upval_record_2d_row" };
            } else if (mode == 38) {
                // Freeze #13: AVX2 & scalar pow 0-ULP edge cases (+0.0, -0.0, subnormals, dynamic TAG_INT|TAG_FLOAT exp)
                try w.writeAll("local function sgn(v) if v ~= v then return 999 elseif v == 0.0 then return (1.0 / v) > 0.0 and 1 or -1 else return v end end\n");
                try w.writeAll("a[1] = 0.0; a[2] = -0.0; a[3] = 1e-315; a[4] = 2.0 ^ -512; a[5] = 1e308\n");
                try w.writeAll("local q1, q2, q3 = {}, {}, {}\n");
                try w.print("for i = 1, {d} do local x = a[i]; q1[i] = x ^ 2; q2[i] = x ^ 0.5; q3[i] = x ^ -1 end\n", .{n});
                try w.writeAll("local exps = { 0, -1, 2, 0.5, -0.5, 3, -2, 2.5 }\n");
                try w.writeAll("local acc = 0.0\nfor ei = 1, 8 do local e = exps[ei]; acc = acc + (2.25 ^ e) end\n");
                try w.writeAll("print(sgn(q1[1]), sgn(q1[2]), sgn(q2[1]), sgn(q2[2]), sgn(q3[1]), sgn(q3[2]), sgn(q1[4]), sgn(q3[5]), acc)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f13_pow_zero_subnorm_dyn" };
            } else if (mode == 39) {
                // Freeze #13: single_use_blk_temp Horner + unary float neg + int imm lea/imul
                try w.writeAll("local acc = 0.0\n");
                try w.print("for i = 1, {d} do local x = a[i] * 0.125; local y = (((0.25 * x - 0.5) * x + 0.75) * x - 1.0); acc = acc + (-y) end\n", .{n});
                try w.writeAll("local ia = 0\n");
                try w.print("for i = 1, {d} do ia = ia + (i + 3) + (i - 5) + (i * 9) + (i * -7) end\n", .{n});
                try w.writeAll("print(acc, ia, (1.0 / (-(0.0))) < 0.0 and -1 or 1)\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_f13_horner_unm_int_imm" };
            } else if (mode == 40) {
                // Freeze #14: HoistedBaseExpr `a[(i - 1) * cols + j]` + neg_iv `b[n - j + 1]` + OOB bailout
                const rows: usize = 4;
                const cols: usize = n / rows;
                const m = rows * cols;
                try w.print("local rows, cols, m = {d}, {d}, {d}\n", .{ rows, cols, m });
                try w.writeAll("local s = 0.0\nfor i = 1, rows do\n  for j = 1, cols do\n    local v = a[(i - 1) * cols + j] * 1.25 + b[m - j + 1] * 0.5\n    c[(i - 1) * cols + j] = v\n    s = s + v\n  end\nend\n");
                try w.writeAll("local nils = 0\nfor j = 1, 5 do if b[3 - j] == nil then nils = nils + 1 end end\nprint(s, c[1], c[m], nils)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f14_hoisted_base_expr_neg_iv" };
            } else if (mode == 41) {
                // Freeze #14: Preheader LICM + 10 hoisted dense tables + 0-trip loop
                try w.writeAll("local d, e, f, g, h, p, q = {}, {}, {}, {}, {}, {}, {}\n");
                try w.print("for i = 1, {d} do d[i] = i * 0.1; e[i] = i * 0.2; f[i] = i * 0.3; g[i] = i * 0.4; h[i] = i * 0.5; p[i] = i * 0.6; q[i] = i * 0.7 end\n", .{n});
                try w.print("local u, v, s = ({s}), ({s}), 0.0\n", .{ k1, k2 });
                try w.print("for i = 1, {d} do local inv = (u + v) * (-0.5); s = s + a[i] + b[i] + c[i] + d[i] + e[i] + f[i] + g[i] + h[i] + p[i] + q[i] + inv end\n", .{n});
                try w.writeAll("local z = 1.0\nfor i = 1, 0 do local inv0 = u * v + 1.0; z = z + a[i] + inv0 end\nprint(s, z)\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F4_TABLES, .witness = "aot_f14_preheader_licm_10_tables" };
            } else if (mode == 42) {
                // Freeze #14: 2/3/4-return pure-float leaf XMM + copy_src across .call + counted while with call
                try w.writeAll("local function f2(x, y, z) return x * 0.75 + y * 0.25, y * 0.75 - z * 0.25 end\n");
                try w.writeAll("local function f3(x, y) return x + y, x - y, x * y * 0.25 end\n");
                try w.writeAll("local function g1(v) return v * 1.25 + 0.5 end\n");
                try w.writeAll("local x, y = 1.0, 2.0\n");
                try w.print("for i = 1, {d} do x, y = f2(x, y, a[i] * 0.1) end\n", .{n});
                try w.writeAll("local s, wi = 0.0, 1\n");
                try w.print("while wi <= {d} do local u, v, w = f3(a[wi], b[wi]); s = s + g1(u) + v * 0.25 + w; wi = wi + 1 end\n", .{n});
                try w.writeAll("print(x, y, s)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f14_multiret_copy_fwd_call" };
            } else if (mode == 43) {
                // Freeze #14: Closed-record field-disjoint hoisting + mutated table field guard
                try w.writeAll("local st1 = { arr = a, sum = 0.0 }\n");
                try w.print("for i = 1, {d} do st1.sum = st1.sum + st1.arr[i] * 0.5 end\n", .{n});
                try w.writeAll("local st2 = { arr = a, sum = 0.0 }\n");
                try w.print("for i = 1, {d} do st2.sum = st2.sum + st2.arr[i]; if i == 5 then st2.arr = b end end\n", .{n});
                try w.writeAll("print(st1.sum, st2.sum)\n");
                return .{ .families = F1_ARITH | F4_TABLES, .witness = "aot_f14_rec_field_disjoint_hoist" };
            } else if (mode == 44) {
                // Freeze #14: Branchless hoisted .boxed9 + poly_arith direct RIP float ops + nil holes
                try w.writeAll("local function mk(m, kind)\n  local t = {}\n  if kind == 1 then for i = 1, m do t[i] = i * 0.25 end else for i = 1, m do t[i] = i end end\n  return t\nend\n");
                try w.print("local bf, bi = mk({d}, 1), mk({d}, 2)\nbf[3] = nil; bi[4] = nil\nlocal s = 0.0\n", .{ n, n });
                try w.print("for i = 1, {d} do local vf, vi = bf[i], bi[i]; if vf ~= nil then s = s + vf * 0.5 + (1.5 - vf) end; if vi ~= nil then s = s + vi / 4 + (vi + 0.25) end end\n", .{n});
                try w.writeAll("print(s)\n");
                return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_f14_boxed9_branchless_poly_flt" };
            } else if (mode == 45) {
                // Freeze #15: Recursive caller inlining non-recursive leaf + depth-4 inline chain
                try w.print("local function h1(x) return x * ({s}) + 0.25 end\n", .{k1});
                try w.writeAll("local function h2(x, y) return h1(x) + h1(y) * 0.5 end\n");
                try w.writeAll("local function h3(x, y) local u = h2(x, y); if u > 2.0 then return u * 0.5 else return u + 0.125 end end\n");
                try w.writeAll("local function h4(x, y) return h3(x, y) + h2(y, x) * 0.25 end\n");
                try w.writeAll("local function rsum(lo, hi)\n  if hi - lo <= 3 then\n    local s = 0.0\n    for i = lo, hi do s = s + h4(a[i], b[i]) end\n    return s\n  end\n  local mid = (lo + hi) // 2\n  return rsum(lo, mid) + rsum(mid + 1, hi)\nend\n");
                try w.print("print(rsum(1, {d}))\n", .{n});
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f15_rec_inlines_leaf_depth4" };
            } else if (mode == 46) {
                // Freeze #15: 6-param direct ABI + 2-float-return DirectRetKind + dual-entry adapter (direct + callback + short arity)
                try w.writeAll("local function mix6(p1, p2, p3, p4, p5, p6)\n  local t = p1 * 0.5 + p2 * 0.25 - p3 * 0.125\n  local u = (p4 + p5 - p6) * 0.25\n  if t > u then return t - u, t + u else return u - t, t * 0.5 + u end\nend\n");
                try w.writeAll("local function dual_fn(x, y, opt)\n  local k = opt or 0.5\n  if x > y then return x * k + y * 0.25 else return y * k - x * 0.25 end\nend\n");
                try w.writeAll("local cb = { dual_fn, function(x, y, opt) return x + y + (opt or 1.0) end }\n");
                try w.writeAll("local s1, s2 = 0.0, 0.0\n");
                try w.print("for i = 1, {d} do\n  local u, v = mix6(a[i], b[i], c[i], i, i + 1, 3)\n  s1 = s1 + u + dual_fn(a[i], b[i], 0.75) + dual_fn(a[i], b[i])\n  s2 = s2 + v + cb[(i & 1) + 1](a[i], b[i], 0.25)\nend\n", .{n});
                try w.writeAll("print(s1, s2)\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f15_direct6_2ret_dual_abi" };
            } else if (mode == 47) {
                // Freeze #15: Complete-coverage direct-ABI guarded_dispatch + has_calls loop xmm8..11 pinning
                try w.writeAll("local function op1(x, y)\n  local t = x * 0.75 + y * 0.25\n  for k = 1, 2 do t = t * 0.9 + 0.1 end\n  return t\nend\n");
                try w.writeAll("local function op2(x, y)\n  local t = x * 0.25 - y * 0.75\n  for k = 1, 2 do t = t * 0.85 - 0.05 end\n  return t\nend\n");
                try w.writeAll("local ops = { op1, op2 }\nlocal s1, s2, s3 = 0.0, 0.0, 0.0\n");
                try w.print("for rep = 1, 2 do\n  for i = 1, {d} do\n    local f = ops[(i & 1) + 1]\n    local v = f(a[i], b[i])\n    s1 = s1 + v; s2 = s2 + v * 0.5 + a[i]; s3 = s3 - v * 0.25 + b[i]\n  end\nend\n", .{n});
                try w.writeAll("print(s1, s2, s3)\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE | F4_TABLES | F5_CLOSURES, .witness = "aot_f15_guarded_dabi_xmm8_preserve" };
            } else if (mode == 48) {
                // Freeze #15: Small constant-bound single-loop inline + captured upval closure + non-inlined runtime-bound array loop
                try w.writeAll("local function dot_seg(x, y, lo, hi)\n  local s = 0.0\n  for i = lo, hi do s = s + x[i] * y[i] end\n  return s\nend\n");
                try w.print("local scale = ({s})\nlocal function mk_cl(bias)\n  return function(idx, ex)\n    local t = 0.0\n    for k = 1, 2 do t = t + a[idx] * scale + bias + ex end\n    return t\n  end\nend\n", .{sc});
                try w.writeAll("local cl = mk_cl(0.25)\nlocal s = 0.0\n");
                try w.print("for i = 1, {d} do s = s + cl(i, 0.125) end\n", .{n});
                try w.print("local d = dot_seg(a, b, 1, {d}) + dot_seg(a, c, 2, {d})\nprint(s, d)\n", .{ n, n - 1 });
                return .{ .families = F1_ARITH | F4_TABLES | F5_CLOSURES | F7_VECTOR_ALIAS, .witness = "aot_f15_single_loop_inline_closure" };
            } else if (mode == 49) {
                // Freeze #15: Transitive needs_all_res over zero-prefix open-tail calls + dead get_upval elimination
                try w.writeAll("local function leaf_pair(x, y) return x + y, x - y end\n");
                try w.writeAll("local function wrap1(x, y) return leaf_pair(x * 1.25, y * 0.75) end\n");
                try w.writeAll("local function wrap2(x, y) return wrap1(x + 0.5, y - 0.5) end\n");
                try w.writeAll("local function leaf_one(x) return x * 1.5 + 0.25 end\n");
                try w.writeAll("local function one_tail(x) return leaf_one(x + 1.0) end\n");
                try w.writeAll("local s1, s2, s3 = 0.0, 0.0, 0.0\n");
                try w.print("for i = 1, {d} do\n  local p, q = wrap2(a[i], b[i])\n  s1 = s1 + p; s2 = s2 + q; s3 = s3 + one_tail(c[i])\nend\n", .{n});
                try w.writeAll("print(s1, s2, s3)\n");
                return .{ .families = F1_ARITH | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f15_transitive_open_tail_dead_uv" };
            } else if (mode == 50) {
                // Freeze #16 M2(a): == / ~= between two computed ints (forcing RHS into rax) + swapped const cmp
                const bias = rng.range(1, 9);
                const off = rng.range(0, 2);
                try w.print("local s = 0\nfor i = 1, {d} do\n  local x = i * 3 + {d}\n  local y = i * 3 + {d}\n  if x == y then s = s + 100 end\n  if y == x then s = s + 200 end\n  if x ~= y then s = s + 1 end\n  if 10 < x then s = s + 2 end\nend\nprint(s)\n", .{ n, bias, bias + off });
                return .{ .families = F1_ARITH | F2_REGPRESSURE, .witness = "aot_f16_c1_int_eq_rax_rhs" };
            } else if (mode == 51) {
                // Freeze #16 M2(b): prefix+open return `return x, f(y)` followed by wider multi-returns
                const reps = rng.usizeRange(8, 32);
                try w.writeAll("local function leaf1(x) return x + 1 end\n");
                try w.writeAll("local function pref(x) return x, leaf1(x) end\n");
                try w.writeAll("local function wide(x) return x, x+1, x+2, x+3, x+4, x+5, x+6, x+7 end\n");
                try w.writeAll("local function pref_w(x) return x * 2, wide(x) end\n");
                try w.print("local s = 0\nfor i = 1, {d} do\n  local u, v = pref(i)\n  local w1,w2,w3,w4,w5,w6,w7,w8 = wide(i)\n  local p1,p2,p3,p4,p5,p6,p7,p8,p9 = pref_w(i)\n  s = s + u + v + w1 + w8 + p1 + p9\nend\nprint(s)\n", .{reps});
                return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f16_c2_prefix_open_ret_wide" };
            } else if (mode == 52) {
                // Freeze #16 M2(c): builtin open call as last arg followed by user multi-ret open call
                const v0 = rng.range(1, 20);
                try w.writeAll("local function f2(x) return x + 1, x + 1.5 end\n");
                try w.writeAll("local function g_b(x) return math.sqrt(x), f2(x) end\n");
                try w.writeAll("local function h_b(x) return math.max(1, f2(x)) end\n");
                try w.print("local x1, x2, x3 = g_b({d})\nprint(x1, x2, x3, h_b({d}))\n", .{ v0, v0 });
                return .{ .families = F1_ARITH | F6_IEEE_FAULT | F8_LIFETIME_MULTRET, .witness = "aot_f16_c3_builtin_then_user_open" };
            } else if (mode == 53) {
                // Freeze #16 M2(d): loop-invariant AVX2 sqrt/floor/ceil/^0.5 with high live register pressure (ymm8..15)
                const kv = rng.pick([]const u8, &.{ "1.75", "2.25", "3.5", "5.25" });
                const mv = rng.pick([]const u8, &.{ "2.6", "3.4", "4.8", "6.2" });
                try w.print("local k, m = {s}, {s}\n", .{ kv, mv });
                try w.print("for i = 1, {d} do\n  c[i] = math.sqrt(k) + math.floor(m) + math.ceil(k) + (k ^ 0.5) + a[i] * 0.25\nend\n", .{n});
                try w.print("local s = 0.0\nfor i = 1, {d} do s = s + c[i] end\nprint(s, c[1], c[{d}])\n", .{ n, n });
                return .{ .families = F2_REGPRESSURE | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f16_c4_vec_invariant_ymm_hi" };
            } else if (mode == 54) {
                // Freeze #16 M2(e): value-position comparisons (<, <=, >, >=) with live stack closures
                const base = rng.range(1, 10);
                try w.print("local function inc(x) return x + {d} end\n", .{base});
                try w.print("local r1 = inc(1) < {d}\nlocal r2 = inc(2) <= {d}\nlocal r3 = inc(3) > {d}\nlocal r4 = inc(1) >= {d}\n", .{ base + 2, base + 2, base + 2, base + 5 });
                try w.print("print(r1, r2, r3, r4, inc(1) < {d})\n", .{base + 1});
                return .{ .families = F1_ARITH | F5_CLOSURES, .witness = "aot_f16_h2_closure_compare_value" };
            } else if (mode == 55) {
                // Freeze #16 M2(f): 2D-row loop with hoisting & rollback
                const rows = rng.usizeRange(3, 6);
                const cols = rng.usizeRange(6, 12);
                try w.print("local G = {{}}\nfor r = 1, {d} do\n  G[r] = {{}}\n  for j = 1, {d} do G[r][j] = r * 10 + j end\nend\n", .{ rows, cols });
                try w.print("local s = 0\nfor r = 1, {d} do\n  for j = 1, {d} do\n    local v = G[r][j]\n    G[r][j] = v + 1\n    s = s + v\n  end\nend\nprint(s, G[{d}][{d}])\n", .{ rows, cols, rows, cols });
                return .{ .families = F4_TABLES | F7_VECTOR_ALIAS, .witness = "aot_f16_h3_2d_row_hoist_rollback" };
            } else if (mode == 56) {
                // Freeze #16 M2(g): math.max/math.min/nested math calls in loops, wrappers & noret tail
                try w.writeAll("local function fmax(x, y) return math.max(x, y) end\n");
                try w.writeAll("local function wrap_m(x) return fmax(x, x * 1.5) end\n");
                try w.writeAll("local function noret_m(x) fmax(x, 3.0) end\n");
                try w.print("local s = 0.0\nfor i = 1, {d} do\n  s = s + math.min(wrap_m(a[i]), math.abs(b[i] - 2.0) + 5.0)\n  noret_m(a[i])\nend\nprint(s)\n", .{n});
                return .{ .families = F5_CLOSURES | F6_IEEE_FAULT | F8_LIFETIME_MULTRET, .witness = "aot_f16_h1_open_math_inline_leaf" };
            } else if (mode == 57) {
                // Freeze #16 M2(h): signed NaN arithmetic parity (non-commutative NaN sign)
                const z0 = rng.range(1, 5);
                try w.print("local z = {d} - {d}\nlocal p = z / z\nlocal q = -p\nprint(p, q, p + q, q + p, p * q, q * p, p - q, q - p)\n", .{ z0, z0 });
                return .{ .families = F1_ARITH | F6_IEEE_FAULT, .witness = "aot_f16_m1_signed_nan_arith" };
            } else if (mode == 58) {
                // Freeze #16 M2(i): randomized call / inline_leaf / guarded_dispatch / open-tail / recursion combo
                const depth = rng.usizeRange(3, 12);
                const bias = rng.range(1, 7);
                const pick_open = rng.coin(1, 2);
                try w.print("local function leaf_a(x) return math.max(x, {d}) end\n", .{bias});
                try w.writeAll("local function leaf_b(x) return x + 2, x * 3 end\n");
                if (pick_open) {
                    try w.writeAll("local function wrap_o(x, sel)\n  local fn_t = (sel % 2 == 0) and leaf_a or leaf_b\n  return fn_t(x)\nend\n");
                } else {
                    try w.writeAll("local function wrap_o(x, sel)\n  if sel % 2 == 0 then return leaf_a(x) end\n  return leaf_b(x)\nend\n");
                }
                try w.writeAll("local function rec_m(d, acc)\n  if d <= 0 then return acc end\n  local r1, r2 = wrap_o(acc + d, d)\n  return rec_m(d - 1, r1 + (r2 or 0))\nend\n");
                try w.print("print(rec_m({d}, {d}))\n", .{ depth, bias });
                return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f16_random_call_inline_dispatch" };
            } else if (mode == 59) {
                // Freeze #16 C5: 3-phase split loop with carried variable read BEFORE reassignment from arr[i - k]
                // with start <= 0 or negative offset across float, int, and bool arrays.
                const kind = rng.usizeRange(0, 2);
                const start_i: i64 = if (rng.coin(1, 2)) 0 else 1;
                const off_k: i64 = if (start_i == 0) 0 else rng.range(1, 2);
                const end_i: i64 = @intCast(rng.usizeRange(6, 16));
                if (kind == 0) {
                    try w.print("local prev = 0.5\nlocal missing, s = 0, 0.0\nfor i = {d}, {d} do\n  if prev == nil then missing = missing + 1 else s = s + prev * (i + 1) end\n  prev = a[i - {d}]\nend\nprint(missing, s, prev)\n", .{ start_i, end_i, off_k });
                } else if (kind == 1) {
                    try w.writeAll("local ai = {}\nfor q = 1, 20 do ai[q] = q * 3 + 1 end\n");
                    try w.print("local prev = 1\nlocal missing, s = 0, 0\nfor i = {d}, {d} do\n  if prev == nil then missing = missing + 1 else s = s + prev * (i + 1) end\n  prev = ai[i - {d}]\nend\nprint(missing, s, prev)\n", .{ start_i, end_i, off_k });
                } else {
                    try w.writeAll("local ab = {}\nfor q = 1, 20 do ab[q] = (q % 2 == 0) end\n");
                    try w.print("local prev = false\nlocal missing, trues = 0, 0\nfor i = {d}, {d} do\n  if prev == nil then missing = missing + 1 elseif prev then trues = trues + 1 end\n  prev = ab[i - {d}]\nend\nprint(missing, trues, prev)\n", .{ start_i, end_i, off_k });
                }
                return .{ .families = F4_TABLES | F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f16_c5_split_carried_nil" };
            } else if (mode == 60) {
                // Freeze #16 H5: recursive helper + loop calling it + wrapper calling the loop-containing function
                // (exercises upgradeHasCallsXmm8To11Pins transitive caller preserves_xmm8_to_11 propagation).
                const dep = rng.usizeRange(2, 5);
                const cnt = rng.usizeRange(4, 12);
                const h5_sc = rng.pick([]const u8, &.{ "0.5", "1.25", "1.5", "2.25" });
                try w.writeAll("local function rec_w(x, d)\n  if d <= 0 then return x * 0.5 end\n  return rec_w(x, d - 1) + 1.0\nend\n");
                try w.print("local function loop_t(scale, count)\n  local sum = 0.0\n  for i = 1, count do sum = sum + rec_w(i, {d}) * scale end\n  return sum\nend\n", .{dep});
                try w.print("local function wrap_r(k)\n  if k > 100 then return 0.0 end\n  return loop_t({s}, k) + loop_t(0.5, k + 1)\nend\n", .{h5_sc});
                try w.writeAll("local function outer_r(k) return wrap_r(k) + wrap_r(k + 1) end\n");
                try w.print("print(outer_r({d}), wrap_r({d}))\n", .{ cnt, cnt + 2 });
                return .{ .families = F2_REGPRESSURE | F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_f16_h5_recursive_loop_wrapper" };
            } else if (mode == 61) {
                // Freeze #16 C6: step != 1 and step == 1 integer lanes loops with _kr opcodes
                // (k + x, k - x, k * x) and varied register/constant padding so ins.b != ins.c.
                const op_kind = rng.usizeRange(0, 5);
                const step_v: i64 = rng.pick(i64, &.{ 2, 3, 4, -2, -3, 1 });
                const lk1 = rng.range(10, 500);
                const lk2 = rng.range(-50, 90);
                const wv = rng.range(-30, 40);
                const pad_c = rng.usizeRange(2, 6);
                try w.print("local w = {d}\nlocal pad = 0\n", .{wv});
                for (0..pad_c) |pi| {
                    try w.print("local p{d} = w + {d}\npad = pad + p{d} * {d}\n", .{ pi, @as(i64, @intCast(pi + 1)) * 13, pi, @as(i64, @intCast(pi + 3)) });
                }
                try w.writeAll("local s = 0\n");
                const lo: i64 = if (step_v > 0) 1 else 100;
                const hi: i64 = if (step_v > 0) 100 else 1;
                if (op_kind == 0) {
                    try w.print("for i = {d}, {d}, {d} do s = s + ({d} - w) end\n", .{ lo, hi, step_v, lk1 });
                } else if (op_kind == 1) {
                    try w.print("for i = {d}, {d}, {d} do s = s + ({d} + w) end\n", .{ lo, hi, step_v, lk1 });
                } else if (op_kind == 2) {
                    try w.print("for i = {d}, {d}, {d} do s = s + ({d} * w) end\n", .{ lo, hi, step_v, lk2 });
                } else if (op_kind == 3) {
                    try w.print("for i = {d}, {d}, {d} do s = s + ({d} - i) end\n", .{ lo, hi, step_v, lk1 });
                } else if (op_kind == 4) {
                    try w.print("for i = {d}, {d}, {d} do s = s + ({d} * i) + ({d} - w) end\n", .{ lo, hi, step_v, lk2, lk1 });
                } else {
                    try w.print("for i = {d}, {d}, {d} do s = ({d} + s) + ({d} - w) end\n", .{ lo, hi, step_v, lk2, lk1 });
                }
                try w.writeAll("print(s, pad, w)\n");
                return .{ .families = F1_ARITH | F2_REGPRESSURE, .witness = "aot_f16_c6_lanes_kr_step" };
            } else if (mode == 62) {
                // Freeze #16 L3: vectorized f64 subtraction reduction with NaN sign parity (-nan and +nan).
                const sub_kind = rng.usizeRange(0, 2);
                const end_n = rng.usizeRange(12, 28);
                try w.print("local b = {{}}\nfor i = 1, {d} do b[i] = i * 0.37 - 1.5 end\nlocal sf = 0.0\n", .{end_n});
                if (sub_kind == 0) {
                    try w.print("for i = 1, {d} do sf = sf - math.sqrt(b[i]) end\n", .{end_n});
                } else if (sub_kind == 1) {
                    try w.print("local pn = -math.sqrt(-1.25)\nfor i = 1, {d} do sf = sf - pn end\n", .{end_n});
                } else {
                    try w.print("for i = 1, {d} do sf = sf + b[i] - math.sqrt(b[i]) end\n", .{end_n});
                }
                try w.writeAll("print(sf)\n");
                return .{ .families = F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_f16_l3_vec_f64_sub_nan" };
            }
            return .{ .families = F6_IEEE_FAULT | F7_VECTOR_ALIAS, .witness = "aot_vec_stencil_alias" };
        },
        2 => {
            // >256 virtual registers in a single function (tests dynamic register arrays, no [256] cap!)
            const n_regs: usize = rng.usizeRange(260, 276);
            const k = rng.range(-5000, 5000);
            const step = rng.range(1, 5);
            try w.writeAll("-- witness: aot_gt256_registers\n");
            try w.writeAll("local function big_frame(seed)\n");
            for (0..n_regs) |i| {
                try w.print("  local r{d} = seed + {d}\n", .{ i, @as(i64, @intCast(i)) * step });
            }
            try w.print("  return r0 + r127 + r255 + r256 + r{d}\nend\n", .{n_regs - 1});
            try w.print("print(big_frame({d}))\n", .{k});
            return .{ .families = F2_REGPRESSURE, .witness = "aot_gt256_registers" };
        },
        3 => {
            // Guarded closure dispatch table + bounded recursion
            const depth = rng.usizeRange(4, 28);
            const init_v = rng.range(-200, 200);
            const c1 = rng.range(1, 19);
            const c2 = rng.range(1, 9);
            const c3 = rng.range(1, 31);
            try w.writeAll("-- witness: aot_guarded_dispatch_rec\n");
            try w.writeAll("local ops = {\n");
            try w.print("  function(x) return x + {d} end,\n", .{c1});
            try w.print("  function(x) return x * 2 - {d} end,\n", .{c2});
            try w.print("  function(x) return x ~ {d} end,\n", .{c3});
            try w.writeAll("}\n");
            try w.writeAll("local function walk(d, v)\n  if d == 0 then return v end\n  local f = ops[(d % 3) + 1]\n  return walk(d - 1, f(v)) + 1\nend\n");
            try w.print("print(walk({d}, {d}))\n", .{ depth, init_v });
            return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET, .witness = "aot_guarded_dispatch_rec" };
        },
        4 => {
            // C4: Standard library parity: `math.*`, `#s` and string comparison; `table.*` and `string.*` under JIT only
            const a = rng.range(-1000, 1000);
            const b = rng.range(-1000, 1000);
            const p = rng.usizeRange(1, 4);
            const q = rng.usizeRange(p, 7);
            try w.writeAll("-- witness: aot_c4_stdlib_parity\n");
            try w.writeAll("local t = {}\n");
            if (profile == .aot) {
                try w.print("t[#t + 1] = {d}\nt[#t + 1] = {d}\nt[#t + 1] = {d}\n", .{ a, b, a + b });
                try w.writeAll("local popv = t[#t]\nt[#t] = nil\n");
                const text = "abcdefg"[p - 1 .. q];
                try w.print("local s = \"{s}\"\nprint(math.abs({d}), math.min({d}, {d}), math.max({d}, {d}), s, #s, s < \"b\", s == \"c\", popv, #t)\n", .{ text, a, a, b, a, b });
                return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_c4_stdlib_parity" };
            }
            try w.print("table.insert(t, {d})\ntable.insert(t, {d})\ntable.insert(t, {d})\n", .{ a, b, a + b });
            try w.writeAll("local popv = table.remove(t)\n");
            try w.print("local s = \"abcdefg\"\nprint(math.abs({d}), math.min({d}, {d}), math.max({d}, {d}), string.sub(s, {d}, {d}), string.len(s), popv, #t)\n", .{ a, a, b, a, b, p, q });
            return .{ .families = F1_ARITH | F4_TABLES | F6_IEEE_FAULT, .witness = "aot_c4_stdlib_parity" };
        },
        else => {
            // Exact multi-frame traceback on attempt-to-call-nil OR C5 restored `usizeRange(100, 1000)` recursion
            // (matches tier-0 exact `stack overflow` at depth >= 200 and exact return value at depth < 200!).
            if (rng.coin(1, 2)) {
                const tag = rng.range(1, 99999);
                const fkind = rng.usizeRange(0, 4);
                if (fkind == 0) {
                    try w.writeAll("-- witness: aot_fault_call_nil_traceback\n");
                    try w.writeAll("local function c(f) return f(1) end\n");
                    try w.writeAll("local function b(f) return c(f) end\n");
                    try w.writeAll("local function a() return b(nil) end\n");
                    try w.print("print(\"pre_call_nil\", {d})\na()\n", .{tag});
                    return .{ .families = F5_CLOSURES | F9_TRACEBACK, .witness = "aot_fault_call_nil_traceback" };
                } else if (fkind == 1) {
                    try w.writeAll("-- witness: aot_f7_nested_div0_traceback\n");
                    try w.writeAll("local function leaf_d(x, d) return x // d end\n");
                    try w.writeAll("local function mid_d(x, d) return leaf_d(x, d) + 1 end\n");
                    try w.writeAll("local function top_d(d) return mid_d(100, d) end\n");
                    try w.print("print(\"pre_div0\", {d})\nprint(top_d(0))\n", .{tag});
                    return .{ .families = F1_ARITH | F5_CLOSURES | F9_TRACEBACK, .witness = "aot_f7_nested_div0_traceback" };
                } else if (fkind == 2) {
                    try w.writeAll("-- witness: aot_f7_nested_mod0_traceback\n");
                    try w.writeAll("local function leaf_m(x, d) return x % d end\n");
                    try w.writeAll("local function mid_m(x, d) return leaf_m(x, d) + 1 end\n");
                    try w.writeAll("local function top_m(d) return mid_m(100, d) end\n");
                    try w.print("print(\"pre_mod0\", {d})\nprint(top_m(0))\n", .{tag});
                    return .{ .families = F1_ARITH | F5_CLOSURES | F9_TRACEBACK, .witness = "aot_f7_nested_mod0_traceback" };
                } else if (fkind == 3) {
                    try w.writeAll("-- witness: aot_f7_nested_loop_call_nil_traceback\n");
                    try w.writeAll("local function leaf_c(f, x) return f(x) end\n");
                    try w.writeAll("local function mid_c(f, n) local s = 0; for i = 1, n do s = s + leaf_c(f, i) end; return s end\n");
                    try w.print("print(\"pre_loop_call_nil\", {d})\nprint(mid_c(nil, 4))\n", .{tag});
                    return .{ .families = F5_CLOSURES | F9_TRACEBACK, .witness = "aot_f7_nested_loop_call_nil_traceback" };
                } else {
                    try w.writeAll("-- witness: aot_f9_guarded_math_nil_traceback\n");
                    try w.writeAll("local a = {}\nfor i = 1, 8 do a[i] = i * 1.5 end\n");
                    try w.writeAll("local function gmath(i) return math.sqrt(a[i]) + math.min(a[i], 1.0) end\n");
                    try w.print("print(\"pre_gmath_nil\", {d})\nprint(gmath(12))\n", .{tag});
                    return .{ .families = F4_TABLES | F5_CLOSURES | F6_IEEE_FAULT | F9_TRACEBACK, .witness = "aot_f9_guarded_math_nil_traceback" };
                }
            } else {
                const steps = rng.usizeRange(100, 1000);
                try w.writeAll("-- witness: aot_tail_recursion\n");
                try w.writeAll("local function tsum(n, acc)\n  if n == 0 then return acc end\n  return tsum(n - 1, acc + n)\nend\n");
                try w.print("print(tsum({d}, {d}))\n", .{ steps, rng.range(0, 500) });
                return .{ .families = F5_CLOSURES | F8_LIFETIME_MULTRET | F9_TRACEBACK, .witness = "aot_tail_recursion" };
            }
        },
    }
}

pub fn generate(gpa: std.mem.Allocator, shape: Shape, seed: u64, profile: Profile) !Generated {
    var out = std.Io.Writer.Allocating.init(gpa);
    errdefer out.deinit();
    var rng = Rng.init(shape, seed, profile);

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

test "AOT profile omits every untrialed construct across 900 seeds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var covered_families: u16 = 0;
    for (all_shapes) |sh| {
        for (0..100) |s| {
            const g = try generate(gpa, sh, s, .aot);
            covered_families |= g.families;
            for ([_][]const u8{
                "pcall",  "coroutine", "string.", "io.write", "pairs(", "..",     "tostring",
                "table.", "rawget",    "rawset",  "rawequal", "rawlen", "select", "assert",
                "G_KEEP",
            }) |construct| try std.testing.expect(std.mem.indexOf(u8, g.source, construct) == null);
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
