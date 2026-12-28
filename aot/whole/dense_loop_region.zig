//! Preheader guards run after numeric classification, before effects. If a
//! lane assumption misses, enter the original tagged body without replay.
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const bank = @import("dense_loop_bank.zig");
const Bank = bank.Bank;
const ops = @import("dense_loop_ops.zig");
const alloc = @import("dense_alloc.zig");
const rt = @import("cli_print_rt.zig");
const Faults = @import("cli_arith_fault.zig").Faults;
const A = x.Assembler;
const L = x.Label;
const Growth = struct { cold: L, retry_store: L, pc: u32 };
fn loadArray(a: *A, b: *const Bank, arr: bank.Array) !void {
    try a.movRegMem(.rax, .rbp, b.plan.reg(arr.slot));
    try a.movRegMem(arr.data, .rax, alloc.data);
    if (arr.len) |r| {
        try a.movRegMem(r, .rax, if (arr.store != null) alloc.capacity else alloc.length);
        if (arr.store != null) try a.shrRegImm8(r, 3);
    }
}
fn enter(a: *A, ctx: *q.Context, b: *const Bank, l: alloc.Labels, oom: L) !void {
    const plan = b.plan;
    const base = plan.reg(b.index - 3);
    for (b.arrays[0..b.used]) |arr| if (arr.store) |pc| {
        if (!plan.info[pc].exact or ctx.sites[@ctz(arr.sites)].scratch != 0) continue;
        try a.movRegMem(.rdi, .rbp, plan.reg(arr.slot));
        try a.movRegMem(.rsi, .rbp, base + 16);
        try rt.call(a, l.exact);
        try a.movRegImm32(.r11, plan.info[pc].line);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ne, oom);
    };
    // The stream ABI owns these registers. Only borrow after all allocation
    // checks; fault exits must restore these before flushing diagnostics.
    for (b.borrowed()) |r| try a.push(r);
    for (b.arrays[0..b.used]) |arr| try loadArray(a, b, arr);
    for (b.homes[0..b.count]) |s| {
        if (s.slot >= b.index - 3 or b.scratch(s.slot)) continue;
        if (s.loc.xmm) try a.movsdRegMem(s.loc.r, .rbp, plan.reg(s.slot)) else try a.movRegMem(s.loc.r, .rbp, plan.reg(s.slot));
    }
    if (b.kind == q.int) {
        try a.movRegMem(.rbx, .rbp, base);
        try a.movRegMem(.r12, .rbp, base + 16);
        if (b.step == null) try a.movRegMem(.rdi, .rbp, base + 32);
    } else {
        try a.movsdRegMem(x.xmm2, .rbp, base);
        try a.movsdRegMem(x.xmm3, .rbp, base + 16);
        try a.movsdRegMem(x.xmm4, .rbp, base + 32);
    }
}
fn finish(a: *A, b: *const Bank) !void {
    const plan = b.plan;
    for (b.homes[0..b.count]) |s| {
        if (s.slot >= b.index - 3 or b.scratch(s.slot) or !s.dirty) continue;
        const slot = plan.reg(s.slot);
        if (s.loc.xmm) try a.movsdMemReg(.rbp, slot, s.loc.r) else try a.movMemReg(.rbp, slot, s.loc.r);
        for (b.optional[0..b.optionals]) |item| {
            if (item.slot != s.slot) continue;
            const tag = x.Reg.rax;
            try a.xorRegReg(tag, tag);
            try a.testRegImm32(b.absent.?, item.bit);
            try a.setcc(.e, tag);
            if (s.kind == q.float) try a.addRegReg(tag, tag);
            try a.movMemReg(.rbp, slot + 8, tag);
            break;
        } else try a.movMemImm32(.rbp, slot + 8, if (s.kind == q.int) 1 else 2);
    }
    for (b.arrays[0..b.used]) |arr| if (arr.store) |pc| {
        const index = if (plan.info[pc].counter) |slot| try b.loc(slot).read(a, .rdx) else x.Reg.r12;
        try a.movRegMem(.rax, .rbp, plan.reg(arr.slot));
        const keep = try a.label();
        try a.cmpRegMem(index, .rax, alloc.length);
        try a.jcc(.be, keep);
        try a.movMemReg(.rax, alloc.length, index);
        a.bind(keep);
    };
}
fn grow(a: *A, b: *const Bank, growth: Growth, l: alloc.Labels, oom: L) !void {
    const pc = growth.pc;
    const plan = b.plan;
    const arr = b.array(plan.graph.nodes[pc].a);
    a.bind(growth.cold);
    // The mapper preserves the induction pair and the entire XMM bank.
    for (b.homes[0..b.count]) |s| if (!s.loc.xmm) try a.push(s.loc.r);
    if (b.step == null) try a.push(.rdi);
    const index = try b.loc(plan.info[pc].counter.?).read(a, .rax);
    try a.movRegReg(.rsi, index);
    try a.movRegMem(.rdi, .rbp, plan.reg(arr.slot));
    try rt.call(a, l.grow);
    try a.cmpRegImm32(.rax, 0);
    if (b.step == null) try a.pop(.rdi);
    var j = b.count;
    while (j > 0) {
        j -= 1;
        const s = b.homes[j];
        if (!s.loc.xmm) try a.pop(s.loc.r);
    }
    // POP preserves flags. Unwind the temporary saves before the stream
    // registers, and only set the diagnostic line after restoring r11.
    const ok = try a.label();
    try a.jcc(.e, ok);
    try b.restore(a);
    try a.movRegImm32(.r11, plan.info[pc].line);
    try a.jmp(oom);
    a.bind(ok);
    try loadArray(a, b, arr.*);
    try a.jmp(growth.retry_store);
}
fn loadWord(a: *A, dst: bank.Loc, data: x.Reg, idx: x.Reg, disp: i32, fp: bool) !void {
    if (fp) {
        const tmp = if (dst.xmm) dst.r else x.xmm0;
        try a.movsdRegMemSib(tmp, data, idx, disp);
        return dst.putFp(a, tmp);
    }
    const r = if (dst.xmm) x.Reg.rax else dst.r;
    try a.loadRegMemSib(r, data, idx, 8, false, disp);
    try dst.put(a, r);
}
fn loop(a: *A, b: *const Bank, faults: *Faults, done: L, up: bool, growth: *?Growth) !void {
    const start = try a.label();
    try @import("dense_loop_lanes.zig").emit(a, b, up);
    a.bind(start);
    if (interior(b)) |span| {
        const cold = try a.label();
        if (b.step == null) {
            try a.cmpRegImm32(.rdi, if (up) 1 else -1);
            try a.jcc(.ne, cold);
        }
        // (index + low - 1) <= len - width, checked in the unsigned
        // domain. A short array cannot even contain the whole interval.
        try a.movRegReg(.rax, span.len);
        try a.subRegImm32(.rax, span.high - span.low + 1);
        try a.jcc(.b, cold);
        try a.movRegReg(.rdx, .rbx);
        if (span.low != 1) try a.addRegImm32(.rdx, span.low - 1);
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.a, cold);
        var fast = b.*;
        const g = b.plan.graph;
        for (b.h + 1..b.last) |k| if (g.p.code[k].op == .get_index) {
            fast.proven[k - b.h] = true;
        };
        // The checked path handles both boundary bands. On first entry to
        // the interior, clamp the latch once and seed from current memory.
        const base = b.plan.reg(b.index - 3);
        const hot = try a.label();
        const tail = try a.label();
        if (up) {
            try a.movRegReg(.rax, span.len);
            if (span.high != 0) try a.subRegImm32(.rax, span.high);
        } else try a.movRegImm64(.rax, 1 - span.low);
        try a.cmpRegReg(.r12, .rax);
        try a.cmovccRegReg(if (up) .g else .l, .r12, .rax);
        try fast.stream.seed(a, &fast, span.len);
        if (fast.stream.history[1] == null) if (b.absent) |mask| {
            candidates: for (fast.homes[0..fast.count]) |*home| {
                if (!b.scratch(home.slot) or !home.loc.xmm or home.kind != q.int) continue;
                if (g.p.reg_live.liveIn(b.last, home.slot)) continue;
                for (b.optional[0..b.optionals]) |item| if (item.slot == home.slot) continue :candidates;
                home.loc = .{ .r = mask };
                break;
            }
        };
        fast.optionals = 0;
        fast.absent = null;
        a.bind(hot);
        try body(a, &fast, faults, tail, up, growth, hot);
        a.bind(tail);
        try a.movRegMem(.r12, .rbp, base + 16);
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(if (up) .g else .l, done);
        if (fast.stream.history[0] != null) {
            const arr = b.array(g.nodes[fast.stream.history[0].?].b);
            try a.movRegMem(.rax, .rbp, b.plan.reg(arr.slot));
            try a.movRegMem(span.len, .rax, alloc.length);
        }
        a.bind(cold);
    }
    try body(a, b, faults, done, up, growth, start);
}
const Span = struct { len: x.Reg, low: i32, high: i32 };
fn interior(b: *const Bank) ?Span {
    if (b.kind != q.int or (b.step != null and b.step != 1 and b.step != -1) or b.last - b.h > 128) return null;
    for (b.arrays[0..b.used]) |arr| if (arr.store) |pc| if (b.plan.info[pc].counter != null) return null;
    const g = b.plan.graph;
    var span: ?Span = null;
    var probes: usize = 0;
    for (b.h + 1..b.last) |k| {
        const pc: u32 = @intCast(k);
        const i = g.p.code[k];
        // Break edges must jump directly to the real exit, never the tail.
        if (i.op == .jmp and k + 1 + @as(usize, @intCast(i.aux)) > b.last) return null;
        if (bc.condBranchOf(i, k)) |br| if (br.target > b.last) return null;
        if (i.op != .get_index or b.present(pc)) continue;
        if (!b.scratch(i.a)) return null;
        probes += 1;
        const len = b.array(g.nodes[k].b).len orelse return null;
        const d = b.displacement(pc) orelse if (i.c == b.index) @as(i32, 0) else return null;
        if (span) |*s| {
            if (s.len != len) return null;
            s.low = @min(s.low, d);
            s.high = @max(s.high, d);
        } else span = .{ .len = len, .low = d, .high = d };
    }
    return if (probes >= 2) span else null;
}
fn body(a: *A, b: *const Bank, faults: *Faults, done: L, up: bool, growth: *?Growth, start: L) !void {
    const plan = b.plan;
    const g = plan.graph;
    const p = g.p;
    var labels: [258]L = undefined;
    const Missing = struct { cold: L, resume_at: L, bit: i32 };
    var misses: [16]Missing = undefined;
    var count: usize = 0;
    var defaults: [16]u32 = undefined;
    var outlined: usize = 0;
    if (b.absent) |mask| try a.xorRegReg(mask, mask);
    if (b.branch) {
        for (labels[0 .. b.last - b.h]) |*label| label.* = try a.label();
        labels[b.last - b.h] = done;
    }
    var skip_to: usize = 0;
    for (b.h + 1..b.last) |k| {
        const pc: u32 = @intCast(k);
        const i = p.code[k];
        const n = g.nodes[k];
        if (outlined != 0 and defaults[outlined - 1] == k) continue;
        if (b.branch) a.bind(labels[k - b.h - 1]);
        if (k < skip_to) continue;
        if (i.op == .jmp) {
            if (i.aux != 0) try a.jmp(labels[k - b.h + @as(usize, @intCast(i.aux))]);
            continue;
        }
        if (bc.condBranchOf(i, k)) |branch| {
            const target = labels[@as(usize, @intCast(branch.target)) - b.h - 1];
            if (b.probeSource(pc)) |d| {
                const on_nil = branch.on_true == (branch.cond == .compare);
                if (b.presence(d)) |flag| {
                    try a.testRegImm32(b.absent.?, flag);
                    try a.jcc(if (on_nil) .ne else .e, target);
                } else if (b.present(d) and !on_nil) {
                    const end: usize = @intCast(branch.target);
                    if (end > b.last) {
                        try a.jmp(target);
                        continue;
                    }
                    // Elide the skipped fallback only when no other edge
                    // can enter it. Labels at the join remain bound.
                    for (k + 1..end) |j| {
                        if (g.nodes[j].leader and (j != k + 1 or g.nodes[j].preds != 1)) {
                            try a.jmp(target);
                            break;
                        }
                    } else skip_to = end;
                }
            } else try ops.branch(a, b, pc, branch.on_true, target);
            continue;
        }
        if (i.op == .get_global or i.op == .get_field or (i.op == .move and plan.values[n.b].sites != 0)) continue;
        if (b.displacement(pc + 1) != null) continue;
        if (i.op == .get_index) {
            const arr = b.array(n.b);
            const delta = b.displacement(pc);
            const idx = if (delta != null) x.Reg.rbx else try b.typed(i.c, n.c).read(a, .rcx);
            const shift = (delta orelse 0) - 1;
            const dst = b.typed(i.a, n.out);
            if (b.stream.history[0] == pc) {
                try dst.put(a, b.stream.words[0]);
            } else if (b.stream.history[1] == pc) {
                try dst.put(a, b.stream.words[1]);
            } else if (b.stream.forwarded == pc) {
                try dst.putFp(a, x.xmm2);
            } else if (b.presence(pc)) |flag| {
                const absent = try a.label();
                try a.movRegReg(.rdx, idx);
                if (shift != 0) try a.addRegImm32(.rdx, shift);
                try a.cmpRegReg(.rdx, arr.len.?);
                const cold = try a.label();
                misses[count] = .{ .cold = cold, .resume_at = absent, .bit = flag };
                count += 1;
                try a.jcc(.ae, cold);
                try loadWord(a, dst, arr.data, idx, shift * 8, plan.values[n.out].mask & q.float != 0);
                a.bind(absent);
            } else if (!b.present(pc)) {
                const br = bc.condBranchOf(p.code[k + 1], k + 1).?;
                try a.movRegReg(.rdx, idx);
                if (shift != 0) try a.addRegImm32(.rdx, shift);
                try a.cmpRegReg(.rdx, arr.len.?);
                const target_on_nil = br.on_true == (br.cond == .compare);
                try a.jcc(.ae, if (target_on_nil) labels[@as(usize, @intCast(br.target)) - b.h - 1] else labels[k + 1 - b.h]);
                try loadWord(a, dst, arr.data, idx, shift * 8, plan.values[n.out].mask & q.float != 0);
                if (!target_on_nil) {
                    // A single fallback instruction can sit on the cold edge.
                    // The successful probe falls through into its join.
                    const fallback = pc + 2;
                    if (br.target == fallback + 1 and fallback < b.last and outlined < defaults.len and g.nodes[fallback].preds == 1 and switch (p.code[fallback].op) {
                        .load_int, .load_const => true,
                        .get_index => b.present(fallback),
                        else => false,
                    }) {
                        defaults[outlined] = fallback;
                        outlined += 1;
                    } else try a.jmp(labels[@as(usize, @intCast(br.target)) - b.h - 1]);
                }
            } else {
                try loadWord(a, dst, arr.data, idx, shift * 8, plan.values[n.out].mask & q.float != 0);
            }
        } else if (i.op == .set_index) {
            const arr = b.array(n.a);
            if (plan.info[k].counter != null) {
                growth.* = .{ .cold = try a.label(), .retry_store = try a.label(), .pc = pc };
                try a.cmpRegReg(try b.typed(i.b, n.b).read(a, .rcx), arr.len.?);
                try a.jcc(.a, growth.*.?.cold);
                a.bind(growth.*.?.retry_store);
            }
            const idx = try b.typed(i.b, n.b).read(a, .rcx);
            const value = b.typed(i.c, n.c);
            if (b.typeOf(n.c) == q.float) {
                const r = try value.fp(a, x.xmm0, false);
                if (b.stream.forwarded != null) try a.movapsRegReg(x.xmm2, r);
                try a.movsdMemSibReg(arr.data, idx, -8, r);
            } else {
                const r = try value.read(a, .rax);
                try b.stream.carry(a, r);
                try a.storeMemSibReg(arr.data, idx, 8, -8, r);
            }
        } else if (try ops.subtotal(a, b, pc)) |end| {
            skip_to = end;
        } else try ops.arithmetic(a, b, pc, faults);
    }
    if (b.branch) a.bind(labels[b.last - b.h - 1]);
    try latch(a, b, done, up, start);
    if (count != 0 or outlined != 0) {
        for (misses[0..count]) |m| {
            a.bind(m.cold);
            try a.orRegImm32(b.absent.?, m.bit);
            try a.jmp(m.resume_at);
        }
        for (defaults[0..outlined]) |pc| {
            a.bind(labels[pc - b.h - 1]);
            const i = p.code[pc];
            const n = g.nodes[pc];
            if (i.op == .get_index) {
                const idx = try b.typed(i.c, n.c).read(a, .rcx);
                try loadWord(a, b.typed(i.a, n.out), b.array(n.b).data, idx, -8, plan.values[n.out].mask & q.float != 0);
            } else try ops.arithmetic(a, b, pc, faults);
            try a.jmp(labels[pc - b.h]);
        }
    }
}
fn latch(a: *A, b: *const Bank, done: L, up: bool, start: L) !void {
    const base = b.plan.reg(b.index - 3);
    if (b.kind == q.float) {
        try a.addsdRegReg(x.xmm2, x.xmm4);
        try a.ucomisdRegReg(if (up) x.xmm3 else x.xmm2, if (up) x.xmm2 else x.xmm3);
        try a.jcc(.a, start);
        try a.jcc(.b, done);
        try a.cmpQwordMemImm8(.rbp, base + 24, 0);
        try a.jcc(.e, start);
    } else {
        if (b.step) |step| {
            if (step == 1) try a.incReg(.rbx) else if (step >= -2147483648 and step <= 2147483647) try a.addRegImm32(.rbx, @intCast(step)) else try a.addRegMem(.rbx, .rbp, base + 32);
        } else try a.addRegReg(.rbx, .rdi);
        const unsigned = up and (b.plan.values[b.plan.graph.nodes[b.h].a].exact orelse -1) >= 0;
        if (!unsigned) try a.jcc(.o, done);
        try a.cmpRegReg(.rbx, .r12);
        try a.jcc(if (unsigned) .be else if (up) .le else .ge, start);
    }
    try a.jmp(done);
}
pub fn emit(a: *A, ctx: *q.Context, plan: *q.Plan, h: u32, l: alloc.Labels, oom: L, faults: *Faults, exit: L) !bool {
    const b = Bank.select(plan, h) orelse return false;
    const base = plan.reg(b.index - 3);
    const slow = try a.label();
    const done = try a.label();
    var guarded = false;
    if (plan.values[plan.graph.nodes[h].out].mask == q.number) {
        guarded = true;
        try a.cmpQwordMemImm8(.rbp, base + 8, 1);
        try a.jcc(.ne, slow);
    }
    for (b.homes[0..b.count]) |s| if (s.guard) {
        guarded = true;
        try a.cmpQwordMemImm8(.rbp, plan.reg(s.slot) + 8, if (s.kind == q.int) 1 else 2);
        try a.jcc(.ne, slow);
    };
    for (b.homes[0..b.count]) |s| if (s.divisor) {
        guarded = true;
        try a.cmpQwordMemImm8(.rbp, plan.reg(s.slot), 0);
        try a.jcc(.e, slow);
        try a.cmpQwordMemImm8(.rbp, plan.reg(s.slot), -1);
        try a.jcc(.e, slow);
    };
    for (b.upval_divisors[0..b.upval_divisor_count]) |field| {
        guarded = true;
        try a.cmpQwordMemImm8(.rbp, field, 0);
        try a.jcc(.e, slow);
        try a.cmpQwordMemImm8(.rbp, field, -1);
        try a.jcc(.e, slow);
    }
    // Bounds are classified and the first iteration is known reachable.
    // Check extrema before effects; overflow cannot wrap through a valid
    // small prefix. A miss runs the original tagged loads in source order.
    for (b.arrays[0..b.used]) |arr| if (arr.guard) |range| {
        guarded = true;
        if (b.step) |step| {
            const up = step > 0;
            try a.movRegMem(.rax, .rbp, base + @as(i32, if (up) 0 else 16));
            try a.cmpRegImm32(.rax, 1 - range.low);
            try a.jcc(.l, slow);
            try a.movRegMem(.rax, .rbp, base + @as(i32, if (up) 16 else 0));
            if (range.high != 0) {
                try a.addRegImm32(.rax, range.high);
                try a.jcc(.o, slow);
            }
            try a.movRegMem(.rcx, .rbp, plan.reg(arr.slot));
            try a.cmpRegMem(.rax, .rcx, alloc.length);
            try a.jcc(.a, slow);
        } else {
            try a.movRegMem(.rax, .rbp, base);
            try a.movRegMem(.rdx, .rbp, base + 16);
            try a.cmpQwordMemImm8(.rbp, base + 40, 0);
            try a.movRegReg(.rcx, .rax);
            try a.cmovccRegReg(.e, .rax, .rdx);
            try a.cmovccRegReg(.e, .rdx, .rcx);
            try a.cmpRegImm32(.rax, 1 - range.low);
            try a.jcc(.l, slow);
            if (range.high != 0) {
                try a.addRegImm32(.rdx, range.high);
                try a.jcc(.o, slow);
            }
            try a.movRegMem(.rcx, .rbp, plan.reg(arr.slot));
            try a.cmpRegMem(.rdx, .rcx, alloc.length);
            try a.jcc(.a, slow);
        }
    };
    try enter(a, ctx, &b, l, oom);
    try b.stream.enter(a, &b);
    var growth: ?Growth = null;
    if (b.kind == q.float or b.step == null) {
        const down = try a.label();
        try a.cmpQwordMemImm8(.rbp, base + 40, 0);
        try a.jcc(.e, down);
        try loop(a, &b, faults, done, true, &growth);
        a.bind(down);
        try loop(a, &b, faults, done, false, &growth);
    } else try loop(a, &b, faults, done, b.step.? > 0, &growth);
    if (growth) |cold| try grow(a, &b, cold, l, oom);
    a.bind(done);
    try finish(a, &b);
    try b.restore(a);
    try a.jmp(exit);
    a.bind(slow);
    return !guarded;
}
