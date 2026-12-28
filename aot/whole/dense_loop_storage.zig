//! Prefix length is materialized separately from physical capacity. Every
//! store was proved to overwrite a word or append exactly one word.
const q = @import("dense_loop_proof.zig");
const alloc = @import("dense_alloc.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
const Cache = @import("dense_loop_registers.zig").Cache;
pub fn release(a: *A, l: alloc.Labels, s: q.Site) !void {
    if (s.scratch != 0 or s.fields != 0) return;
    try alloc.address(a, .rdi, s.offset);
    try rt.call(a, l.release);
}
pub fn init(a: *A, s: q.Site, dst: i32) !void {
    if (s.scratch != 0) try alloc.scratch(a, s.offset, s.scratch);
    try alloc.address(a, .rax, s.offset);
    try a.movMemReg(.rbp, dst, .rax);
}
pub fn read(a: *A, plan: *q.Plan, pc: u32, cache: Cache) !void {
    const g = plan.graph;
    const i = g.p.code[pc];
    const n = g.nodes[pc];
    const missing = try a.label();
    const ready = try a.label();
    const integer = try a.label();
    const index = plan.reg(i.c);
    const out = plan.reg(i.a);
    try cache.load(a, .rax, index);
    if (plan.values[n.c].mask != q.int) {
        try a.cmpQwordMemImm8(.rbp, index + 8, 1);
        try a.jcc(.b, missing);
        try a.jcc(.e, integer);
        try a.movqXmmReg(x.xmm0, .rax);
        try a.cvttsd2siRegReg(.rax, x.xmm0);
        try a.cvtsi2sdRegReg(x.xmm1, .rax);
        try a.ucomisdRegReg(x.xmm0, x.xmm1);
        try a.jcc(.p, missing);
        try a.jcc(.ne, missing);
    }
    a.bind(integer);
    try a.movRegMem(.rdi, .rbp, plan.reg(i.b));
    try a.subRegImm32(.rax, 1);
    try a.cmpRegMem(.rax, .rdi, alloc.length);
    try a.jcc(.ae, missing);
    try a.movRegMem(.rcx, .rdi, alloc.data);
    try a.loadRegMemSib(.rax, .rcx, .rax, 8, false, 0);
    try a.movRegImm32(.rdx, if (plan.values[n.out].mask & q.float != 0) 2 else 1);
    try a.jmp(ready);
    a.bind(missing);
    try a.xorRegReg(.rdx, .rdx);
    a.bind(ready);
    try a.movMemReg(.rbp, out, .rax);
    try a.movMemReg(.rbp, out + 8, .rdx);
}
pub fn write(a: *A, ctx: *q.Context, plan: *q.Plan, pc: u32, l: alloc.Labels, oom: x.Label, bad_key: [2]x.Label, cache: Cache) !void {
    const g = plan.graph;
    const i = g.p.code[pc];
    const n = g.nodes[pc];
    const info = plan.info[pc];
    const role = plan.values[n.a];
    const fixed = @popCount(role.sites) == 1 and ctx.sites[@ctz(role.sites)].scratch != 0;
    const index = plan.reg(i.b);
    const slot = plan.reg(i.a);
    try a.movRegMem(.rdi, .rbp, slot);
    try cache.load(a, .rsi, index);
    // For a strict overwrite, the earlier load proves an integral in-range
    // key even when the induction lane is still tagged as a float.
    if (info.copy or info.checked) {
        const integer = try a.label();
        const skip = try a.label();
        if (plan.values[n.b].mask != q.int) {
            try a.movRegImm32(.r11, info.line);
            try a.cmpQwordMemImm8(.rbp, index + 8, 1);
            try a.jcc(.b, bad_key[0]);
            try a.jcc(.e, integer);
            try a.movqXmmReg(x.xmm0, .rsi);
            try a.ucomisdRegReg(x.xmm0, x.xmm0);
            try a.jcc(.p, bad_key[1]);
            try a.cvttsd2siRegReg(.rsi, x.xmm0);
        }
        a.bind(integer);
        if (info.copy) {
            try a.cmpQwordMemImm8(.rbp, plan.reg(i.c) + 8, 0);
            try a.jcc(.e, skip);
        }
        try a.movRegMem(.rcx, .rdi, alloc.data);
        try cache.load(a, .rax, plan.reg(i.c));
        try a.storeMemSibReg(.rcx, .rsi, 8, -8, .rax);
        a.bind(skip);
        return;
    }
    if (!fixed and !info.overwrite) {
        const fits = try a.label();
        if (info.exact) {
            try a.cmpRegImm32(.rsi, 1);
            try a.jcc(.ne, fits);
            try a.movRegMem(.rsi, .rbp, plan.reg(g.p.code[info.header.?].a) + 16);
        } else {
            try a.movRegMem(.rax, .rdi, alloc.capacity);
            try a.shrRegImm8(.rax, 3);
            try a.cmpRegReg(.rsi, .rax);
            try a.jcc(.be, fits);
        }
        try rt.call(a, if (info.exact) l.exact else l.grow);
        try a.movRegImm32(.r11, plan.info[pc].line);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ne, oom);
        try a.movRegMem(.rdi, .rbp, slot);
        try cache.load(a, .rsi, index);
        if (cache.pointer == pc) try a.movRegMem(.r12, .rdi, alloc.data);
        a.bind(fits);
    }
    if (cache.pointer == pc and !fixed) try a.movRegReg(.rcx, .r12) else try a.movRegMem(.rcx, .rdi, alloc.data);
    try cache.load(a, .rax, plan.reg(i.c));
    try a.storeMemSibReg(.rcx, .rsi, 8, -8, .rax);
    if (info.overwrite) return;
    const overwrite = try a.label();
    try a.cmpRegMem(.rsi, .rdi, alloc.length);
    try a.jcc(.be, overwrite);
    try a.movMemReg(.rdi, alloc.length, .rsi);
    a.bind(overwrite);
}
pub fn list(a: *A, ctx: *q.Context, plan: *q.Plan, pc: u32, l: alloc.Labels, oom: x.Label) !void {
    const g = plan.graph;
    const i = g.p.code[pc];
    const n = g.nodes[pc];
    const site = ctx.sites[@ctz(plan.values[n.c].sites)];
    const last = i.aux + @as(i32, i.b) - 1;
    if (site.scratch == 0) {
        try alloc.address(a, .rdi, site.offset);
        try a.movRegImm32(.rsi, @intCast(last));
        try rt.call(a, l.exact);
        try a.movRegImm32(.r11, plan.info[pc].line);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ne, oom);
    }
    try a.movRegMem(.rcx, .rbp, site.offset + alloc.data);
    for (n.tail, 0..) |_, k| {
        try a.movRegMem(.rax, .rbp, plan.reg(i.a + @as(u16, @intCast(k))));
        try a.movMemReg(.rcx, (i.aux - 1 + @as(i32, @intCast(k))) * 8, .rax);
    }
    try a.movMemImm32(.rbp, site.offset + alloc.length, last);
}
