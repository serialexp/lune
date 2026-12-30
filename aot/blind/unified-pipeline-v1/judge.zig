const std = @import("std");
const builtin = @import("builtin");
const C = @import("cases.zig");
const support = @import("ring_common");
pub const debug = @import("jit_unwind").debug;

extern "m" fn pow(f64, f64) f64;

extern fn up_record_store(?*const C.UpRecordIn, ?*C.UpRecordOut) callconv(.c) u32;
extern fn up_table_sparse(?*const C.UpTableIn) callconv(.c) u32;
extern fn up_array_stencil(?*const C.UpArrayIn, ?*C.UpArrayOut) callconv(.c) u32;
extern fn up_numeric_edges(?*const C.UpNumericIn, ?*C.UpNumericOut) callconv(.c) u32;
extern fn up_composed_session(?*const C.UpComposedIn, ?*C.UpComposedOut) callconv(.c) u32;

inline fn mix64(h: u64, x: u64) u64 {
    return (h ^ x) *% 0x9e3779b185ebca87 +% 0x517cc1b727220a95;
}

inline fn strictMul(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a * b;
}
inline fn strictAdd(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a + b;
}
inline fn strictSub(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a - b;
}
inline fn canonBits(x: f64) u64 {
    return if (std.math.isNan(x)) 0x7ff8000000000000 else @bitCast(x);
}

const RecObj = struct {
    mask: u16 = 0,
    ival: [8]i64 = @splat(0),
    fval: [8]f64 = @splat(0.0),
};

const Cell = struct {
    ci: i64 = 0,
    cf: f64 = 0.0,
};

fn recOracle(allocator: std.mem.Allocator, in: C.UpRecordIn, out: *C.UpRecordOut) !C.Status {
    @setFloatMode(.strict);
    const work: u64 = @as(u64, in.rounds) * @as(u64, in.count);
    if (in.count > 262144 or in.max_recs == 0 or in.max_recs > 65536 or
        in.cells == 0 or in.cells > 64 or in.rounds == 0 or in.rounds > 16 or
        work > 524288 or (in.count > 0 and in.ops == null)) return .bad_args;
    out.* = .{};
    const ops = if (in.count == 0) &[_]C.UpRecOp{} else in.ops.?[0..in.count];
    const store = try allocator.alloc(RecObj, in.max_recs);
    defer allocator.free(store);
    var cells: [64]Cell = undefined;
    var live: u32 = 0;

    for (0..in.rounds) |_| {
        live = 0;
        for (cells[0..in.cells]) |*c| c.* = .{};
        for (ops, 0..) |op, idx| {
            switch (op.kind) {
                0 => {
                    if (live >= in.max_recs or op.field > 0xFFFF) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_args;
                    }
                    var obj: RecObj = .{ .mask = @intCast(op.field) };
                    for (0..8) |k| {
                        if (((op.field >> @intCast(k)) & 1) != 0) {
                            obj.ival[k] = @bitCast(@as(u64, @bitCast(op.ival)) +% @as(u64, k) *% 17);
                        }
                    }
                    for (0..8) |k| {
                        if (((op.field >> @intCast(k + 8)) & 1) != 0) {
                            obj.fval[k] = strictAdd(op.fval, strictMul(@as(f64, @floatFromInt(k)), 0.25));
                        }
                    }
                    store[live] = obj;
                    live += 1;
                },
                1 => {
                    if (op.id >= live or op.field > 7) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_args;
                    }
                    store[op.id].ival[op.field] = op.ival;
                    store[op.id].mask |= @as(u16, 1) << @intCast(op.field);
                },
                2 => {
                    if (op.id >= live or op.field < 8 or op.field > 15) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_args;
                    }
                    store[op.id].fval[op.field - 8] = op.fval;
                    store[op.id].mask |= @as(u16, 1) << @intCast(op.field);
                },
                3 => {
                    if (op.id >= live or op.field > 15) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_args;
                    }
                    store[op.id].mask &= ~(@as(u16, 1) << @intCast(op.field));
                },
                4 => {
                    const aux_rec = op.aux & 0xFFFF;
                    const cidx = (op.aux >> 16) & 63;
                    if (op.id >= live or aux_rec >= live or cidx >= in.cells or (op.aux >> 22) != 0) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_args;
                    }
                    if (op.field >= 4) {
                        out.live_recs = live;
                        out.completed = @intCast(idx);
                        return .bad_handler;
                    }
                    if (op.id == aux_rec) out.alias_hits += 1;
                    const rec = &store[op.id];
                    const aux_r = &store[aux_rec];
                    const cell = &cells[cidx];
                    switch (op.field) {
                        0 => {
                            const f0: i64 = if ((rec.mask & (1 << 0)) != 0) rec.ival[0] else blk: {
                                out.absent_count += 1;
                                break :blk 0;
                            };
                            const f7: i64 = if ((rec.mask & (1 << 7)) != 0) rec.ival[7] else blk: {
                                out.absent_count += 1;
                                break :blk 0;
                            };
                            cell.ci = @bitCast(@as(u64, @bitCast(cell.ci)) +% @as(u64, @bitCast(f0)) +% @as(u64, @bitCast(f7)));
                            aux_r.ival[1] = cell.ci;
                            aux_r.mask |= (1 << 1);
                        },
                        1 => {
                            const f8: f64 = if ((rec.mask & (1 << 8)) != 0) rec.fval[0] else blk: {
                                out.absent_count += 1;
                                break :blk 0.0;
                            };
                            const f15: f64 = if ((rec.mask & (1 << 15)) != 0) rec.fval[7] else blk: {
                                out.absent_count += 1;
                                break :blk 0.0;
                            };
                            const t = strictAdd(strictMul(f8, 1.25), f15);
                            cell.cf = strictAdd(cell.cf, t);
                            aux_r.fval[1] = cell.cf;
                            aux_r.mask |= (1 << 9);
                        },
                        2 => {
                            const a: i64 = if ((rec.mask & (1 << 3)) != 0) rec.ival[3] else blk: {
                                out.absent_count += 1;
                                break :blk 0;
                            };
                            const b: i64 = if ((aux_r.mask & (1 << 1)) != 0) aux_r.ival[1] else blk: {
                                out.absent_count += 1;
                                break :blk 0;
                            };
                            const v: i64 = @bitCast(@as(u64, @bitCast(a)) *% 3 +% @as(u64, @bitCast(b)) +% @as(u64, @bitCast(cell.ci)));
                            cell.ci = @bitCast(@as(u64, @bitCast(cell.ci)) ^ @as(u64, @bitCast(v)));
                            rec.ival[4] = v;
                            rec.mask |= (1 << 4);
                        },
                        3 => {
                            for (0..16) |k| {
                                if (((rec.mask >> @intCast(k)) & 1) != 0) {
                                    const b: u64 = if (k < 8) @bitCast(rec.ival[k]) else @bitCast(rec.fval[k - 8]);
                                    out.present_hash = mix64(out.present_hash, b ^ (@as(u64, k) << 56));
                                } else {
                                    out.absent_count += 1;
                                    out.present_hash = mix64(out.present_hash, 0xA5A50000 | @as(u64, k));
                                }
                            }
                            out.cell_digest = mix64(out.cell_digest, @bitCast(cell.ci));
                            out.cell_digest = mix64(out.cell_digest, @bitCast(cell.cf));
                        },
                        else => unreachable,
                    }
                },
                else => {
                    out.live_recs = live;
                    out.completed = @intCast(idx);
                    return .bad_args;
                },
            }
        }
        out.cell_digest = mix64(out.cell_digest, live);
        for (cells[0..in.cells]) |c| {
            out.cell_digest = mix64(out.cell_digest, @bitCast(c.ci));
            out.cell_digest = mix64(out.cell_digest, @bitCast(c.cf));
        }
    }
    out.live_recs = live;
    out.completed = in.count;
    return .ok;
}

