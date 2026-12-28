//! Typed register operations. The admitted integer floor adjustment is
//! unnecessary for the positive-index/positive-divisor subdomain only.
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const bank = @import("dense_loop_bank.zig");
const Bank = bank.Bank;
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const Faults = @import("cli_arith_fault.zig").Faults;
// RDX survives integer moves and add/sub/mul. A matching second
// operation reads the other corrected result without moving the fault
// point. SSA identities, not physical registers, decide equality.
pub fn pair(b: *Bank, pc: u32) void {
    const g = b.plan.graph;
    const i = g.p.code[pc];
    const f = bc.arithFormOf(i.op).?;
    if (b.branch or f.shape == .kr or b.typeOf(g.nodes[pc].out) != q.int) return;
    if (f.shape == .rk) {
        const k = g.p.constants[i.c].asInt();
        if (k == 0 or k == -1 or (k > 0 and k & (k - 1) == 0 and k <= 0x80000000)) return;
    } else if (!b.guardedDivisor(pc)) return;
    var k = pc;
    for (0..8) |_| {
        k += 1;
        if (k >= b.last) return;
        const j = g.p.code[k];
        if (j.op == .move or j.op == .load_int) continue;
        const other = bc.arithFormOf(j.op) orelse return;
        if (b.typeOf(g.nodes[k].out) != q.int) return;
        if (other.base == .add or other.base == .sub or other.base == .mul) continue;
        const opposite: bc.OpCode = if (f.base == .mod) .idiv else .mod;
        if (other.shape != f.shape or other.base != opposite) return;
        if (g.nodes[k].b != g.nodes[pc].b) return;
        if (if (f.shape == .rk) j.c != i.c else g.nodes[k].c != g.nodes[pc].c) return;
        if (f.shape == .rr and !b.guardedDivisor(k)) return;
        b.pairs[pc - b.h] = .first;
        b.pairs[k - b.h] = .second;
        return;
    }
}
fn divide(a: *A, b: *const Bank, pc: u32, constant: ?i64, mod: bool, faults: *Faults) !void {
    const g = b.plan.graph;
    const i = g.p.code[pc];
    if (constant) |k| {
        if (k > 0 and k & (k - 1) == 0 and k <= 0x80000000) {
            if (mod) try a.andRegImm32(.rax, @intCast(k - 1)) else if (k != 1) try a.sarRegImm8(.rax, @intCast(@ctz(@as(u64, @intCast(k)))));
            return;
        }
    }
    const ready = try a.label();
    if ((constant == null or constant.? <= 0) and !b.guardedDivisor(pc)) {
        const ordinary = try a.label();
        try a.cmpRegImm32(.rcx, -1);
        try a.jcc(.ne, ordinary);
        if (mod) try a.xorRegReg(.rax, .rax) else try a.negReg(.rax);
        try a.jmp(ready);
        a.bind(ordinary);
        const valid = try a.label();
        try a.cmpRegImm32(.rcx, 0);
        try a.jcc(.ne, valid);
        try b.restore(a);
        try a.movRegImm32(.r11, b.plan.info[pc].line);
        try a.jmp(try faults.edge(a, .zero));
        a.bind(valid);
    }
    try a.cqo();
    try a.idivReg(.rcx);
    const first = b.plan.values[g.nodes[b.h].a].exact;
    const positive = constant != null and constant.? > 0 and i.b == b.index and first != null and first.? >= 0 and b.step != null and b.step.? > 0;
    if (b.pairs[pc - b.h] == .first) {
        if (!positive) {
            const corrected = try a.label();
            try a.cmpRegImm32(.rdx, 0);
            try a.jcc(.e, corrected);
            try a.xorRegReg(.rcx, .rdx);
            try a.jcc(.ns, corrected);
            try a.xorRegReg(.rcx, .rdx);
            try a.addRegReg(.rdx, .rcx);
            try a.subRegImm32(.rax, 1);
            a.bind(corrected);
        }
        if (mod) {
            try a.movRegReg(.rcx, .rax);
            try a.movRegReg(.rax, .rdx);
            try a.movRegReg(.rdx, .rcx);
        }
        a.bind(ready);
        return;
    }
    if (!positive and mod and constant != null and constant.? > 0) {
        // With a positive divisor, only negative remainders need repair.
        try a.movRegReg(.rax, .rdx);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.ns, ready);
        try a.addRegReg(.rax, .rcx);
        a.bind(ready);
        return;
    }
    if (mod) try a.movRegReg(.rax, .rdx);
    if (!positive) {
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, ready);
        try a.xorRegReg(.rdx, .rcx);
        try a.jcc(.ns, ready);
        if (mod) try a.addRegReg(.rax, .rcx) else try a.subRegImm32(.rax, 1);
    }
    a.bind(ready);
}
// A chain of wrapping add/sub operations can compute the right subtotal
// while its first operand is outstanding. No temporary may escape or be
// read twice. Emit only one final assignment, after all original reads.
pub fn subtotal(a: *A, b: *const Bank, pc: u32) !?u32 {
    const g = b.plan.graph;
    const p = g.p;
    const first = p.code[pc];
    if (first.op != .add or !b.scratch(first.a) or pc + 2 >= b.last) return null;
    var end = pc;
    while (end < b.last and end < pc + 8) : (end += 1) {
        const i = p.code[end];
        const n = g.nodes[end];
        if ((i.op != .add and i.op != .sub) or b.typeOf(n.out) != q.int or b.typeOf(n.b) != q.int or b.typeOf(n.c) != q.int) break;
        if (end != pc) {
            const prior = p.code[end - 1].a;
            if (g.nodes[end].leader or !b.scratch(prior) or i.b != prior or i.c == prior or n.b != g.nodes[end - 1].out) break;
            if (i.a != prior and p.reg_live.liveIn(end + 1, prior)) break;
        }
    }
    if (end - pc < 3) return null;
    const rhs = try b.typed(first.c, g.nodes[pc].c).read(a, .rax);
    if (rhs != .rax) try a.movRegReg(.rax, rhs);
    for (pc + 1..end) |k| {
        const i = p.code[k];
        const r = try b.typed(i.c, g.nodes[k].c).read(a, .rcx);
        if (i.op == .add) try a.addRegReg(.rax, r) else try a.subRegReg(.rax, r);
    }
    try a.addRegReg(.rax, try b.typed(first.b, g.nodes[pc].b).read(a, .rcx));
    try b.typed(p.code[end - 1].a, g.nodes[end - 1].out).put(a, .rax);
    return end;
}
fn fpConstant(a: *A, val: @import("../../src/value.zig").Value, dst: x.Reg) !void {
    const v: f64 = if (val.isInt()) @floatFromInt(val.asInt()) else val.asFloat();
    try a.movRegImm64(.rax, @bitCast(v));
    try a.movqXmmReg(dst, .rax);
}
pub fn arithmetic(a: *A, b: *const Bank, pc: u32, faults: *Faults) !void {
    const g = b.plan.graph;
    const i = g.p.code[pc];
    const n = g.nodes[pc];
    const dst = b.typed(i.a, n.out);
    if (i.op == .call) {
        const input = b.typed(i.a + 1, n.tail[0]);
        if (b.typeOf(n.tail[0]) == q.int) return dst.put(a, try input.read(a, .rax));
        const r = try input.fp(a, x.xmm0, false);
        if (r != x.xmm0) try a.movapsRegReg(x.xmm0, r);
        try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 });
        try a.cvttsd2siRegReg(.rax, x.xmm0);
        return dst.put(a, .rax);
    }
    if (i.op == .get_upval) {
        if (b.plan.values[n.out].exact) |bits| {
            if (!dst.xmm and bits == 0) return a.xorRegReg(dst.r, dst.r);
            try a.movRegImm64(.rax, bits);
            return dst.put(a, .rax);
        }
        const field = b.plan.info[pc].field;
        if (b.typeOf(n.out) == q.float) {
            const r = if (dst.xmm) dst.r else x.xmm0;
            try a.movsdRegMem(r, .rbp, field);
            return dst.putFp(a, r);
        }
        const r = if (dst.xmm) x.Reg.rax else dst.r;
        try a.movRegMem(r, .rbp, field);
        return dst.put(a, r);
    }
    if (i.op == .load_int or i.op == .load_const) {
        const bits: i64 = if (i.op == .load_int and b.defaults.contains(g.reps[n.out])) @bitCast(@as(f64, @floatFromInt(i.aux))) else if (i.op == .load_int) i.aux else if (g.p.constants[i.b].isInt()) g.p.constants[i.b].asInt() else @bitCast(g.p.constants[i.b].asFloat());
        if (!dst.xmm and bits == 0) return a.xorRegReg(dst.r, dst.r);
        try a.movRegImm64(.rax, bits);
        return dst.put(a, .rax);
    }
    const left = b.typed(i.b, n.b);
    if (i.op == .move) {
        if (left.xmm) return dst.putFp(a, left.r);
        return dst.put(a, left.r);
    }
    if (i.op == .neg) {
        const r = try left.read(a, .rax);
        if (r != .rax) try a.movRegReg(.rax, r);
        if (b.typeOf(n.b) == q.int) try a.negReg(.rax) else try rt.raw(a, &.{ 0x48, 0x0f, 0xba, 0xf8, 63 });
        return dst.put(a, .rax);
    }
    const f = bc.arithFormOf(i.op).?;
    if (b.typeOf(n.out) == q.float) {
        const l = try left.fp(a, x.xmm0, b.typeOf(n.b) == q.int);
        if (l != x.xmm0 and f.shape != .kr) try a.movapsRegReg(x.xmm0, l);
        var rhs = x.xmm1;
        if (f.shape == .rr) rhs = try b.typed(i.c, n.c).fp(a, x.xmm1, b.typeOf(n.c) == q.int) else if (f.shape == .kr) {
            rhs = l;
            if (l == x.xmm0) {
                try a.movapsRegReg(x.xmm1, l);
                rhs = x.xmm1;
            }
            if (b.stream.cached(@import("dense_loop_stream.zig").bits(g.p.constants[i.c]))) |r| try a.movapsRegReg(x.xmm0, r) else try fpConstant(a, g.p.constants[i.c], x.xmm0);
        } else if (b.stream.cached(@import("dense_loop_stream.zig").bits(g.p.constants[i.c]))) |r| {
            rhs = r;
        } else try fpConstant(a, g.p.constants[i.c], x.xmm1);
        switch (f.base) {
            .add => try a.addsdRegReg(x.xmm0, rhs),
            .sub => try a.subsdRegReg(x.xmm0, rhs),
            .mul => try a.mulsdRegReg(x.xmm0, rhs),
            .div, .idiv => {
                try a.divsdRegReg(x.xmm0, rhs);
                if (f.base == .idiv) try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 });
            },
            else => unreachable,
        }
        return dst.putFp(a, x.xmm0);
    }
    if (b.pairs[pc - b.h] == .second) return dst.put(a, .rdx);
    const src = try left.read(a, .rax);
    const constant = if (f.shape == .rk) g.p.constants[i.c].asInt() else null;
    if (constant) |k| if (k >= -2147483648 and k <= 2147483647 and (f.base == .add or f.base == .sub or f.base == .mul)) {
        const dest = if (dst.xmm) x.Reg.rax else dst.r;
        if (f.base == .mul) try a.imulRegRegImm32(dest, src, @intCast(k)) else {
            if (src != dest) try a.movRegReg(dest, src);
            if (f.base == .add) try a.addRegImm32(dest, @intCast(k)) else try a.subRegImm32(dest, @intCast(k));
        }
        return dst.put(a, dest);
    };
    if (f.shape == .rr and !dst.xmm and (f.base == .add or f.base == .sub or f.base == .mul)) {
        const r = try b.typed(i.c, n.c).read(a, .rcx);
        if (dst.r == r and src != r and f.base == .add) return a.addRegReg(r, src);
        if (dst.r != r or dst.r == src) {
            if (src != dst.r) try a.movRegReg(dst.r, src);
            switch (f.base) {
                .add => return a.addRegReg(dst.r, r),
                .sub => return a.subRegReg(dst.r, r),
                .mul => return a.imulRegReg(dst.r, r),
                else => unreachable,
            }
        }
    }
    var rhs = x.Reg.rcx;
    if (f.shape == .kr) {
        try a.movRegReg(.rcx, src);
        try a.movRegImm64(.rax, g.p.constants[i.c].asInt());
    } else {
        if (src != .rax) try a.movRegReg(.rax, src);
        if (constant) |k| try a.movRegImm64(.rcx, k) else rhs = try b.typed(i.c, n.c).read(a, .rcx);
    }
    switch (f.base) {
        .add => try a.addRegReg(.rax, rhs),
        .sub => try a.subRegReg(.rax, rhs),
        .mul => try a.imulRegReg(.rax, rhs),
        .idiv, .mod => {
            if (rhs != .rcx) try a.movRegReg(.rcx, rhs);
            const known = constant orelse (if (f.shape == .rr) b.plan.values[n.c].exact else null) orelse (if (f.shape == .rr and b.branch and b.absent == null) @import("dense_loop_probes.zig").integerAt(b, pc, i.c) else null);
            try divide(a, b, pc, known, f.base == .mod, faults);
        },
        else => unreachable,
    }
    try dst.put(a, .rax);
}
pub fn branch(a: *A, b: *const Bank, pc: u32, on_true: bool, dest: x.Label) !void {
    const g = b.plan.graph;
    const i = g.p.code[pc];
    const n = g.nodes[pc];
    const f = bc.cmpBranchOf(i.op).?;
    const k = bc.cmpConstant(i, g.p);
    const left = b.typed(i.b, n.b);
    var cc: x.Cond = undefined;
    const lf = b.typeOf(n.b) == q.float;
    const rf = if (k) |v| v.isFloat() else b.typeOf(n.c) == q.float;
    if (lf != rf and !(lf and k != null and @abs(k.?.asInt()) <= 9007199254740992)) {
        if (lf) {
            const r = try left.fp(a, x.xmm0, false);
            if (r != x.xmm0) try a.movapsRegReg(x.xmm0, r);
            if (k) |v| try a.movRegImm64(.rcx, v.asInt()) else {
                const ir = try b.typed(i.c, n.c).read(a, .rcx);
                if (ir != .rcx) try a.movRegReg(.rcx, ir);
            }
        } else {
            const ir = try left.read(a, .rcx);
            if (ir != .rcx) try a.movRegReg(.rcx, ir);
            if (k) |v| try fpConstant(a, v, x.xmm0) else {
                const r = try b.typed(i.c, n.c).fp(a, x.xmm0, false);
                if (r != x.xmm0) try a.movapsRegReg(x.xmm0, r);
            }
        }
        return mixed(a, f.rel, lf, on_true, dest);
    }
    if (lf) {
        const l = try left.fp(a, x.xmm0, false);
        if (k) |v| try fpConstant(a, v, x.xmm1);
        const r = if (k != null) x.xmm1 else try b.typed(i.c, n.c).fp(a, x.xmm1, false);
        if (f.rel == .lt or f.rel == .le) try a.ucomisdRegReg(r, l) else try a.ucomisdRegReg(l, r);
        cc = switch (f.rel) {
            .lt, .gt => .a,
            .le, .ge => .ae,
            .eq => .e,
        };
        if (f.rel == .eq) {
            const skip = try a.label();
            try a.jcc(.p, if (on_true) skip else dest);
            try a.jcc(if (on_true) .e else .ne, dest);
            a.bind(skip);
            return;
        }
    } else {
        const l = try left.read(a, .rax);
        if (k) |v| try a.movRegImm64(.rcx, v.asInt());
        try a.cmpRegReg(l, if (k != null) .rcx else try b.typed(i.c, n.c).read(a, .rcx));
        cc = switch (f.rel) {
            .lt => .l,
            .gt => .g,
            .le => .le,
            .ge => .ge,
            .eq => .e,
        };
    }
    try a.jcc(if (on_true) cc else @fromBackingInt(@backingInt(cc) ^ 1), dest);
}
// Compare rcx with xmm0 exactly, never convert a wide integer to decide
// equality. After truncation matches, compare the fractional part only.
fn mixed(a: *A, rel: bc.CmpRel, reverse: bool, on_true: bool, dest: x.Label) !void {
    const fall = try a.label();
    const yes = if (on_true) dest else fall;
    const no = if (on_true) fall else dest;
    const lower = rel == .lt or rel == .le;
    const less = if ((lower != reverse) and rel != .eq) yes else no;
    const more = if ((lower == reverse) and rel != .eq) yes else no;
    const same = if (rel == .eq or rel == .le or rel == .ge) yes else no;
    try a.movRegImm64(.rax, 0x43e0000000000000);
    try a.movqXmmReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.p, no);
    try a.jcc(.ae, less);
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0xc3e0000000000000)));
    try a.movqXmmReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.b, more);
    try a.cvttsd2siRegReg(.rax, x.xmm0);
    try a.cmpRegReg(.rcx, .rax);
    try a.jcc(.l, less);
    try a.jcc(.g, more);
    try a.cvtsi2sdRegReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm1, x.xmm0);
    try a.jcc(.e, same);
    try a.jcc(.a, more);
    if (less.id != fall.id) try a.jmp(less);
    a.bind(fall);
}
