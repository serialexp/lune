//! Three-way numeric comparison, with a separate unordered result. Do not
//! round an integer operand to binary64 to decide a mixed comparison.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const rt = @import("cli_print_rt.zig");
pub fn truth(a: *A, slot: i32, nonnull: bool) !void {
    try a.movRegMem(.rax, .rbp, slot + 8);
    if (!nonnull) {
        const ready = try a.label();
        try a.cmpRegImm32(.rax, 3);
        try a.jcc(.ne, ready);
        try a.movRegMem(.rax, .rbp, slot);
        a.bind(ready);
    }
    try a.cmpRegImm32(.rax, 0);
}
pub fn compare(a: *A, plan: *q.Plan, pc: u32, helper: x.Label, errors: []const x.Label) !void {
    const p = plan.graph.p;
    const i = p.code[pc];
    const n = plan.graph.nodes[pc];
    const branch = bc.cmpBranchOf(i.op);
    const eq = bc.eqFormOf(i.op);
    const rel = if (branch) |f| f.rel else switch (i.op) {
        .lt => bc.CmpRel.lt,
        .le => bc.CmpRel.le,
        .ge => bc.CmpRel.ge,
        .gt => bc.CmpRel.gt,
        else => bc.CmpRel.eq,
    };
    const k = if (branch != null) bc.cmpConstant(i, p) else if (eq != null) bc.eqConstant(i, p) else null;
    try a.movRegMem(.rsi, .rbp, plan.reg(i.b));
    if (k) |v| {
        if (v.isInt()) try a.movRegImm64(.rcx, v.asInt()) else if (v.isFloat()) try a.movRegImm64(.rcx, @bitCast(v.asFloat())) else try a.movRegImm32(.rcx, @intFromBool(v.isBool() and v.asBool()));
    } else try a.movRegMem(.rcx, .rbp, plan.reg(i.c));
    const both_int = plan.values[n.b].mask == q.int and (if (k) |v| v.isInt() else plan.values[n.c].mask == q.int);
    if (both_int) {
        try a.cmpRegReg(.rsi, .rcx);
    } else {
        try a.movRegMem(.rdx, .rbp, plan.reg(i.b) + 8);
        if (k) |v| try a.movRegImm32(.r8, if (v.isInt()) 1 else if (v.isFloat()) 2 else if (v.isBool()) 3 else 0) else try a.movRegMem(.r8, .rbp, plan.reg(i.c) + 8);
        if (rel != .eq and (plan.values[n.b].mask & q.nil != 0 or (k == null and plan.values[n.c].mask & q.nil != 0))) {
            try a.movRegImm32(.r11, plan.info[pc].line);
            const reverse = rel == .gt or rel == .ge;
            const nonnil = try a.label();
            const valid = try a.label();
            try a.cmpRegImm32(.rdx, 0);
            try a.jcc(.ne, nonnil);
            try a.cmpRegImm32(.r8, 0);
            try a.jcc(.e, errors[7]);
            try a.jmp(errors[if (reverse) @as(usize, 6) else 5]);
            a.bind(nonnil);
            try a.cmpRegImm32(.r8, 0);
            try a.jcc(.ne, valid);
            try a.jmp(errors[if (reverse) @as(usize, 5) else 6]);
            a.bind(valid);
        }
        try rt.call(a, helper);
        // Unordered compares false under every ordered relation. Choose a
        // nonzero result on the failing side of the requested comparison.
        try a.movRegImm32Sx(.rcx, if (rel == .ge or rel == .gt) -1 else 1);
        try a.cmpRegImm32(.rax, 2);
        try a.cmovccRegReg(.e, .rax, .rcx);
        try a.cmpRegImm32(.rax, 0);
    }
    try a.setcc(switch (rel) {
        .lt => .l,
        .le => .le,
        .gt => .g,
        .ge => .ge,
        .eq => if (eq != null and eq.?.negate) .ne else .e,
    }, .rax);
    try a.movzxRegReg8(.rax, .rax);
}
pub fn emit(a: *A) !void {
    const less = try a.label();
    const more = try a.label();
    const same = try a.label();
    const unordered = try a.label();
    const mixed = try a.label();
    const fp = try a.label();
    const normalized = try a.label();
    const finish = try a.label();
    try a.cmpRegReg(.rdx, .r8);
    try a.jcc(.ne, mixed);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, same);
    try a.cmpRegImm32(.rdx, 2);
    try a.jcc(.e, fp);
    try a.cmpRegReg(.rsi, .rcx);
    try a.jcc(.l, less);
    try a.jcc(.g, more);
    try a.jmp(same);
    a.bind(fp);
    try a.movqXmmReg(x.xmm0, .rsi);
    try a.movqXmmReg(x.xmm1, .rcx);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.p, unordered);
    try a.jcc(.b, less);
    try a.jcc(.a, more);
    try a.jmp(same);
    a.bind(mixed);
    // 1/2 only. A nil or boolean with another tag can never be equal.
    try a.imulRegReg(.r8, .rdx);
    try a.cmpRegImm32(.r8, 2);
    try a.jcc(.ne, unordered);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.e, normalized);
    try a.movRegReg(.rax, .rcx);
    try a.movRegReg(.rcx, .rsi);
    try a.movRegReg(.rsi, .rax);
    a.bind(normalized);
    try a.movqXmmReg(x.xmm0, .rcx);
    try a.movRegImm64(.rax, 0x43e0000000000000);
    try a.movqXmmReg(x.xmm1, .rax);
    const below = try a.label();
    const above = try a.label();
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.p, unordered);
    try a.jcc(.ae, below);
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0xc3e0000000000000)));
    try a.movqXmmReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.b, above);
    try a.cvttsd2siRegReg(.rax, x.xmm0);
    try a.cmpRegReg(.rsi, .rax);
    try a.jcc(.l, below);
    try a.jcc(.g, above);
    try a.cvtsi2sdRegReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm1, x.xmm0);
    try a.jcc(.e, same);
    try a.jcc(.a, above);
    a.bind(below);
    try a.movRegImm32Sx(.rax, -1);
    try a.jmp(finish);
    a.bind(above);
    try a.movRegImm32(.rax, 1);
    a.bind(finish);
    try a.cmpRegImm32(.rdx, 1);
    const done = try a.label();
    try a.jcc(.e, done);
    try a.negReg(.rax);
    a.bind(done);
    try a.ret();
    a.bind(less);
    try a.movRegImm32Sx(.rax, -1);
    try a.ret();
    a.bind(more);
    try a.movRegImm32(.rax, 1);
    try a.ret();
    a.bind(same);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
    a.bind(unordered);
    try a.movRegImm32(.rax, 2);
    try a.ret();
}