fn validVal(v: C.UpVal) bool {
    return switch (v.tag) {
        .nil => v.bits == 0,
        .boolean => v.bits <= 1,
        .i64, .f64, .str => true,
        else => false,
    };
}

fn normalizeKey(v: C.UpVal) C.UpVal {
    if (v.tag != .f64) return v;
    const x: f64 = @bitCast(v.bits);
    if (std.math.isNan(x)) return .{ .bits = 0x7ff8000000000000, .tag = .f64 };
    if (x >= -0x1p63 and x < 0x1p63 and @trunc(x) == x) return C.UpVal.int(@intFromFloat(x));
    return v;
}

const Map = std.AutoHashMap(C.UpVal, C.UpVal);

fn mapBorder(map: *const Map) i64 {
    var counts: [64]u64 = @splat(0);
    var it = map.keyIterator();
    while (it.next()) |kp| {
        if (kp.tag == .i64) {
            const k: i64 = @bitCast(kp.bits);
            if (k >= 1) {
                const uk: u64 = @intCast(k);
                const bit: usize = 64 - @clz(uk); // smallest m with 2^m > uk
                if (bit < 64) counts[bit] += 1;
            }
        }
    }
    var cum: u64 = 0;
    var best_p: u64 = 0;
    for (1..63) |m| {
        cum += counts[m];
        if (m >= 3) {
            const p: u64 = @as(u64, 1) << @intCast(m);
            if (cum > (p >> 1)) best_p = p;
        }
    }
    if (best_p > 0) {
        const hi_init: i64 = @intCast(best_p - 1);
        if (!map.contains(C.UpVal.int(hi_init))) {
            var lo: i64 = 0;
            var hi: i64 = hi_init;
            while (hi - lo > 1) {
                const mid = lo + @divTrunc(hi - lo, 2);
                if (!map.contains(C.UpVal.int(mid))) hi = mid else lo = mid;
            }
            return lo;
        }
    }
    var i: i64 = if (best_p > 0) @intCast(best_p - 1) else 0;
    var j: i64 = i + 1;
    while (map.contains(C.UpVal.int(j))) {
        i = j;
        if (j > @divTrunc(std.math.maxInt(i64), 2)) {
            var k: i64 = i + 1;
            while (map.contains(C.UpVal.int(k))) : (k += 1) {}
            return k - 1;
        }
        j *= 2;
    }
    while (j - i > 1) {
        const mid = i + @divTrunc(j - i, 2);
        if (!map.contains(C.UpVal.int(mid))) j = mid else i = mid;
    }
    return i;
}

fn tblOracle(allocator: std.mem.Allocator, ops: []const C.UpTblOp, obs: []C.UpTblObs, tables: u32) !C.Status {
    if (tables == 0 or tables > 16 or ops.len > 262144) return .bad_args;
    var maps: [16]Map = undefined;
    for (maps[0..tables]) |*m| m.* = Map.init(allocator);
    defer for (maps[0..tables]) |*m| m.deinit();

    for (ops, obs) |op, *out| {
        if (op.target >= tables or op.action > 2) return .bad_args;
        if (op.action <= 1 and !validVal(op.key)) return .bad_args;
        if (op.action == 1 and !validVal(op.value)) return .bad_args;
        out.* = .{};
        if (op.action == 2) {
            out.value = C.UpVal.int(mapBorder(&maps[op.target]));
            out.status = 0;
            continue;
        }
        const key = normalizeKey(op.key);
        const bad: C.Status = if (key.tag == .nil) .key_nil else if (key.tag == .f64 and key.bits == 0x7ff8000000000000) .key_nan else .ok;
        if (bad != .ok) {
            if (op.action == 1) out.status = @intFromEnum(bad);
        } else if (op.action == 0) {
            out.value = maps[op.target].get(key) orelse .{};
        } else if (op.value.tag == .nil) {
            _ = maps[op.target].remove(key);
        } else {
            try maps[op.target].put(key, op.value);
        }
    }
    return .ok;
}

fn arrOracle(in: C.UpArrayIn, out: *C.UpArrayOut) C.Status {
    @setFloatMode(.strict);
    const work: u64 = @as(u64, in.passes) * @as(u64, in.n);
    if (in.pad != 0 or in.n > 262144 or in.passes == 0 or in.passes > 32 or
        work > 2097152 or in.mode > 2) return .bad_args;
    if (in.n > 0 and (in.src == null or in.aux == null or in.dst == null)) return .bad_args;
    const n: usize = in.n;
    const src = in.src;
    const aux = in.aux;
    const dst = in.dst;
    var ordered: f64 = 0.0;
    switch (in.mode) {
        0 => {
            for (0..in.passes) |_| {
                for (0..n) |i| {
                    const t1 = strictMul(src.?[i], in.alpha);
                    const t2 = strictAdd(t1, aux.?[i]);
                    const t3 = strictMul(t2, in.beta);
                    const v = strictAdd(t3, in.gamma);
                    const v1 = if (v < in.lo) in.lo else v;
                    const v2 = if (in.hi < v1) in.hi else v1;
                    dst.?[i] = v2;
                }
            }
        },
        1 => {
            var acc: f64 = in.init_acc;
            for (0..in.passes) |_| {
                for (0..n) |i| {
                    const t1 = strictMul(src.?[i], in.alpha);
                    const t2 = strictAdd(t1, aux.?[i]);
                    const t3 = strictMul(t2, in.beta);
                    acc = strictAdd(acc, t3);
                    dst.?[i] = acc;
                }
            }
            ordered = acc;
        },
        2 => {
            for (0..in.passes) |_| {
                var i: usize = n;
                while (i > 0) {
                    i -= 1;
                    const t1 = strictMul(src.?[i], in.alpha);
                    const t2 = strictSub(t1, aux.?[i]);
                    const v = if (t2 < 0.0) -t2 else t2;
                    dst.?[i] = v;
                }
            }
        },
        else => unreachable,
    }
    var bsum: u64 = 0;
    var bxor: u64 = 0;
    for (0..n) |i| {
        const u: u64 = @bitCast(dst.?[i]);
        bsum +%= u;
        bxor ^= u ^ (@as(u64, i + 1) *% 0x9e3779b185ebca87);
    }
    out.* = .{ .ordered_acc = ordered, .bit_sum = bsum, .bit_xor = bxor, .count = work };
    return .ok;
}

