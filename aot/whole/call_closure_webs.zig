//! Per-proto register live-range web partitioning (Union-Find over CFG + `reg_live`).
//! Eliminates register-reuse type pollution (e.g. a temp register holding `int`
//! early in a function and a `table` or `closure` later) while guaranteeing that
//! every CFG path through a single live value uses one consistent representation.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const successors = @import("../../src/bc_liveness.zig").successors;
const cfg = @import("call_closure_cfg.zig");

pub const no_web: u32 = std.math.maxInt(u32);
pub const max_webs_per_proto: usize = 8192;

pub const WebMap = struct {
    num_regs: u16,
    code_len: u32,
    num_webs: u32,
    /// `read_web[pc * num_regs + r]`: web ID of register `r` read BEFORE `pc` executes (`no_web` if dead/unreached).
    read_web: []u32,
    /// `write_web[pc]`: web ID of primary destination `ins.a` written BY `pc` (`no_web` if dead/unused).
    write_web: []u32,
    /// For multi-write ops (`call`, `for_prep`), look up `writeWebAt(pc, reg)` via `read_web[succ * num_regs + reg]`.
    /// Also for each parameter `0..num_params-1`: entry web ID at pc 0.
    param_web: []u32,
    /// For each web `0..num_webs-1`: which register it belongs to.
    web_reg: []u16,

    pub fn readOf(self: *const WebMap, pc: usize, reg: u16) u32 {
        return self.read_web[pc * self.num_regs + reg];
    }

    pub fn writeOf(self: *const WebMap, proto: *const bc.Proto, pc: usize, reg: u16) u32 {
        if (reg == proto.code[pc].a and self.write_web[pc] != no_web) {
            return self.write_web[pc];
        }
        // Check reachable successors where `reg` is live-in.
        for (successors(proto.code[pc], @intCast(pc), proto.code.len)) |s_opt| {
            const s = s_opt orelse continue;
            if (!proto.dom.reachable(s)) continue;
            const w = self.read_web[@as(usize, s) * self.num_regs + reg];
            if (w != no_web) return w;
        }
        return no_web;
    }

    /// Return the exact lexical web of register `reg` captured by the `closure` instruction at `cpc`.
    pub fn webAtClosure(self: *const WebMap, proto: *const bc.Proto, cpc: usize, reg: u16) u32 {
        const rw = self.read_web[cpc * self.num_regs + reg];
        if (rw != no_web) return rw;
        if (proto.code[cpc].a == reg) {
            const ww = self.write_web[cpc];
            if (ww != no_web) return ww;
            return self.writeOf(proto, cpc, reg);
        }
        return no_web;
    }
};

fn ufFind(parent: []u32, x: u32) u32 {
    var cur = x;
    while (parent[cur] != cur) {
        parent[cur] = parent[parent[cur]];
        cur = parent[cur];
    }
    return cur;
}

fn ufUnion(parent: []u32, a: u32, b: u32) void {
    const ra = ufFind(parent, a);
    const rb = ufFind(parent, b);
    if (ra != rb) parent[rb] = ra;
}

/// Does instruction `ins` unconditionally overwrite register `r` (killing any prior value)?
pub fn insWritesReg(ins: bc.Instr, r: u16) bool {
    return switch (ins.op) {
        .load_nil,
        .load_bool,
        .load_int,
        .load_const,
        .move,
        .get_global,
        .new_table,
        .get_field,
        .get_index,
        .get_index2,
        .len,
        .closure,
        .get_upval,
        .neg,
        .not,
        .bnot,
        .add,
        .sub,
        .mul,
        .div,
        .idiv,
        .mod,
        .band,
        .bor,
        .bxor,
        .shl,
        .shr,
        .sar,
        .add_rk,
        .sub_rk,
        .mul_rk,
        .div_rk,
        .idiv_rk,
        .mod_rk,
        .add_kr,
        .sub_kr,
        .mul_kr,
        .div_kr,
        .idiv_kr,
        .mod_kr,
        .band_rk,
        .bor_rk,
        .bxor_rk,
        .shl_rk,
        .shr_rk,
        .eq,
        .ne,
        .lt,
        .le,
        .gt,
        .ge,
        .eq_p,
        .ne_p,
        .eq_s,
        .ne_s,
        .eq_n,
        .ne_n,
        => ins.a == r,
        .for_prep => r == ins.a or r == ins.a + 3,
        .for_loop => r == ins.a or r == ins.a + 3,
        .call => blk: {
            if (ins.c == bc.all_results) break :blk r >= ins.a;
            break :blk r >= ins.a and r < ins.a + ins.c;
        },
        else => false,
    };
}

