//! Allocate loop-carried homes before temporaries. Branches join in the
//! same locations. XMM overflow homes carry uninterpreted integer bits.
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const A = x.Assembler;
const Id = @import("dense_loop_cfg.zig").Id;
const probes = @import("dense_loop_probes.zig");
const gp = [_]x.Reg{ .r8, .r9, .r10, .r11, .rsi, .rdi, .r13, .r14, .r15 };
pub const Loc = struct {
    r: x.Reg,
    xmm: bool = false,
    pub fn read(l: Loc, a: *A, tmp: x.Reg) !x.Reg {
        if (!l.xmm) return l.r;
        try a.movqRegXmm(tmp, l.r);
        return tmp;
    }
    pub fn fp(l: Loc, a: *A, tmp: x.Reg, integer: bool) !x.Reg {
        if (integer) {
            try a.xorpsRegReg(tmp, tmp);
            try a.cvtsi2sdRegReg(tmp, try l.read(a, .rax));
            return tmp;
        }
        if (l.xmm) return l.r;
        try a.movqXmmReg(tmp, l.r);
        return tmp;
    }
    pub fn put(l: Loc, a: *A, src: x.Reg) !void {
        if (l.xmm) try a.movqXmmReg(l.r, src) else if (l.r != src) try a.movRegReg(l.r, src);
    }
    pub fn putFp(l: Loc, a: *A, src: x.Reg) !void {
        if (!l.xmm) try a.movqRegXmm(l.r, src) else if (l.r != src) try a.movapsRegReg(l.r, src);
    }
};
pub const Range = struct { low: i32 = 0, high: i32 = 0 };
pub const Array = struct { guard: ?Range = null, role: Id, slot: u16, sites: u16, data: x.Reg, len: ?x.Reg = null, store: ?u32 = null, read: bool = false };
const Home = struct { slot: u16, loc: Loc, kind: u8, dirty: bool = false, guard: bool = false, divisor: bool = false };
pub const Bank = struct {
    plan: *q.Plan,
    h: u32,
    last: u32,
    index: u16,
    kind: u8,
    step: ?i64,
    homes: [32]Home = undefined,
    optional: [16]struct { slot: u16, bit: i32, pc: u32 } = undefined,
    absent: ?x.Reg = null,
    optionals: usize = 0,
    count: usize = 0,
    arrays: [4]Array = undefined,
    used: usize = 0,
    upval_divisors: [4]i32 = undefined,
    upval_divisor_count: usize = 0,
    ng: usize = 0,
    nx: usize = 5,
    branch: bool = false,
    can_fault: bool = false,
    pairs: [258]enum { none, first, second } = @splat(.none),
    proven: [258]bool = @splat(false),
    defaults: probes.Defaults = .{},
    stream: @import("dense_loop_stream.zig").Stream = .{},
    fn take(b: *Bank) ?x.Reg {
        if (b.ng == 5 and b.step == null and b.kind == q.int) b.ng += 1;
        if (b.ng == gp.len) return null;
        defer b.ng += 1;
        return gp[b.ng];
    }
    pub fn borrowed(b: *const Bank) []const x.Reg {
        return gp[6..@max(6, b.ng)];
    }
    pub fn restore(b: *const Bank, a: *A) !void {
        var saved = b.borrowed().len;
        while (saved > 0) {
            saved -= 1;
            try a.pop(b.borrowed()[saved]);
        }
    }
    pub fn home(b: *const Bank, slot: u16) ?*const Home {
        for (b.homes[0..b.count]) |*s| if (s.slot == slot) return s;
        return null;
    }
    pub fn loc(b: *const Bank, slot: u16) Loc {
        if (slot == b.index) return if (b.kind == q.int) .{ .r = .rbx } else .{ .r = x.xmm2, .xmm = true };
        return b.home(slot).?.loc;
    }
    pub fn scratch(b: *const Bank, slot: u16) bool {
        if (slot > b.index) return true;
        if (slot >= b.index - 3) return false;
        const live = &b.plan.graph.p.reg_live;
        return !live.liveIn(b.h + 1, slot) and !live.liveIn(b.last + 1, slot);
    }
    pub fn typed(b: *const Bank, slot: u16, id: Id) Loc {
        if (!b.scratch(slot) or !b.branch) return b.loc(slot);
        const kind = b.typeOf(id) & ~q.nil;
        for (b.homes[0..b.count]) |s| if (s.slot == slot and s.kind == kind) return s.loc;
        unreachable;
    }
    pub fn presence(b: *const Bank, pc: u32) ?i32 {
        for (b.optional[0..b.optionals]) |item| if (item.pc == pc) return item.bit;
        return null;
    }
    fn optionalRead(b: *Bank, pc: u32, slot: u16) bool {
        if (b.optionals == b.optional.len) return false;
        if (b.absent == null) b.absent = b.take() orelse return false;
        if (!b.scratch(slot)) {
            const g = b.plan.graph;
            if (!g.p.dom.dominates(pc, b.last)) return false;
            for (b.h + 1..b.last) |k| {
                const i = g.p.code[k];
                if (k != pc and g.nodes[k].out != 0 and i.a == slot) return false;
                if (i.op == .jmp and @as(i64, @intCast(k)) + 1 + i.aux > b.last) return false;
                if (bc.condBranchOf(i, k)) |br| if (br.target > b.last) return false;
            }
        }
        b.optional[b.optionals] = .{ .slot = slot, .pc = pc, .bit = @as(i32, 1) << @intCast(b.optionals) };
        b.optionals += 1;
        return true;
    }
    pub fn probeSource(b: *const Bank, pc: u32) ?u32 {
        const g = b.plan.graph;
        const i = g.p.code[pc];
        const n = g.nodes[pc];
        const id = switch (i.op) {
            .jmp_if_true, .jmp_if_false, .jmp_if_not_nil => n.a,
            .jeq_p => if (bc.cmpConstant(i, g.p).?.isNil()) n.b else return null,
            else => return null,
        };
        const d = g.defs[g.reps[id]] orelse return null;
        if (d <= b.h or d >= pc or g.p.code[d].op != .get_index or !g.p.dom.dominates(d, pc)) return null;
        return if (b.present(d) or b.presence(d) != null or b.nilProbe(pc)) d else null;
    }
    fn add(b: *Bank, slot: u16, kind: u8, dirty: bool, guard: bool) bool {
        if (slot == b.index) return !dirty;
        if (kind != q.int and kind != q.float) return false;
        for (b.homes[0..b.count]) |*s| if (s.slot == slot) {
            if (kind != s.kind) {
                if (!b.scratch(slot)) return false;
                if (b.branch) continue;
            }
            s.dirty = s.dirty or dirty;
            s.guard = s.guard or guard;
            return true;
        };
        if (b.count == b.homes.len) return false;
        const r = if (kind == q.int) b.take() else null;
        if (r == null and b.nx >= 16) return false;
        b.homes[b.count] = .{ .slot = slot, .kind = kind, .dirty = dirty, .guard = guard, .loc = if (r) |reg| .{ .r = reg } else .{ .r = @fromBackingInt(@intCast(b.nx)), .xmm = true } };
        if (r == null) b.nx += 1;
        b.count += 1;
        return true;
    }
    pub fn array(b: *const Bank, id: Id) *const Array {
        for (b.arrays[0..b.used]) |*arr| if (arr.role == b.plan.graph.reps[id]) return arr;
        unreachable;
    }
    fn memory(b: *Bank, pc: u32) bool {
        const plan = b.plan;
        const g = plan.graph;
        const n = g.nodes[pc];
        const i = g.p.code[pc];
        const info = plan.info[pc];
        const write = i.op == .set_index;
        const id = if (write) n.a else n.b;
        const sites = plan.values[id].sites;
        if (sites == 0 or info.field != 0 or info.copy) return false;
        const role = g.reps[id];
        const arr = for (b.arrays[0..b.used]) |*a| {
            if (a.role == role) break a;
        } else blk: {
            if (b.used == b.arrays.len) return false;
            const slot = for (g.nodes[b.h + 1].args) |arg| {
                if (g.reps[arg.id] == role and arg.reg < b.index - 3) break arg.reg;
            } else return false;
            const a = &b.arrays[b.used];
            b.used += 1;
            a.* = .{ .slot = slot, .sites = sites, .role = role, .data = b.take() orelse return false };
            break :blk a;
        };
        if (info.checked) {
            if (b.kind != q.int) return false;
            const index = for (g.nodes[b.h + 1].args) |arg| {
                if (arg.reg == b.index) break arg.id;
            } else return false;
            const delta: i32 = @intCast(@import("dense_loop_prefix.zig").offset(plan, if (write) n.b else n.c, index) orelse return false);
            const old = arr.guard orelse Range{};
            arr.guard = .{ .low = @min(old.low, delta), .high = @max(old.high, delta) };
            b.proven[pc - b.h] = true;
        }
        if (write and !info.overwrite) {
            if (!info.exact and info.counter == null) return false;
            if (arr.read) return false;
            if (arr.store) |prev| return info.exact and plan.info[prev].exact;
            arr.store = pc;
            if (info.counter != null) arr.len = b.take() orelse return false;
        } else if (!write) {
            if (arr.store != null) return false;
            arr.read = true;
            if (!b.present(pc) and b.branch and probes.repeated(b, pc)) b.proven[pc - b.h] = true;
            if (!b.present(pc) and arr.len == null) arr.len = b.take() orelse return false;
        }
        return true;
    }
    pub fn present(b: *const Bank, pc: u32) bool {
        return b.plan.info[pc].present or (pc > b.h and pc < b.last and b.proven[pc - b.h]);
    }
    pub fn typeOf(b: *const Bank, id: Id) u8 {
        const plan = b.plan;
        const g = plan.graph;
        const mask = plan.values[id].mask;
        if (b.defaults.contains(g.reps[id])) return q.float;
        if (b.kind == q.int and (mask == q.number | q.nil or mask == q.int | q.nil) and b.invariant(id)) return q.int;
        if (mask == q.float | q.nil and b.invariant(id)) return q.float;
        if (plan.values[id].proven_value) return mask & ~q.nil;
        if (mask == q.int or mask == q.float) return mask;
        if (g.defs[g.reps[id]]) |pc| if (b.present(pc)) return mask & ~q.nil;
        return if (mask == q.number and b.kind == q.int) q.int else mask;
    }
    // An optional scalar can be guarded at entry only if the loop never
    // replaces it. Never use this to assume an optional array read is present.
    fn invariant(b: *const Bank, id: Id) bool {
        const g = b.plan.graph;
        const rep = g.reps[id];
        for (g.nodes[b.h + 1].args) |arg| {
            if (arg.reg >= b.index - 3 or g.reps[arg.id] != rep or arg.inputs.len != 2) continue;
            if (g.reps[arg.inputs[0].id] == rep and g.reps[arg.inputs[1].id] == rep) return true;
        }
        return false;
    }
    fn upvalField(b: *const Bank, id: Id) ?i32 {
        const g = b.plan.graph;
        const d = g.defs[g.reps[id]] orelse return null;
        return if (g.p.code[d].op == .get_upval and b.plan.values[g.nodes[d].out].mask == q.int) b.plan.info[d].field else null;
    }
    pub fn guardedDivisor(b: *const Bank, pc: u32) bool {
        const g = b.plan.graph;
        const i = g.p.code[pc];
        const f = bc.arithFormOf(i.op) orelse return false;
        if (f.shape != .rr) return false;
        if (i.c < b.index - 3 and !b.scratch(i.c)) return b.home(i.c).?.divisor;
        if (b.upvalField(g.nodes[pc].c)) |field| {
            for (b.upval_divisors[0..b.upval_divisor_count]) |prev| if (prev == field) return true;
        }
        return false;
    }
    fn use(b: *Bank, slot: u16, id: Id) bool {
        const kind = b.typeOf(id);
        return b.add(slot, kind, false, !b.scratch(slot) and slot < b.index - 3 and b.plan.values[id].mask != kind);
    }
    // Conversion is exact in the interior of the signed range. At a wider
    // magnitude, NaN or infinity floor returns a float: keep tagged code.
    fn floorFits(b: *Bank, id: Id) bool {
        if (b.typeOf(id) == q.int) return true;
        const g = b.plan.graph;
        const d = g.defs[g.reps[id]] orelse return false;
        const i = g.p.code[d];
        const op = bc.arithFormOf(i.op) orelse return false;
        if (op.shape != .rk or b.typeOf(g.nodes[d].b) != q.int) return false;
        const k = g.p.constants[i.c];
        const value: f64 = if (k.isInt()) @floatFromInt(k.asInt()) else k.asFloat();
        // Even after cvtsi2sd rounds MAX up to 2^63 the result is <= 2^62.
        return (op.base == .mul and @abs(value) <= 0.5) or (op.base == .div and @abs(value) >= 2.0);
    }
    // A dead single-use address needs neither a home nor an XMM round trip.
    // Only the adjacent non-leader read can consume this temporary.
    pub fn displacement(b: *const Bank, pc: u32) ?i32 {
        const g = b.plan.graph;
        const p = g.p;
        if (pc <= b.h + 1 or pc >= b.last or p.code[pc].op != .get_index or g.nodes[pc].leader or b.kind != q.int) return null;
        const i = p.code[pc - 1];
        if (i.b != b.index or i.a <= b.index or i.a != p.code[pc].c or g.nodes[pc - 1].out != g.nodes[pc].c) return null;
        if (p.code[pc].a != i.a and p.reg_live.liveIn(pc + 1, i.a)) return null;
        const f = bc.arithFormOf(i.op) orelse return null;
        if (f.shape != .rk or (f.base != .add and f.base != .sub)) return null;
        const k = p.constants[i.c];
        if (!k.isInt() or @abs(k.asInt()) > 65536) return null;
        return @intCast(if (f.base == .add) k.asInt() else -k.asInt());
    }
    fn check(b: *Bank, pc: u32) bool {
        if (b.displacement(pc + 1) != null) return true;
        const plan = b.plan;
        const g = plan.graph;
        const p = g.p;
        const n = g.nodes[pc];
        const i = p.code[pc];
        const v = plan.values;
        if (i.op == .jmp) return i.aux >= 0 and pc + 1 + @as(u32, @intCast(i.aux)) <= b.last + 1;
        if (bc.condBranchOf(i, pc)) |branch| {
            if (branch.target <= pc or branch.target > b.last + 1) return false;
            if (branch.cond != .compare) return b.probeSource(pc) != null;
            const f = bc.cmpBranchOf(i.op).?;
            if (f.rhs == .prim) return b.probeSource(pc) != null;
            if (!b.use(i.b, n.b)) return false;
            return f.rhs != .reg or b.use(i.c, n.c);
        }
        var kind = b.typeOf(n.out);
        switch (i.op) {
            .move => {
                if (v[n.b].sites != 0) return i.a > b.index;
                if (g.defs[g.reps[n.b]]) |d| if (b.presence(d) != null and b.scratch(i.a)) {
                    kind &= ~q.nil;
                    if (!b.add(i.b, kind, false, false)) return false;
                    return b.add(i.a, kind, true, false);
                };
                if (!b.use(i.b, n.b)) return false;
            },
            .load_int, .load_const => {},
            .get_upval => if (v[n.out].mask != q.int and v[n.out].mask != q.float) return false,
            .get_global => return i.a > b.index and v[n.out].special == .math,
            .get_field => return i.a > b.index and v[n.out].special == .floor,
            .call => {
                if (v[n.a].special != .floor or n.tail.len != 1 or i.c != 1 or !b.use(i.a + 1, n.tail[0])) return false;
                if (!b.floorFits(n.tail[0])) return false;
                kind = q.int;
            },
            .neg => if (!b.use(i.b, n.b)) return false,
            .get_index => {
                if (b.displacement(pc) == null and (!b.use(i.c, n.c) or b.typeOf(n.c) != q.int)) return false;
                if (!b.present(pc)) {
                    if ((!b.scratch(i.a) or !b.nilProbe(pc + 1)) and !b.optionalRead(pc, i.a)) return false;
                    kind &= ~q.nil;
                }
            },
            .set_index => return b.use(i.b, n.b) and b.typeOf(n.b) == q.int and b.use(i.c, n.c),
            else => {
                const f = bc.arithFormOf(i.op) orelse return false;
                if (!b.use(i.b, n.b) or (f.shape == .rr and !b.use(i.c, n.c))) return false;
                const left = b.typeOf(n.b);
                const right = if (f.shape == .rr) b.typeOf(n.c) else if (p.constants[i.c].isInt()) q.int else q.float;
                const fp = left == q.float or right == q.float or f.base == .div;
                if (fp and f.base == .mod) return false;
                if (!fp and (f.base == .idiv or f.base == .mod) and (f.shape != .rk or p.constants[i.c].asInt() == 0)) {
                    const exact = if (f.shape == .rr) v[n.c].exact else null;
                    if (exact != null and exact.? != 0 and exact.? != -1) {
                        // Exact non-zero, non-(-1) divisor cannot fault.
                    } else if (f.shape == .rr and !b.scratch(i.c) and i.c < b.index - 3) {
                        for (b.homes[0..b.count]) |*s| if (s.slot == i.c) {
                            s.divisor = true;
                        };
                    } else if (f.shape == .rr and b.upvalField(n.c) != null) {
                        const field = b.upvalField(n.c).?;
                        for (b.upval_divisors[0..b.upval_divisor_count]) |prev| {
                            if (prev == field) break;
                        } else if (b.upval_divisor_count < b.upval_divisors.len) {
                            b.upval_divisors[b.upval_divisor_count] = field;
                            b.upval_divisor_count += 1;
                        } else b.can_fault = true;
                    } else b.can_fault = true;
                }
                if (kind != if (fp) q.float else q.int) return false;
            },
        }
        return b.add(i.a, kind, true, false);
    }
    pub fn nilProbe(b: *const Bank, pc: u32) bool {
        const g = b.plan.graph;
        const i = g.p.code[pc];
        if (pc <= b.h + 1 or pc >= b.last or g.nodes[pc].leader or g.p.code[pc - 1].op != .get_index) return false;
        const slot = g.p.code[pc - 1].a;
        return switch (i.op) {
            .jmp_if_true, .jmp_if_false, .jmp_if_not_nil => slot == i.a,
            .jeq_p => slot == i.b and bc.cmpConstant(i, g.p).?.isNil(),
            else => false,
        };
    }
    // Only reuse a register after its last possible use on every CFG
    // edge. Include dead writes: their instructions still clobber a home.
    fn reuseTemps(b: *Bank) void {
        if (b.nx == 5) return;
        for (b.arrays[0..b.used]) |arr| if (arr.store) |pc| if (b.plan.info[pc].counter != null) return;
        const g = b.plan.graph;
        var live: [gp.len]u512 = @splat(0);
        var available: [gp.len]bool = @splat(false);
        for (b.homes[0..b.count]) |s| {
            if (!b.scratch(s.slot) or s.loc.xmm or s.kind != q.int) continue;
            for (gp, 0..) |r, j| if (r == s.loc.r) {
                available[j] = true;
            };
        }
        // First-fit in definition order. If coloring fails retain the
        // original distinct homes rather than publishing a partial map.
        var colors: [32]Loc = undefined;
        for (b.homes[0..b.count], 0..) |s, pos| {
            colors[pos] = s.loc;
            if (!b.scratch(s.slot) or s.kind != q.int) continue;
            var mask: u512 = 0;
            for (b.h + 1..b.last) |pc| {
                const pos_in = (pc - b.h - 1) * 2;
                const i = g.p.code[pc];
                // Table-handle moves and folded address temporaries do not
                // occupy a bank home. Their bytecode liveness would create
                // false interference with later scalar uses of those slots.
                if ((i.op == .move and b.plan.values[g.nodes[pc].b].sites != 0) or b.displacement(@intCast(pc + 1)) != null) continue;
                if (g.p.reg_live.liveIn(@intCast(pc), s.slot) and !(i.op == .get_index and (i.b == s.slot or (i.c == s.slot and b.displacement(@intCast(pc)) != null)))) mask |= @as(u512, 1) << @intCast(pos_in);
                // Sources die before the destination is assigned. A dead
                // write still conflicts with every live-through payload.
                if (g.nodes[pc].out != 0 and (i.a == s.slot or g.p.reg_live.liveIn(@intCast(pc + 1), s.slot))) mask |= @as(u512, 1) << @intCast(pos_in + 1);
            }
            for (gp, 0..) |r, j| {
                if (!available[j] or live[j] & mask != 0) continue;
                live[j] |= mask;
                colors[pos] = .{ .r = r };
                break;
            } else if (!s.loc.xmm) return;
        }
        for (b.homes[0..b.count], 0..) |*s, j| s.loc = colors[j];
    }
    fn sameEntryRole(plan: *const q.Plan, h: u32, role: Id, distinct_role: Id) bool {
        if (distinct_role == 0) return false;
        const g = plan.graph;
        const want = g.reps[distinct_role];
        if (role == want) return true;
        for (g.nodes[h + 1].args) |arg| {
            if (g.reps[arg.id] != role or arg.inputs.len < 2 or arg.inputs[0].pred != h) continue;
            if (g.reps[arg.inputs[0].id] != want) continue;
            for (arg.inputs[1..]) |e| {
                if (g.reps[e.id] != role) break;
            } else return true;
        }
        return false;
    }
    pub fn select(plan: *q.Plan, h: u32) ?Bank {
        const g = plan.graph;
        const p = g.p;
        const loop = p.code[h];
        const head = g.nodes[h];
        const last = h + 1 + @as(u32, @intCast(loop.aux));
        if (!p.dom.reachable(last) or last - h > 257 or g.nodes[h + 1].args.len > 64) return null;
        var b = Bank{ .plan = plan, .h = h, .last = last, .index = loop.a + 3, .kind = if (plan.values[head.out].mask == q.float) q.float else q.int, .step = plan.values[head.c].exact };
        for (h + 1..last) |k| {
            const i = p.code[k];
            const n = g.nodes[k];
            if (!p.dom.reachable(@intCast(k)) or n.owner != h or n.out != 0 and i.a == b.index) return null;
            if (i.op == .get_index or i.op == .set_index) if (!b.memory(@intCast(k))) return null;
            if (i.op == .jmp or bc.condBranchOf(i, k) != null) b.branch = true;
        }
        for (g.nodes[h + 1].args) |arg| {
            if (arg.reg >= loop.a or plan.values[arg.id].sites != 0 or arg.inputs.len != 2 or g.reps[arg.inputs[1].id] == g.reps[arg.id]) continue;
            if (plan.values[arg.id].mask & q.nil != 0) {
                // No carried use of an optional payload before its first write.
                if (arg.inputs[1].pred != last) return null;
                const def = g.defs[g.reps[arg.inputs[1].id]] orelse return null;
                if (def <= h or def >= last or p.code[def].op != .get_index or p.code[def].a != arg.reg or !p.dom.dominates(def, last)) return null;
                continue;
            }
            if (!b.use(arg.reg, arg.id)) return null;
        }
        for (h + 1..last) |k| {
            // A temporary merging incompatible numeric tags cannot be read
            // through either constituent bank without a runtime tag.
            for (g.nodes[k].args) |arg| if (b.scratch(arg.reg) and plan.values[arg.id].mask == q.number and g.defs[g.reps[arg.id]] == null and !b.defaults.accept(&b, arg)) return null;
        }
        for (h + 1..last) |k| {
            if (!b.check(@intCast(k))) return null;
        }

        for (b.homes[0..b.count]) |*s| if (s.dirty and s.divisor) {
            s.divisor = false;
            b.can_fault = true;
        };
        for (b.arrays[0..b.used]) |arr| if (arr.store) |pc| {
            if (b.can_fault and plan.info[pc].counter == null) return null;
            for (b.arrays[0..b.used]) |other| if (other.role != arr.role and arr.sites & other.sites != 0 and !sameEntryRole(plan, h, other.role, plan.info[pc].distinct_role)) return null;
            if (plan.info[pc].counter != null and (b.used != 1 or b.kind != q.int or b.step == null)) return null;
        };
        // Prefer integer accumulators over single-use delayed payloads.
        // Their repeated updates otherwise cross the GP/XMM boundary twice
        // per use. Swap homes only after selection, before emitting any use.
        for (b.homes[0..b.count]) |*s| {
            if (!s.loc.xmm or s.kind != q.int or !b.scratch(s.slot)) continue;
            var writes: usize = 0;
            for (h + 1..last) |k| if (g.nodes[k].out != 0 and p.code[k].a == s.slot) {
                writes += 1;
            };
            if (writes < 2) continue;
            for (b.optional[0..b.optionals]) |probe| {
                const other = for (b.homes[0..b.count]) |*candidate| {
                    if (candidate.slot == probe.slot and candidate.kind == q.int) break candidate;
                } else continue;
                if (other.loc.xmm or other.kind != q.int or !b.scratch(probe.slot)) continue;
                const tmp = other.loc;
                other.loc = s.loc;
                s.loc = tmp;
                break;
            }
        }
        if (!b.branch) for (h + 1..last) |k| {
            if (b.pairs[k - h] != .none) continue;
            const f = bc.arithFormOf(p.code[k].op) orelse continue;
            if (f.base == .mod or f.base == .idiv) @import("dense_loop_ops.zig").pair(&b, @intCast(k));
        };
        b.reuseTemps();
        b.stream = @import("dense_loop_stream.zig").Stream.select(&b);
        return b;
    }
};