fn sar64(a: i64, b: i64) i64 {
    if (b >= 63) return if (a < 0) -1 else 0;
    if (b >= 0) return a >> @intCast(b);
    if (b <= -64) return 0;
    return @bitCast(@as(u64, @bitCast(a)) << @intCast(-b));
}

fn isExactI64Float(v: f64) bool {
    return std.math.isFinite(v) and v >= -0x1p63 and v < 0x1p63 and @trunc(v) == v;
}

fn forTrips(a: i64, x: f64, b: i64) u64 {
    if (std.math.isNan(x)) return 0;
    if (b > 0) {
        if (x < -0x1p63) return 0;
        const lim: i64 = if (x >= 0x1p63) std.math.maxInt(i64) else @intFromFloat(@floor(x));
        if (a > lim) return 0;
        const diff: u64 = @as(u64, @bitCast(lim)) -% @as(u64, @bitCast(a));
        return diff / @as(u64, @intCast(b)) + 1;
    } else {
        if (x >= 0x1p63) return 0;
        const lim: i64 = if (x < -0x1p63) std.math.minInt(i64) else @intFromFloat(@ceil(x));
        if (a < lim) return 0;
        const diff: u64 = @as(u64, @bitCast(a)) -% @as(u64, @bitCast(lim));
        const step: u64 = 0 -% @as(u64, @bitCast(b));
        return diff / step + 1;
    }
}

fn numOracle(in: C.UpNumericIn, out: *C.UpNumericOut) C.Status {
    @setFloatMode(.strict);
    if (in.n > 65536 or in.mode > 2) return .bad_args;
    if (in.n > 0) {
        if (in.mode <= 1) {
            if (in.xs == null or in.ys == null or in.dst_f == null) return .bad_args;
        } else {
            if (in.xs == null or in.ia == null or in.ib == null or in.dst_f == null or in.dst_i == null) return .bad_args;
        }
    }
    out.* = .{};
    const n: usize = in.n;
    if (in.mode <= 1) {
        for (0..n) |i| {
            const x = in.xs.?[i];
            const y = in.ys.?[i];
            const r = if (in.mode == 0) std.math.pow(f64, x, y) else pow(x, y);
            const cb = canonBits(r);
            in.dst_f.?[i] = @bitCast(cb);
            if (in.mode == 0) {
                out.hash_f = mix64(out.hash_f, cb);
            } else {
                const masked: u64 = if (std.math.isNan(r)) 0x7ff8000000000000 else ((cb +% 0x800) & ~@as(u64, 0xFFF));
                out.hash_f = mix64(out.hash_f, masked);
            }
            if (isExactI64Float(r)) out.exact_int_count += 1;
        }
        out.completed = in.n;
        return .ok;
    }
    for (0..n) |i| {
        const a = in.ia.?[i];
        const b = in.ib.?[i];
        const x = in.xs.?[i];
        if (b == 0) {
            out.completed = @intCast(i);
            return .div_zero;
        }
        const sh = sar64(a, b);
        const fl = @floor(x);
        const ce = @ceil(x);
        const sum_f = strictAdd(fl, ce);
        in.dst_f.?[i] = sum_f;
        const fl_ok = isExactI64Float(fl);
        const ce_ok = isExactI64Float(ce);
        if (fl_ok) out.exact_int_count += 1;
        if (ce_ok) out.exact_int_count += 1;
        const fi: i64 = if (fl_ok) @intFromFloat(fl) else 0;
        const ci: i64 = if (ce_ok) @intFromFloat(ce) else 0;
        const tag: u64 = (if (fl_ok) @as(u64, 1) else 0) | (if (ce_ok) @as(u64, 2) else 0);
        const trips = forTrips(a, x, b);
        const res_u: u64 = (@as(u64, @bitCast(sh)) ^ (@as(u64, @bitCast(fi)) *% 3) ^ (@as(u64, @bitCast(ci)) *% 5) ^ trips) +% tag;
        const res: i64 = @bitCast(res_u);
        in.dst_i.?[i] = res;
        out.hash_i = mix64(out.hash_i, res_u);
        out.hash_f = mix64(out.hash_f, canonBits(sum_f));
    }
    out.completed = in.n;
    return .ok;
}

fn recFold(depth: u32, s: u64) u64 {
    if (depth == 0) return s ^ 0x517cc1b727220a95;
    return mix64(recFold(depth - 1, s *% 6364136223846793005 +% 1442695040888963407), depth);
}