/// Build `WebMap` for proto `p`. Lexical `close_upvalues a` (`a <= r`) acts as a strict
/// lifetime barrier for register `r` so sibling `do ... end` blocks and loops that reuse
/// the same bytecode register slot stay in completely distinct webs.
pub fn build(mem: std.mem.Allocator, p: *const bc.Proto) cfg.Error!WebMap {
    const nr = p.num_registers;
    const clen = p.code.len;
    if (nr == 0 or clen == 0) {
        return .{
            .num_regs = nr,
            .code_len = @intCast(clen),
            .num_webs = 0,
            .read_web = &.{},
            .write_web = &.{},
            .param_web = &.{},
            .web_reg = &.{},
        };
    }
    const total_nodes: usize = clen * nr;
    if (total_nodes > 262144) return error.Outside;

    const read_web = try mem.alloc(u32, total_nodes);
    @memset(read_web, no_web);
    const write_web = try mem.alloc(u32, clen);
    @memset(write_web, no_web);
    const param_web = try mem.alloc(u32, p.num_params);
    @memset(param_web, no_web);

    const uf = try mem.alloc(u32, clen);
    const active = try mem.alloc(bool, clen);
    const root_to_web = try mem.alloc(u32, clen);
    var web_reg_list: std.ArrayList(u16) = .empty;

    const visited = try mem.alloc(bool, clen);
    const pin_write_anchor = try mem.alloc(u32, clen);
    const queue = try mem.alloc(u32, clen);

    for (0..nr) |ru| {
        const r: u16 = @intCast(ru);

        for (0..clen) |pc| {
            uf[pc] = @intCast(pc);
            active[pc] = false;
            root_to_web[pc] = no_web;
            pin_write_anchor[pc] = no_web;
        }

        // Exact per-register backward liveness, stopping at writes AND `close_upvalues a` (`a <= r`)
        // so sibling lexical blocks reusing register `r` never leak liveness into one another.
        if (p.dom.reachable(0) and r < p.num_params) active[0] = true;
        {
            var ch = true;
            while (ch) {
                ch = false;
                var pc: usize = clen;
                while (pc > 0) {
                    pc -= 1;
                    if (!p.dom.reachable(@intCast(pc))) continue;
                    const ins = p.code[pc];
                    const closes = (ins.op == .close_upvalues and ins.a <= r);
                    var live = active[pc] or insReadsReg(ins, r) or (closureCapturesReg(p, ins, r) and ins.a != r);
                    if (!live and !insWritesReg(ins, r) and !closes) {
                        for (successors(ins, @intCast(pc), clen)) |s_opt| {
                            const s = s_opt orelse continue;
                            if (p.dom.reachable(s) and active[s]) {
                                live = true;
                                break;
                            }
                        }
                    }
                    if (live and !active[pc]) {
                        active[pc] = true;
                        ch = true;
                    }
                }
            }
        }

        // Union across CFG edges, respecting `close_upvalues a` (`a <= r`) as a hard barrier.
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op == .close_upvalues and ins.a <= r) continue;
            const writes = insWritesReg(ins, r);
            if (!writes) {
                if (!active[pc]) continue;
                for (successors(ins, @intCast(pc), clen)) |s_opt| {
                    const s = s_opt orelse continue;
                    if (!p.dom.reachable(s) or !active[s]) continue;
                    ufUnion(uf, @intCast(pc), s);
                }
            } else {
                var first_s: ?u32 = null;
                for (successors(ins, @intCast(pc), clen)) |s_opt| {
                    const s = s_opt orelse continue;
                    if (!p.dom.reachable(s) or !active[s]) continue;
                    if (first_s) |fs| {
                        ufUnion(uf, fs, s);
                    } else {
                        first_s = s;
                    }
                }
                if (ins.op == .for_loop and r == ins.a) {
                    if (first_s) |fs| {
                        if (active[pc]) ufUnion(uf, @intCast(pc), fs);
                    }
                }
            }
        }

        // Run a SEPARATE forward BFS from each `closure` capturing `r`, stopping at
        // `close_upvalues a` (`a <= r`). This attaches all post-capture reads/reassignments
        // and sibling closures in the SAME lexical block to one web, while keeping sibling
        // `do ... end` blocks and loops completely isolated!
        for (p.code, 0..) |cins, cpc| {
            if (!p.dom.reachable(@intCast(cpc))) continue;
            if (!closureCapturesReg(p, cins, r)) continue;
            @memset(visited, false);
            var qh: usize = 0;
            var qt: usize = 0;
            visited[cpc] = true;
            queue[qt] = @intCast(cpc);
            qt += 1;

            var anchor: ?u32 = if (active[cpc]) @intCast(cpc) else null;
            while (qh < qt) {
                const cur = queue[qh];
                qh += 1;
                const ins = p.code[cur];
                if (active[cur]) {
                    if (anchor) |pa| {
                        ufUnion(uf, pa, cur);
                    } else {
                        anchor = cur;
                    }
                }
                if (insWritesReg(ins, r)) {
                    pin_write_anchor[cur] = anchor orelse @intCast(cpc);
                    for (successors(ins, cur, clen)) |s_opt| {
                        const s = s_opt orelse continue;
                        if (!p.dom.reachable(s)) continue;
                        if (active[s]) {
                            if (anchor) |pa| {
                                ufUnion(uf, pa, s);
                            } else {
                                anchor = s;
                            }
                            pin_write_anchor[cur] = anchor.?;
                        }
                    }
                }
                if (ins.op == .close_upvalues and ins.a <= r) continue;
                for (successors(ins, cur, clen)) |s_opt| {
                    const s = s_opt orelse continue;
                    if (!p.dom.reachable(s) or visited[s]) continue;
                    visited[s] = true;
                    queue[qt] = s;
                    qt += 1;
                }
            }
            // If a self-capturing `closure r, proto` (`cins.a == r`) had no active successor,
            // keep `pin_write_anchor[cpc]` set so it gets a dedicated web below.
            if (anchor) |pa| {
                if (cins.a == r) pin_write_anchor[cpc] = pa;
            }
        }

        // Assign dense web IDs for this register.
        for (0..clen) |pc| {
            if (!active[pc]) continue;
            const root = ufFind(uf, @intCast(pc));
            if (root_to_web[root] == no_web) {
                if (web_reg_list.items.len >= max_webs_per_proto) return error.Outside;
                root_to_web[root] = @intCast(web_reg_list.items.len);
                try web_reg_list.append(mem, r);
            }
            read_web[pc * nr + ru] = root_to_web[root];
        }
        if (ru < p.num_params and active[0]) {
            param_web[ru] = read_web[0 * nr + ru];
        }
        // Record `write_web[pc]` for instructions whose primary dest is `r` (`ins.a == r`).
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.a == r and insWritesReg(ins, r)) {
                var w: u32 = no_web;
                for (successors(ins, @intCast(pc), clen)) |s_opt| {
                    const s = s_opt orelse continue;
                    if (!p.dom.reachable(s)) continue;
                    const sw = read_web[@as(usize, s) * nr + ru];
                    if (sw != no_web) {
                        w = sw;
                        break;
                    }
                }
                if (w == no_web and pin_write_anchor[pc] != no_web) {
                    const anc = pin_write_anchor[pc];
                    if (active[anc]) {
                        w = read_web[@as(usize, anc) * nr + ru];
                    } else {
                        const root = ufFind(uf, anc);
                        if (root_to_web[root] == no_web) {
                            if (web_reg_list.items.len >= max_webs_per_proto) return error.Outside;
                            root_to_web[root] = @intCast(web_reg_list.items.len);
                            try web_reg_list.append(mem, r);
                        }
                        w = root_to_web[root];
                    }
                }
                write_web[pc] = w;
            }
        }
    }

    return .{
        .num_regs = nr,
        .code_len = @intCast(clen),
        .num_webs = @intCast(web_reg_list.items.len),
        .read_web = read_web,
        .write_web = write_web,
        .param_web = param_web,
        .web_reg = try web_reg_list.toOwnedSlice(mem),
    };
}

