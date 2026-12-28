//! Table probe ABI: rdi stable header, rsi/rdx normalized key payload/tag.
//! Return rax = entry address (empty or exact), preserving rdi/rsi/rdx/r8/r9.
//! Keys and values are both tagged; zero key tag terminates the probe. Hash
//! references by content/identity, never by a relocated address.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const heap = @import("heap.zig");
pub const size = 0;
pub const mask = 8;
pub const data = 16;
pub const count = 64;
pub const hashed = 72;
pub const threshold = 80;
pub const mapped = 88;
pub const inline_start = 96;
pub const initial = 4;
pub const entry = 32;

pub fn normalize(a: *A, nan: x.Label) !void {
    const done = try a.label();
    try a.cmpRegImm32(.rdx, 2);
    try a.jcc(.ne, done);
    try a.movqXmmReg(x.xmm0, .rsi);
    try a.cvttsd2siRegReg(.rcx, x.xmm0);
    try a.cvtsi2sdRegReg(x.xmm1, .rcx);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.p, nan);
    try a.jcc(.ne, done);
    try a.movRegReg(.rsi, .rcx);
    try a.movRegImm32(.rdx, 1);
    a.bind(done);
}

pub fn emit(a: *A, probe: x.Label) !void {
    a.bind(probe);
    try home(a);
    const loop = try a.label();
    const next = try a.label();
    const found = try a.label();
    a.bind(loop);
    try a.movRegMem(.rcx, .rax, 8);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, found);
    try a.cmpRegReg(.rcx, .rdx);
    try a.jcc(.ne, next);
    try a.cmpRegMem(.rsi, .rax, 0);
    try a.jcc(.e, found);
    a.bind(next);
    try a.addRegImm32(.rax, entry);
    try a.cmpRegMem(.rax, .rdi, heap.end);
    try a.jcc(.b, loop);
    try a.movRegMem(.rax, .rdi, data);
    try a.jmp(loop);
    a.bind(found);
    try a.ret();
}

pub fn home(a: *A) !void {
    const plain = try a.label();
    const mixed = try a.label();
    try a.movRegReg(.rax, .rsi);
    try a.cmpRegImm32(.rdx, 5);
    try a.jcc(.b, plain);
    try a.jcc(.ne, mixed);
    try a.movRegMem(.rax, .rsi, 8);
    try a.jmp(plain);
    a.bind(mixed);
    try a.movRegMem(.rax, .rsi, heap.identity);
    a.bind(plain);
    try mix(a);
    try a.andRegMem(.rax, .rdi, mask);
    try a.shlRegImm8(.rax, 5);
    try a.addRegMem(.rax, .rdi, data);
}

pub fn mix(a: *A) !void {
    // SplitMix finalizer on payload and key category. Sequential indices
    // and high-bit-only differences both perturb the low index bits.
    try a.movRegImm64(.r10, -7046029254386353131);
    try a.imulRegReg(.r10, .rdx);
    try a.addRegReg(.rax, .r10);
    inline for (.{ .{ 30, -4658895280553007687 }, .{ 27, -7723592293110705685 }, .{ 31, 0 } }) |round| {
        try a.movRegReg(.rcx, .rax);
        try a.shrRegImm8(.rcx, round[0]);
        try a.xorRegReg(.rax, .rcx);
        if (round[1] != 0) {
            try a.movRegImm64(.r10, round[1]);
            try a.imulRegReg(.rax, .r10);
        }
    }
}