fn composedOracle(allocator: std.mem.Allocator, in: C.UpComposedIn, out: *C.UpComposedOut) !C.Status {
    @setFloatMode(.strict);
    if (in.rounds > 256 or in.n > 4096 or @as(u64, in.rounds) * @as(u64, in.n) > 262144 or
        in.depth_limit > 256 or in.req_depth > 512 or in.fault > 3) return .bad_args;
    out.* = .{};
    if (in.req_depth > in.depth_limit) return .depth_limit;

    const store = try allocator.alloc(RecObj, @max(in.n, 1));
    defer allocator.free(store);
    const buf = try allocator.alloc(f64, @max(in.n, 1));
    defer allocator.free(buf);
    var map = Map.init(allocator);
    defer map.deinit();

    for (1..@as(u64, in.rounds) + 1) |r| {
        // 1. Object store step
        var cells: [4]Cell = @splat(.{});
        var ph: u64 = 0;
        var absent: u64 = 0;
        var aliases: u64 = 0;
        var cd: u64 = 0;
        const seed64: u64 = in.seed;
        for (0..in.n) |j| {
            const mask: u16 = @intCast((seed64 +% r *% 31 +% j *% 13) & 0xFFFF);
            const ival: i64 = @bitCast(seed64 +% r *% 17 +% j *% 5);
            const fval: f64 = @as(f64, @floatFromInt(@as(i32, @intCast((seed64 +% r *% 11 +% j *% 3) & 255)) - 128)) * 0.25;
            var obj: RecObj = .{ .mask = mask };
            for (0..8) |k| {
                if (((mask >> @intCast(k)) & 1) != 0) obj.ival[k] = @bitCast(@as(u64, @bitCast(ival)) +% @as(u64, k) *% 17);
            }
            for (0..8) |k| {
                if (((mask >> @intCast(k + 8)) & 1) != 0) obj.fval[k] = strictAdd(fval, strictMul(@as(f64, @floatFromInt(k)), 0.25));
            }
            store[j] = obj;
        }
        for (0..in.n) |j| {
            const h: u32 = @intCast(j & 3);
            const aux_rec: usize = if (h == 0) j else (j ^ 1) % in.n;
            const cidx: usize = (j >> 2) & 3;
            if (j == aux_rec) aliases += 1;
            const rec = &store[j];
            const aux_r = &store[aux_rec];
            const cell = &cells[cidx];
            switch (h) {
                0 => {
                    const f0: i64 = if ((rec.mask & 1) != 0) rec.ival[0] else blk: {
                        absent += 1;
                        break :blk 0;
                    };
                    const f7: i64 = if ((rec.mask & (1 << 7)) != 0) rec.ival[7] else blk: {
                        absent += 1;
                        break :blk 0;
                    };
                    cell.ci = @bitCast(@as(u64, @bitCast(cell.ci)) +% @as(u64, @bitCast(f0)) +% @as(u64, @bitCast(f7)));
                    aux_r.ival[1] = cell.ci;
                    aux_r.mask |= (1 << 1);
                },
                1 => {
                    const f8: f64 = if ((rec.mask & (1 << 8)) != 0) rec.fval[0] else blk: {
                        absent += 1;
                        break :blk 0.0;
                    };
                    const f15: f64 = if ((rec.mask & (1 << 15)) != 0) rec.fval[7] else blk: {
                        absent += 1;
                        break :blk 0.0;
                    };
                    const t = strictAdd(strictMul(f8, 1.25), f15);
                    cell.cf = strictAdd(cell.cf, t);
                    aux_r.fval[1] = cell.cf;
                    aux_r.mask |= (1 << 9);
                },
                2 => {
                    const a: i64 = if ((rec.mask & (1 << 3)) != 0) rec.ival[3] else blk: {
                        absent += 1;
                        break :blk 0;
                    };
                    const b: i64 = if ((aux_r.mask & (1 << 1)) != 0) aux_r.ival[1] else blk: {
                        absent += 1;
                        break :blk 0;
                    };
                    const v: i64 = @bitCast(@as(u64, @bitCast(a)) *% 3 +% @as(u64, @bitCast(b)) +% @as(u64, @bitCast(cell.ci)));
                    cell.ci = @bitCast(@as(u64, @bitCast(cell.ci)) ^ @as(u64, @bitCast(v)));
                    rec.ival[4] = v;
                    rec.mask |= (1 << 4);
                },
                3 => {
                    for (0..16) |k| {
                        if (((rec.mask >> @intCast(k)) & 1) != 0) {
                            const b: u64 = if (k < 8) @bitCast(rec.ival[k]) else @bitCast(rec.fval[k - 8]);
                            ph = mix64(ph, b ^ (@as(u64, k) << 56));
                        } else {
                            absent += 1;
                            ph = mix64(ph, 0xA5A50000 | @as(u64, k));
                        }
                    }
                    cd = mix64(cd, @bitCast(cell.ci));
                    cd = mix64(cd, @bitCast(cell.cf));
                },
                else => unreachable,
            }
        }
        cd = mix64(cd, in.n);
        for (cells) |c| {
            cd = mix64(cd, @bitCast(c.ci));
            cd = mix64(cd, @bitCast(c.cf));
        }
        out.digest_a = mix64(out.digest_a, ph ^ cd ^ absent ^ aliases);

        // 2. Sparse map & border step
        map.clearRetainingCapacity();
        const m: u32 = @min(in.n, 256);
        if (m >= 2) {
            for (2..@as(usize, m) + 1) |k| {
                try map.put(C.UpVal.int(@intCast(k)), C.UpVal.int(@bitCast(seed64 +% r *% 17 +% @as(u64, k) *% 5)));
            }
        }
        const m4 = m / 4;
        if (m4 >= 1) {
            for (1..@as(usize, m4) + 1) |k| {
                try map.put(C.UpVal.int(-4099 * @as(i64, @intCast(k))), C.UpVal.int(@intCast(k * 3)));
                try map.put(C.UpVal.str(k), C.UpVal.boolean((k & 1) == 1));
            }
        }
        const m2 = m / 2;
        if (m2 >= 2) {
            for (2..@as(usize, m2) + 1) |k| {
                if (k % 11 == 0) _ = map.remove(C.UpVal.int(@intCast(k)));
            }
        }
        const b = mapBorder(&map);
        out.border_sum +%= @bitCast(b);
        out.digest_b = mix64(out.digest_b, @bitCast(b));
        for ([_]i64{ 1, 2, @intCast(m), -4099 }) |qk| {
            const v = map.get(C.UpVal.int(qk)) orelse C.UpVal{};
            out.digest_b = mix64(out.digest_b, v.bits ^ (@intFromEnum(v.tag) << 56));
        }
        if (in.fault == 1) {
            out.* = .{};
            return .key_nil;
        }
        if (in.fault == 2) {
            out.* = .{};
            return .key_nan;
        }

        // 3. Directional stencil step
        for (0..in.n) |j| {
            buf[j] = @as(f64, @floatFromInt(@as(i32, @intCast((seed64 +% r *% 29 +% j *% 7) & 1023)) - 512)) * 0.125;
        }
        if (in.n >= 2) {
            for (0..in.n - 1) |j| {
                buf[j + 1] = strictAdd(strictMul(buf[j], 0.75), 0.125);
            }
        }
        var acc: f64 = 0.0;
        for (0..in.n) |j| {
            acc = strictAdd(acc, buf[j]);
        }
        out.digest_c = mix64(out.digest_c, @bitCast(acc));

        // 4. Numeric & bounded recursion step
        const q: usize = @min(in.n, 32);
        for (0..q) |k| {
            var base: f64 = undefined;
            var ex: f64 = undefined;
            if (k % 7 == 6) {
                const s: u32 = @intCast((k & 3) + 1);
                base = @floatFromInt(s * s);
                ex = 0.5;
            } else {
                base = @as(f64, @floatFromInt((k & 7) + 1)) * 0.5;
                ex = @floatFromInt(@as(i32, @intCast(k % 7)) - 3);
            }
            const p = std.math.pow(f64, base, ex);
            const sh = sar64(@bitCast((seed64 +% r *% 19 +% k) *% @as(u64, @bitCast(@as(i64, -97)))), @as(i64, @intCast(k % 15)) - 5);
            out.digest_d = mix64(out.digest_d, canonBits(p));
            out.digest_d = mix64(out.digest_d, @bitCast(sh));
        }
        const rf = recFold(in.req_depth, seed64 ^ (r *% 0x9e3779b1));
        out.rec_fold = mix64(out.rec_fold, rf);
    }
    return .ok;
}