pub fn closureCapturesReg(p: *const bc.Proto, ins: bc.Instr, r: u16) bool {
    if (ins.op != .closure) return false;
    if (ins.b >= p.protos.len) return false;
    for (p.protos[ins.b].upvalues) |uv| {
        if (uv.in_stack and uv.index == r) return true;
    }
    return false;
}

pub fn insReadsReg(ins: bc.Instr, r: u16) bool {
    return switch (ins.op) {
        .move, .neg, .not, .bnot, .len, .get_field, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => ins.b == r,
        .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => ins.b == r,
        .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .jlt, .jle, .jgt, .jge, .jeq, .get_index, .get_index2 => ins.b == r or ins.c == r,
        .set_field => ins.a == r or ins.c == r,
        .set_index => ins.a == r or ins.b == r or ins.c == r,
        .set_list => ins.c == r or (if (ins.b == bc.all_results) r >= ins.a else (r >= ins.a and r < ins.a + ins.b)),
        .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .set_upval => ins.a == r,
        .for_prep, .for_loop => r >= ins.a and r <= ins.a + 2,
        .call => ins.a == r or (if (ins.b == bc.all_results) r >= ins.a + 1 else (r >= ins.a + 1 and r <= ins.a + ins.b)),
        .ret => if (ins.b == bc.all_results) r >= ins.a else (r >= ins.a and r < ins.a + ins.b),
        else => false,
    };
}
