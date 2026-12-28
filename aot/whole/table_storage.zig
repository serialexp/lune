//! Geometrically grown open addressing. A table starts in its own slab
//! slot. Resizing is the only allocation; the operation's map describes
//! both key and value until publication. Deletion repairs the probe chain.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const t = @import("table_probe.zig");
const order = @import("table_order.zig");
const heap = @import("heap.zig");
const call = @import("stream.zig").call;

pub fn initialize(a: *A) !void {
    try a.movMemImm32(.rax, t.mask, t.initial - 1);
    try a.movMemImm32(.rax, t.threshold, 4);
    try a.movRegReg(.rcx, .rax);
    try a.addRegImm32(.rcx, t.inline_start);
    try a.movMemReg(.rax, t.data, .rcx);
}

// A single linear scan repairs a cluster. Move a successor iff its probe
// from home crossed the current hole (distances modulo backing bytes).
pub fn remove(a: *A) !void {
    const loop = try a.label();
    const next = try a.label();
    const done = try a.label();
    try a.movRegReg(.r8, .rax);
    try a.movRegReg(.r9, .rax);
    try a.movRegMem(.r11, .rdi, t.mask);
    try a.shlRegImm8(.r11, 5);
    a.bind(loop);
    try a.addRegImm32(.r8, t.entry);
    try a.cmpRegMem(.r8, .rdi, heap.end);
    try a.jcc(.b, next);
    try a.movRegMem(.r8, .rdi, t.data);
    a.bind(next);
    try a.movRegMem(.rdx, .r8, 8);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, done);
    try a.movRegMem(.rsi, .r8, 0);
    try t.home(a);
    try a.movRegReg(.rcx, .r8);
    try a.subRegReg(.rcx, .rax);
    try a.andRegReg(.rcx, .r11);
    try a.movRegReg(.r10, .r9);
    try a.subRegReg(.r10, .rax);
    try a.andRegReg(.r10, .r11);
    try a.cmpRegReg(.r10, .rcx);
    try a.jcc(.ae, loop);
    try a.movMemReg(.r9, 0, .rsi);
    try a.movMemReg(.r9, 8, .rdx);
    try a.movRegMem(.rax, .r8, 16);
    try a.movMemReg(.r9, 16, .rax);
    try a.movRegMem(.rax, .r8, 24);
    try a.movMemReg(.r9, 24, .rax);
    try a.movRegReg(.r9, .r8);
    try a.jmp(loop);
    a.bind(done);
    try a.movMemImm32(.r9, 8, 0);
    try a.movMemImm32(.r9, 24, 0);
    try a.ret();
}

/// rdi header, return rax=0 on failure. No collection between publication
/// and finishing the copy. No register-home clobbers even across syscalls.
pub fn grow(a: *A, probe: x.Label, h: heap.Heap, ordered: ?order.Code) !void {
    const ready = try a.label();
    const attempt = try a.label();
    const mapped = try a.label();
    const failed = try a.label();
    try a.push(.rdi);
    if (!h.stress) {
        try a.cmpQwordMemImm32(.r15, h.base + heap.Heap.budget, 0);
        try a.jcc(.g, ready);
    }
    try call(a, h.collect);
    a.bind(ready);
    try a.movMemImm32(.r15, h.base + heap.Heap.retry, 0);
    a.bind(attempt);
    try a.movRegMem(.rdi, .rsp, 0);
    try a.movRegMem(.rsi, .rdi, t.mask);
    try a.addRegImm32(.rsi, 1);
    try a.shlRegImm8(.rsi, 6);
    if (ordered != null) try order.extendMapping(a);
    try a.xorRegReg(.rdi, .rdi);
    try a.movRegImm32(.rdx, 3);
    try a.movRegImm32(.r10, 0x22);
    try a.movRegImm64(.r8, -1);
    try a.xorRegReg(.r9, .r9);
    try a.movRegImm32(.rax, 9);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.ge, mapped);
    try a.cmpQwordMemImm32(.r15, h.base + heap.Heap.retry, 0);
    try a.jcc(.ne, failed);
    try a.movMemImm32(.r15, h.base + heap.Heap.retry, 1);
    try call(a, h.collect);
    try a.jmp(attempt);
    a.bind(failed);
    try a.pop(.rdi);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
    a.bind(mapped);
    try a.pop(.rdi);
    try a.movRegMem(.r8, .rdi, t.data);
    try a.movRegMem(.r9, .rdi, heap.end);
    try a.movRegMem(.rcx, .rdi, t.mapped);
    try a.push(.rcx);
    try a.push(.r8);
    try a.movMemReg(.rdi, t.data, .rax);
    try a.movRegReg(.rcx, .rsi);
    if (ordered != null) {
        try a.movRegReg(.rcx, .r9);
        try a.subRegReg(.rcx, .r8);
        try a.addRegReg(.rcx, .rcx);
    }
    try a.addRegReg(.rax, .rcx);
    try a.movMemReg(.rdi, heap.end, .rax);
    try a.shrRegImm8(.rcx, 5);
    try a.subRegImm32(.rcx, 1);
    try a.movMemReg(.rdi, t.mask, .rcx);
    try a.addRegImm32(.rsi, 4095);
    try a.andRegImm32(.rsi, -4096);
    try a.movMemReg(.rdi, t.mapped, .rsi);
    try a.subMemReg(.r15, h.base + heap.Heap.budget, .rsi);
    const loop = try a.label();
    const skip = try a.label();
    const done = try a.label();
    a.bind(loop);
    try a.movRegMem(.rdx, .r8, 8);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, skip);
    try a.movRegMem(.rsi, .r8, 0);
    try call(a, probe);
    try a.movMemReg(.rax, 0, .rsi);
    try a.movMemReg(.rax, 8, .rdx);
    try a.movRegMem(.rcx, .r8, 16);
    try a.movMemReg(.rax, 16, .rcx);
    try a.movRegMem(.rcx, .r8, 24);
    try a.movMemReg(.rax, 24, .rcx);
    a.bind(skip);
    try a.addRegImm32(.r8, t.entry);
    try a.cmpRegReg(.r8, .r9);
    try a.jcc(.b, loop);
    if (ordered) |o| {
        const plain = try a.label();
        try order.skipPlain(a, plain);
        try call(a, o.grow);
        a.bind(plain);
    }
    try a.pop(.rdi);
    try a.pop(.rsi);
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.e, done);
    try a.movRegImm32(.rax, 11);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    a.bind(done);
    try a.movRegImm32(.rax, 1);
    try a.ret();
}