// Linux x86-64 seccomp: allow write(1), mmap(9), munmap(11), madvise(28), exit(60), clock_gettime(228), exit_group(231)
fn restrict() !void {
    const linux = std.os.linux;
    const Ins = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const Program = extern struct { len: u16, filter: [*]const Ins };
    const allow = [_]u32{ 1, 9, 11, 28, 60, 228, 231 };
    var filter: [allow.len + 5]Ins = undefined;
    filter[0] = .{ .code = 0x20, .k = 4 };
    filter[1] = .{ .code = 0x15, .k = 0xc000003e, .jf = allow.len + 1 };
    filter[2] = .{ .code = 0x20, .k = 0 };
    for (allow, 0..) |nr, i| filter[i + 3] = .{ .code = 0x15, .k = nr, .jt = @intCast(allow.len - i) };
    filter[allow.len + 3] = .{ .code = 6, .k = 0x80000000 };
    filter[allow.len + 4] = .{ .code = 6, .k = 0x7fff0000 };
    const prog = Program{ .len = filter.len, .filter = &filter };
    if (linux.prctl(38, 1, 0, 0, 0) != 0 or linux.seccomp(1, 0, &prog) != 0) return error.FilterFailed;
}

fn guardedStack() !usize {
    const linux = std.os.linux;
    const page = 4096;
    const size = 32768;
    const base = linux.mmap(null, size + 2 * page, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (base >= 0 -% @as(usize, 4095)) return error.GuardAllocationFailed;
    if (linux.mprotect(@ptrFromInt(base + page), size + page, .{ .READ = true, .WRITE = true }) != 0) {
        _ = linux.munmap(@ptrFromInt(base), size + 2 * page);
        return error.GuardProtectionFailed;
    }
    return base + page + size;
}

fn checkedCall() callconv(.naked) void {
    asm volatile (
        \\push %%rbp
        \\push %%rbx
        \\push %%r12
        \\push %%r13
        \\push %%r14
        \\push %%r15
        \\sub $520, %%rsp
        \\mov $-11, %%rbp
        \\mov $-12, %%rbx
        \\mov $-13, %%r12
        \\mov $-14, %%r13
        \\mov $-15, %%r14
        \\mov $-16, %%r15
        \\mov %%rsp, (%%rcx)
        \\mov %%rcx, %%rsp
        \\call *%%rdx
        \\mov (%%rsp), %%rsp
        \\pushfq
        \\pop %%rcx
        \\cld
        \\test $1024, %%ecx
        \\jnz 1f
        \\cmp $-11, %%rbp
        \\jne 1f
        \\cmp $-12, %%rbx
        \\jne 1f
        \\cmp $-13, %%r12
        \\jne 1f
        \\cmp $-14, %%r13
        \\jne 1f
        \\cmp $-15, %%r14
        \\jne 1f
        \\cmp $-16, %%r15
        \\jne 1f
        \\fxsave (%%rsp)
        \\cmpb $0, 4(%%rsp)
        \\je 2f
        \\1: mov $-1, %%eax
        \\2: add $520, %%rsp
        \\pop %%r15
        \\pop %%r14
        \\pop %%r13
        \\pop %%r12
        \\pop %%rbx
        \\pop %%rbp
        \\ret
    );
}

const Checked = *const fn (?*const anyopaque, ?*anyopaque, *const anyopaque, usize) callconv(.c) u32;

fn call(in: ?*const anyopaque, out: ?*anyopaque, entry: *const anyopaque, stack: usize) !u32 {
    const f: Checked = @ptrCast(&checkedCall);
    const status = f(in, out, entry, stack);
    try support.checkControls(support.Fp.read());
    if (status == 0xffff_ffff) return error.BadAbi;
    return status;
}

fn sample(index: usize, ns: u64) !void {
    var buf: [96]u8 = undefined;
    try support.writeAll(1, try std.mem.print(&buf, "1 {d} {d}\n", .{ index, ns }));
}

fn checkUlp2(got: f64, want: f64) bool {
    if (std.math.isNan(want)) return std.math.isNan(got);
    if (std.math.isNan(got)) return false;
    const gb: u64 = @bitCast(got);
    const wb: u64 = @bitCast(want);
    if (gb == wb) return true;
    if ((gb >> 63) != (wb >> 63)) return false;
    if (!std.math.isFinite(want) or !std.math.isFinite(got)) return false;
    const d = if (gb > wb) gb - wb else wb - gb;
    return d <= 2;
}

fn nativeRec(allocator: std.mem.Allocator, spec: C.RecSpec, seed: u32, stack: usize, mode: ?usize) !void {
    const ops = try allocator.alloc(C.UpRecOp, spec.opCount());
    defer allocator.free(ops);
    C.fillRec(spec, seed, ops);
    const input: C.UpRecordIn = .{
        .ops = if (ops.len == 0) null else ops.ptr,
        .count = @intCast(ops.len),
        .max_recs = spec.maxRecs(),
        .cells = spec.cells,
        .rounds = spec.rounds,
    };
    const sentinel: C.UpRecordOut = .{ .present_hash = 101, .absent_count = 103, .alias_hits = 107, .cell_digest = 109, .live_recs = 113, .completed = 127 };
    var expected = sentinel;
    var got = sentinel;
    const want = try recOracle(allocator, input, &expected);
    const status = try call(&input, &got, &up_record_store, stack);
    if (status != @intFromEnum(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongRecResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = up_record_store(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongRecResult;
        try sample(index, stop - start);
    };
}

fn nativeTbl(allocator: std.mem.Allocator, ops: []const C.UpTblOp, tables: u32, stack: usize, mode: ?usize) !void {
    const expected = try allocator.alloc(C.UpTblObs, ops.len);
    defer allocator.free(expected);
    const got = try allocator.alloc(C.UpTblObs, ops.len);
    defer allocator.free(got);
    const sentinel = C.UpTblObs{ .value = .{ .bits = 871, .tag = .str }, .status = 999 };
    @memset(expected, sentinel);
    const want = try tblOracle(allocator, ops, expected, tables);
    const input: C.UpTableIn = .{
        .ops = if (ops.len == 0) null else ops.ptr,
        .obs = if (ops.len == 0) null else got.ptr,
        .count = @intCast(ops.len),
        .tables = tables,
    };
    @memset(got, sentinel);
    const status = try call(&input, null, &up_table_sparse, stack);
    if (status != @intFromEnum(want) or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got)))
        return error.WrongTblResult;
    if (mode) |index| for (0..support.samples) |_| {
        @memset(got, sentinel);
        const start = try support.now();
        const measured = up_table_sparse(&input);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got)))
            return error.WrongTblResult;
        try sample(index, stop - start);
    };
}

fn makeArrInput(spec: C.ArrSpec, pool: []f64, aux: []const f64) C.UpArrayIn {
    const fp = C.arrParams(spec);
    const n: usize = spec.n;
    const src_ptr: ?[*]const f64 = if (n == 0) null else switch (spec.alias_kind) {
        4 => pool[1..].ptr,
        else => pool.ptr,
    };
    const dst_ptr: ?[*]f64 = if (n == 0) null else switch (spec.alias_kind) {
        0 => pool[n..].ptr,
        1, 4 => pool.ptr,
        2 => pool[1..].ptr,
        3 => pool[3..].ptr,
        else => unreachable,
    };
    return .{
        .src = src_ptr,
        .aux = if (n == 0) null else aux.ptr,
        .dst = dst_ptr,
        .n = spec.n,
        .passes = spec.passes,
        .mode = spec.mode,
        .pad = 0,
        .alpha = fp[0],
        .beta = fp[1],
        .gamma = fp[2],
        .lo = fp[3],
        .hi = fp[4],
        .init_acc = fp[5],
    };
}

fn nativeArr(allocator: std.mem.Allocator, spec: C.ArrSpec, seed: u32, stack: usize, mode: ?usize) !void {
    const extra = spec.extra();
    const pool_len: usize = if (spec.alias_kind == 0) @as(usize, spec.n) * 2 else @as(usize, spec.n) + extra;
    const init_len: usize = @as(usize, spec.n) + extra;
    const init_pool = try allocator.alloc(f64, @max(init_len, 1));
    defer allocator.free(init_pool);
    const aux = try allocator.alloc(f64, @max(spec.n, 1));
    defer allocator.free(aux);
    C.fillArr(spec, seed, init_pool[0..init_len], aux[0..spec.n]);

    const exp_pool = try allocator.alloc(f64, @max(pool_len, 1));
    defer allocator.free(exp_pool);
    const got_pool = try allocator.alloc(f64, @max(pool_len, 1));
    defer allocator.free(got_pool);
    @memset(exp_pool, 0.0);
    @memcpy(exp_pool[0..init_len], init_pool[0..init_len]);
    @memset(got_pool, 0.0);
    @memcpy(got_pool[0..init_len], init_pool[0..init_len]);

    const exp_in = makeArrInput(spec, exp_pool, aux);
    const got_in = makeArrInput(spec, got_pool, aux);
    const sentinel: C.UpArrayOut = .{ .ordered_acc = 9.5, .bit_sum = 101, .bit_xor = 103, .count = 107 };
    var expected = sentinel;
    var got = sentinel;
    const want = arrOracle(exp_in, &expected);
    const status = try call(&got_in, &got, &up_array_stencil, stack);
    if (status != @intFromEnum(want) or
        !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(exp_pool[0..pool_len]), std.mem.sliceAsBytes(got_pool[0..pool_len])))
        return error.WrongArrResult;
    if (mode) |index| for (0..support.samples) |_| {
        @memset(got_pool, 0.0);
        @memcpy(got_pool[0..init_len], init_pool[0..init_len]);
        got = sentinel;
        const start = try support.now();
        const measured = up_array_stencil(&got_in, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongArrResult;
        try sample(index, stop - start);
    };
}

fn nativeNum(allocator: std.mem.Allocator, spec: C.NumSpec, seed: u32, stack: usize, mode: ?usize) !void {
    const n: usize = spec.n;
    const xs = try allocator.alloc(f64, @max(n, 1));
    defer allocator.free(xs);
    const ys = try allocator.alloc(f64, @max(n, 1));
    defer allocator.free(ys);
    const ia = try allocator.alloc(i64, @max(n, 1));
    defer allocator.free(ia);
    const ib = try allocator.alloc(i64, @max(n, 1));
    defer allocator.free(ib);
    const exp_f = try allocator.alloc(f64, @max(n, 1));
    defer allocator.free(exp_f);
    const got_f = try allocator.alloc(f64, @max(n, 1));
    defer allocator.free(got_f);
    const exp_i = try allocator.alloc(i64, @max(n, 1));
    defer allocator.free(exp_i);
    const got_i = try allocator.alloc(i64, @max(n, 1));
    defer allocator.free(got_i);

    if (spec.mode <= 1) {
        C.fillNumPow(spec, seed, xs[0..n], ys[0..n]);
    } else {
        C.fillNumIntEdges(spec, seed, xs[0..n], ia[0..n], ib[0..n]);
    }

    const f_sent: f64 = @bitCast(@as(u64, 0x3ff123456789abcd));
    const i_sent: i64 = @bitCast(@as(u64, 0xdeadbeefcafebabe));
    @memset(exp_f, f_sent);
    @memset(got_f, f_sent);
    @memset(exp_i, i_sent);
    @memset(got_i, i_sent);

    const exp_in: C.UpNumericIn = .{
        .xs = if (n == 0) null else xs.ptr,
        .ys = if (n == 0 or spec.mode == 2) null else ys.ptr,
        .ia = if (n == 0 or spec.mode != 2) null else ia.ptr,
        .ib = if (n == 0 or spec.mode != 2) null else ib.ptr,
        .dst_f = if (n == 0) null else exp_f.ptr,
        .dst_i = if (n == 0 or spec.mode != 2) null else exp_i.ptr,
        .n = spec.n,
        .mode = spec.mode,
    };
    const got_in: C.UpNumericIn = .{
        .xs = exp_in.xs,
        .ys = exp_in.ys,
        .ia = exp_in.ia,
        .ib = exp_in.ib,
        .dst_f = if (n == 0) null else got_f.ptr,
        .dst_i = if (n == 0 or spec.mode != 2) null else got_i.ptr,
        .n = spec.n,
        .mode = spec.mode,
    };
    const sentinel: C.UpNumericOut = .{ .hash_f = 101, .hash_i = 103, .exact_int_count = 107, .completed = 109, .pad = 113 };
    var expected = sentinel;
    var got = sentinel;
    const want = numOracle(exp_in, &expected);
    const status = try call(&got_in, &got, &up_numeric_edges, stack);
    if (status != @intFromEnum(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongNumResult;
    if (spec.mode == 0) {
        for (0..n) |i| {
            if (canonBits(got_f[i]) != canonBits(exp_f[i])) return error.WrongPowExact;
        }
    } else if (spec.mode == 1) {
        for (0..n) |i| {
            if (!checkUlp2(got_f[i], exp_f[i])) return error.WrongPowUlp;
        }
    } else {
        for (0..n) |i| {
            if (canonBits(got_f[i]) != canonBits(exp_f[i]) or got_i[i] != exp_i[i]) return error.WrongIntEdge;
        }
    }
    if (mode) |index| for (0..support.samples) |_| {
        @memset(got_f[0..n], f_sent);
        if (spec.mode == 2) @memset(got_i[0..n], i_sent);
        got = sentinel;
        const start = try support.now();
        const measured = up_numeric_edges(&got_in, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongNumResult;
        try sample(index, stop - start);
    };
}

fn nativeComposed(allocator: std.mem.Allocator, input: C.UpComposedIn, stack: usize, mode: ?usize) !void {
    const sentinel: C.UpComposedOut = .{ .digest_a = 101, .digest_b = 103, .digest_c = 107, .digest_d = 109, .border_sum = 113, .rec_fold = 127 };
    var expected = sentinel;
    var got = sentinel;
    const want = try composedOracle(allocator, input, &expected);
    const status = try call(&input, &got, &up_composed_session, stack);
    if (status != @intFromEnum(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongComposedResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = up_composed_session(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongComposedResult;
        try sample(index, stop - start);
    };
}

fn verifyExtra(allocator: std.mem.Allocator, seed: u32, stack: usize) !void {
    // 1. Null / bad args checks on all 5 exports (leaving *out untouched!)
    if (try call(null, null, &up_record_store, stack) != 1 or
        try call(null, null, &up_table_sparse, stack) != 1 or
        try call(null, null, &up_array_stencil, stack) != 1 or
        try call(null, null, &up_numeric_edges, stack) != 1 or
        try call(null, null, &up_composed_session, stack) != 1)
        return error.WrongNullError;

    const empty_tbl: C.UpTableIn = .{ .ops = null, .obs = null, .count = 0, .tables = 16 };
    const bad_tbl: C.UpTableIn = .{ .ops = null, .obs = null, .count = 1, .tables = 1 };
    if (try call(&empty_tbl, null, &up_table_sparse, stack) != 0 or
        try call(&bad_tbl, null, &up_table_sparse, stack) != 1)
        return error.WrongNullError;

    // 2. Seam A bad args untouched *out check
    var rec_out: C.UpRecordOut = .{ .present_hash = 0x11223344 };
    const bad_rec_in: C.UpRecordIn = .{ .ops = null, .count = 1, .max_recs = 1, .cells = 1, .rounds = 1 };
    if (try call(&bad_rec_in, &rec_out, &up_record_store, stack) != 1 or rec_out.present_hash != 0x11223344)
        return error.WrongBadArgsMutation;

    // 3. Seam B malformed op preserves prefix + leaves tail untouched
    const bad_ops = [_]C.UpTblOp{
        .{ .target = 0, .action = 1, .key = C.UpVal.int(1), .value = C.UpVal.int(42) },
        .{ .target = 0, .action = 0, .key = C.UpVal.int(1) },
        .{ .target = 0, .action = 1, .key = C.UpVal.int(2), .value = .{ .bits = 2, .tag = .boolean } },
        .{ .target = 0, .action = 0, .key = C.UpVal.int(2) },
    };
    try nativeTbl(allocator, &bad_ops, 1, stack, null);

    // 4. Seam C all 5 alias kinds on odd tail length
    for ([_]u32{ 0, 1, 2, 3, 4 }) |ak| {
        for ([_]u32{ 0, 1, 2 }) |md| {
            try nativeArr(allocator, .{ .n = 73, .passes = 3, .mode = md, .alias_kind = ak }, seed +% ak * 17 +% md, stack, null);
        }
    }

    // 5. Composed fault=1, 2, 3 & depth limit
    try nativeComposed(allocator, .{ .rounds = 2, .n = 64, .depth_limit = 16, .req_depth = 17, .seed = seed, .fault = 0 }, stack, null);
    try nativeComposed(allocator, .{ .rounds = 2, .n = 64, .depth_limit = 16, .req_depth = 8, .seed = seed, .fault = 1 }, stack, null);
    try nativeComposed(allocator, .{ .rounds = 2, .n = 64, .depth_limit = 16, .req_depth = 8, .seed = seed, .fault = 2 }, stack, null);
    try nativeComposed(allocator, .{ .rounds = 2, .n = 64, .depth_limit = 16, .req_depth = 8, .seed = seed, .fault = 3 }, stack, null);

    // 6. Seeded fuzz on Seam B mixed keys + border queries
    var rng: support.Rng = .{ .state = seed };
    const fuzz_ops = try allocator.alloc(C.UpTblOp, 16384);
    defer allocator.free(fuzz_ops);
    for (fuzz_ops, 0..) |*op, idx| {
        if ((idx & 63) == 63) {
            op.* = .{ .target = rng.uniform(0, 3), .action = 2 };
        } else {
            const k = @as(i64, @intCast(rng.uniform(0, 95))) - 8;
            op.* = .{
                .target = rng.uniform(0, 3),
                .action = rng.uniform(0, 1),
                .key = if (rng.uniform(0, 1) == 0) C.UpVal.int(k) else C.UpVal.float(@floatFromInt(k)),
                .value = if (rng.uniform(0, 3) == 0) .{} else C.UpVal.int(@intCast(rng.uniform(0, 65535))),
            };
        }
    }
    try nativeTbl(allocator, fuzz_ops, 4, stack, null);
}

fn run(allocator: std.mem.Allocator, seed: u32, timed: bool) !void {
    const stack = try guardedStack();
    defer _ = std.os.linux.munmap(@ptrFromInt(stack - 36864), 40960);
    try restrict();
    support.Fp.prepare();
    try verifyExtra(allocator, seed, stack);
    for (0..C.modes) |i| {
        const mode = if (timed) i else null;
        switch (C.make(i, seed)) {
            .rec => |s| nativeRec(allocator, s, seed, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .tbl => |s| {
                const ops = try allocator.alloc(C.UpTblOp, s.opCount());
                defer allocator.free(ops);
                C.fillTbl(s, seed, ops);
                nativeTbl(allocator, ops, s.tables, stack, mode) catch |err| {
                    try diagnostic(i, err);
                    return err;
                };
            },
            .arr => |s| nativeArr(allocator, s, seed, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .num => |s| nativeNum(allocator, s, seed, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .composed => |s| nativeComposed(allocator, s, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
        }
    }
    if (!timed) {
        var buf: [96]u8 = undefined;
        try support.writeAll(1, try std.mem.print(&buf, "{d} regions and argument/ABI/fuzz checks passed\n", .{C.modes}));
    }
}

fn diagnostic(index: usize, err: anyerror) !void {
    var buf: [160]u8 = undefined;
    try support.writeAll(2, try std.mem.print(&buf, "unified-pipeline region {d}: {s}\n", .{ index + 1, @errorName(err) }));
}

fn writeInput(allocator: std.mem.Allocator, fd: c_int, seed: u32, mode: usize, full: bool) !void {
    switch (C.make(mode, seed)) {
        .rec => |s| {
            const ops = try allocator.alloc(C.UpRecOp, s.opCount());
            defer allocator.free(ops);
            C.fillRec(s, seed, ops);
            const hdr: C.Header = .{ .kind = 0, .w = .{ @intCast(ops.len), s.maxRecs(), s.cells, s.rounds, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (ops.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(ops));
        },
        .tbl => |s| {
            const ops = try allocator.alloc(C.UpTblOp, s.opCount());
            defer allocator.free(ops);
            C.fillTbl(s, seed, ops);
            const hdr: C.Header = .{ .kind = 1, .w = .{ s.tables, @intCast(ops.len), @intFromBool(full or s.full), 0, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (ops.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(ops));
        },
        .arr => |s| {
            const init_len: usize = @as(usize, s.n) + s.extra();
            const pool = try allocator.alloc(f64, @max(init_len, 1));
            defer allocator.free(pool);
            const aux = try allocator.alloc(f64, @max(s.n, 1));
            defer allocator.free(aux);
            C.fillArr(s, seed, pool[0..init_len], aux[0..s.n]);
            const hdr: C.Header = .{
                .kind = 2,
                .w = .{ s.n, s.passes, s.mode, s.alias_kind, @intCast(init_len), 0, 0 },
                .f = C.arrParams(s),
            };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (s.n > 0) {
                try support.writeAll(fd, std.mem.sliceAsBytes(pool[0..init_len]));
                try support.writeAll(fd, std.mem.sliceAsBytes(aux[0..s.n]));
            }
        },
        .num => |s| {
            const hdr: C.Header = .{ .kind = 3, .w = .{ s.n, s.mode, 0, 0, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (s.n > 0) {
                const xs = try allocator.alloc(f64, s.n);
                defer allocator.free(xs);
                if (s.mode <= 1) {
                    const ys = try allocator.alloc(f64, s.n);
                    defer allocator.free(ys);
                    C.fillNumPow(s, seed, xs, ys);
                    try support.writeAll(fd, std.mem.sliceAsBytes(xs));
                    try support.writeAll(fd, std.mem.sliceAsBytes(ys));
                } else {
                    const ia = try allocator.alloc(i64, s.n);
                    defer allocator.free(ia);
                    const ib = try allocator.alloc(i64, s.n);
                    defer allocator.free(ib);
                    C.fillNumIntEdges(s, seed, xs, ia, ib);
                    try support.writeAll(fd, std.mem.sliceAsBytes(xs));
                    try support.writeAll(fd, std.mem.sliceAsBytes(ia));
                    try support.writeAll(fd, std.mem.sliceAsBytes(ib));
                }
            }
        },
        .composed => |s| {
            const hdr: C.Header = .{ .kind = 4, .w = .{ s.rounds, s.n, s.depth_limit, s.req_depth, s.seed, s.fault, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
        },
    }
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const allocator = std.heap.page_allocator;
    if (argc < 2) return 2;
    const seed = std.fmt.parseInt(u32, std.mem.span(argv[1]), 10) catch return 2;
    if (seed == 0) return 2;
    if (argc == 2) {
        run(allocator, seed, true) catch |err| {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(&buf, "judge failed: {s}\n", .{@errorName(err)}) catch "judge failed\n";
            support.writeAll(2, msg) catch {};
            return 1;
        };
        return 0;
    }
    const verb = std.mem.span(argv[2]);
    if (std.mem.eql(u8, verb, "cases") and argc == 3) {
        var buf: [48]u8 = undefined;
        for (0..C.modes) |i| {
            support.writeAll(1, std.mem.print(&buf, "{d}\n", .{i + 1}) catch return 1) catch return 1;
        }
        return 0;
    }
    if (std.mem.eql(u8, verb, "verify") and argc == 3) {
        run(allocator, seed, false) catch |err| {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(&buf, "verify failed: {s}\n", .{@errorName(err)}) catch "verify failed\n";
            support.writeAll(2, msg) catch {};
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, verb, "input") and (argc == 5 or argc == 6)) {
        const mode = std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) catch return 2;
        if (mode == 0 or mode > C.modes) return 2;
        const full = argc == 6 and std.mem.eql(u8, std.mem.span(argv[5]), "full");
        const path = argv[4];
        const linux = std.os.linux;
        const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd_rc >= 0 -% @as(usize, 4095)) return 1;
        const fd: c_int = @intCast(fd_rc);
        defer _ = linux.close(fd);
        writeInput(allocator, fd, seed, mode - 1, full) catch return 1;
        return 0;
    }
    return 2;
}

comptime {
    if (!builtin.is_test) @export(&runMain, .{ .name = "main" });
}

test "sparse border oracle matches VM semantics" {
    const gpa = std.testing.allocator;
    var map = Map.init(gpa);
    defer map.deinit();
    try std.testing.expectEqual(@as(i64, 0), mapBorder(&map));

    // 2..4 -> 0 (too small for P >= 8)
    for (2..5) |k| try map.put(C.UpVal.int(@intCast(k)), C.UpVal.boolean(true));
    try std.testing.expectEqual(@as(i64, 0), mapBorder(&map));

    // 2..80 -> 80 (hole at 1, P = 128)
    for (5..81) |k| try map.put(C.UpVal.int(@intCast(k)), C.UpVal.boolean(true));
    try std.testing.expectEqual(@as(i64, 80), mapBorder(&map));

    // Add sparse outlier 100000 -> still 80
    try map.put(C.UpVal.int(100000), C.UpVal.int(99));
    try std.testing.expectEqual(@as(i64, 80), mapBorder(&map));

    // Delete 41..80 -> 40
    for (41..81) |k| _ = map.remove(C.UpVal.int(@intCast(k)));
    try std.testing.expectEqual(@as(i64, 40), mapBorder(&map));
}

test "sar64 and forTrips edge cases" {
    try std.testing.expectEqual(@as(i64, -1), sar64(-1, 63));
    try std.testing.expectEqual(@as(i64, -1), sar64(std.math.minInt(i64), 100));
    try std.testing.expectEqual(@as(i64, 0), sar64(42, 63));
    try std.testing.expectEqual(@as(i64, 0), sar64(-1, -64));
    try std.testing.expectEqual(@as(i64, 8), sar64(1, -3));
    try std.testing.expectEqual(@as(u64, 2), forTrips(1, 2.5, 1));
    try std.testing.expectEqual(@as(u64, 4), forTrips(5, 1.5, -1));
    try std.testing.expectEqual(@as(u64, 2), forTrips(std.math.maxInt(i64) - 2, 1e30, 2));
    try std.testing.expectEqual(@as(u64, 2), forTrips(std.math.minInt(i64) + 2, -1e30, -2));
    try std.testing.expectEqual(@as(u64, 0), forTrips(1, std.math.nan(f64), 1));
}

test "composed oracle runs cleanly with zero leaks" {
    const gpa = std.testing.allocator;
    var out: C.UpComposedOut = .{};
    const st = try composedOracle(gpa, .{ .rounds = 4, .n = 128, .depth_limit = 32, .req_depth = 16, .seed = 42, .fault = 0 }, &out);
    try std.testing.expectEqual(C.Status.ok, st);
    try std.testing.expectEqual(@as(u64, 4 * 128), out.border_sum);
}
