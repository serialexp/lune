//! Order trailer after [data,end), outside the GC scan. Record i stores
//! payload, signed tag (negative = deleted), previous ordinal in its chain,
//! and the independent head for chain i. Ordinals are one-based, zero ends
//! a chain. No interior bucket pointers survive backward shifts or growth.
//! Only ordered tables have a trailer, signalled by a negative table ID.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const L = x.Label;
const t = @import("table_probe.zig");
const heap = @import("heap.zig");
const call = @import("stream.zig").call;
const header = 16;
pub const inline_bytes = header + t.initial * 32;
const len = 0;
// A deleted tag encodes -(8 * deletion length + tag). A later insert
// invalidates it without visiting the dead entries.
const prev = 16;
const head = 24;

pub fn initialize(a: *A) !void {
    try a.subRegImm32(.rdi, inline_bytes);
    try a.movMemReg(.rax, heap.end, .rdi);
    try a.movRegMem(.rcx, .rax, heap.identity);
    try a.negReg(.rcx);
    try a.movMemReg(.rax, heap.identity, .rcx);
}
pub fn skipPlain(a: *A, plain: L) !void {
    try a.cmpQwordMemImm32(.rdi, heap.identity, 0);
    try a.jcc(.ge, plain);
}
pub fn extendMapping(a: *A) !void {
    const plain = try a.label();
    try skipPlain(a, plain);
    try a.addRegReg(.rsi, .rsi);
    try a.addRegImm32(.rsi, header);
    a.bind(plain);
}

pub const Code = struct {
    append: L,
    erase: L,
    grow: L,
    lookup: L,
    link: L,
    compact: L,
    pub fn init(a: *A) !Code {
        return .{ .append = try a.label(), .erase = try a.label(), .grow = try a.label(), .lookup = try a.label(), .link = try a.label(), .compact = try a.label() };
    }
    pub fn finish(c: Code, a: *A) !void {
        a.bind(c.lookup);
        try lookupKey(a);
        a.bind(c.erase);
        try call(a, c.lookup);
        // A dead control needs only its identity. Never retain a swept
        // pointer, even in untraced memory. Literal/argv strings are static.
        try identity(a);
        try a.movMemReg(.r8, 0, .rsi);
        try a.movRegMem(.rcx, .rdi, heap.end);
        try a.movRegMem(.rax, .rcx, len);
        try a.shlRegImm8(.rax, 3);
        try a.addRegReg(.rdx, .rax);
        try a.negReg(.rdx);
        try a.movMemReg(.r8, 8, .rdx);
        try a.ret();
        a.bind(c.append);
        try a.movRegMem(.r8, .rdi, heap.end);
        try a.movRegMem(.rcx, .r8, len);
        try a.cmpRegMem(.rcx, .rdi, t.mask);
        const ready = try a.label();
        try a.jcc(.be, ready);
        try a.push(.rsi);
        try a.push(.rdx);
        try call(a, c.compact);
        try a.pop(.rdx);
        try a.pop(.rsi);
        a.bind(ready);
        a.bind(c.link);
        try linkRecord(a);
        a.bind(c.compact);
        try rebuild(a, c, false);
        a.bind(c.grow);
        try rebuild(a, c, true);
    }
};

// rsi becomes the stable comparison payload for a managed object.
fn identity(a: *A) !void {
    const plain = try a.label();
    try a.cmpRegImm32(.rdx, heap.tag);
    try a.jcc(.b, plain);
    try a.movRegMem(.rsi, .rsi, heap.identity);
    a.bind(plain);
}
// rax is a bucket head in the independent order index. Hot order lookups
// hash a string by its content hash but compare interned payloads.
fn bucket(a: *A) !void {
    try t.home(a);
    try a.subRegMem(.rax, .rdi, t.data);
    try a.addRegMem(.rax, .rdi, heap.end);
    try a.addRegImm32(.rax, header);
}
fn linkRecord(a: *A) !void {
    // Negative tags denote deleted controls. For those, payload is already
    // an ID for object keys; hash it without dereferencing the old object.
    const live = try a.label();
    const link = try a.label();
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.ge, live);
    try a.push(.rdx);
    try a.negReg(.rdx);
    try a.andRegImm32(.rdx, 7);
    const ordinary = try a.label();
    try a.cmpRegImm32(.rdx, heap.tag);
    try a.jcc(.b, ordinary);
    try a.movRegReg(.rax, .rsi);
    try t.mix(a);
    try a.andRegMem(.rax, .rdi, t.mask);
    try a.shlRegImm8(.rax, 5);
    try a.addRegMem(.rax, .rdi, heap.end);
    try a.addRegImm32(.rax, header);
    const restore = try a.label();
    try a.jmp(restore);
    a.bind(ordinary);
    try bucket(a);
    a.bind(restore);
    try a.pop(.rdx);
    try a.jmp(link);
    a.bind(live);
    try bucket(a);
    a.bind(link);
    try a.movRegMem(.r10, .rdi, heap.end);
    try a.movRegMem(.rcx, .r10, len);
    try a.incReg(.rcx);
    try a.movMemReg(.r10, len, .rcx);
    try a.movRegMem(.r11, .rax, head);
    try a.movMemReg(.rax, head, .rcx);
    try a.shlRegImm8(.rcx, 5);
    try a.addRegReg(.rcx, .r10);
    try a.movMemReg(.rcx, header - 32, .rsi);
    try a.movMemReg(.rcx, header - 32 + 8, .rdx);
    try a.movMemReg(.rcx, header - 32 + prev, .r11);
    try a.ret();
}
// rdi table, rsi/rdx key -> r8 record or zero. Most recent binding first.
fn lookupKey(a: *A) !void {
    const loop = try a.label();
    const more = try a.label();
    const dead = try a.label();
    const done = try a.label();
    try bucket(a);
    try a.movRegMem(.r8, .rax, head);
    try a.movRegMem(.r9, .rdi, heap.end);
    a.bind(loop);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.e, done);
    try a.shlRegImm8(.r8, 5);
    try a.leaRegMemSib(.r8, .r9, .r8, 1, header - 32);
    try a.movRegMem(.rcx, .r8, 8);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.l, dead);
    try a.cmpRegReg(.rcx, .rdx);
    try a.jcc(.ne, more);
    try a.cmpRegMem(.rsi, .r8, 0);
    try a.jcc(.e, done);
    try a.jmp(more);
    a.bind(dead);
    try a.movRegMem(.rax, .r9, len);
    try a.shlRegImm8(.rax, 3);
    try a.addRegReg(.rax, .rdx);
    try a.negReg(.rax);
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.ne, more);
    try a.movRegReg(.r10, .rsi);
    try identity(a);
    try a.cmpRegMem(.rsi, .r8, 0);
    try a.movRegReg(.rsi, .r10);
    try a.jcc(.e, done);
    a.bind(more);
    try a.movRegMem(.r8, .r8, prev);
    try a.jmp(loop);
    a.bind(done);
    try a.ret();
}

// Growth is a physical operation, possibly caused by an array append. Keep
// every ordinal, including deleted controls. In-place compaction runs only
// before a new hash insertion, so it can drop dead and migrated bindings.
fn rebuild(a: *A, c: Code, growing: bool) !void {
    const loop = try a.label();
    const check = try a.label();
    const skip = try a.label();
    const link = try a.label();
    if (!growing) {
        try a.movRegMem(.r9, .rdi, heap.end);
        try a.movRegMem(.rcx, .rdi, t.mask);
        try a.movRegReg(.r8, .r9);
        const clear = try a.label();
        a.bind(clear);
        try a.movMemImm32(.r8, header + head, 0);
        try a.addRegImm32(.r8, 32);
        try a.subRegImm32(.rcx, 1);
        try a.jcc(.ns, clear);
    }
    try a.movRegMem(.r8, .r9, len);
    try a.shlRegImm8(.r8, 5);
    try a.addRegImm32(.r9, header);
    try a.addRegReg(.r8, .r9);
    if (!growing) try a.movMemImm32(.r9, -header, 0);
    try a.jmp(check);
    a.bind(loop);
    try a.movRegMem(.rsi, .r9, 0);
    try a.movRegMem(.rdx, .r9, 8);
    if (!growing) try skipInactive(a, skip, link);
    a.bind(link);
    try call(a, c.link);
    a.bind(skip);
    try a.addRegImm32(.r9, 32);
    a.bind(check);
    try a.cmpRegReg(.r9, .r8);
    try a.jcc(.b, loop);
    try a.ret();
}
fn skipInactive(a: *A, skip: L, live: L) !void {
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.l, skip);
    try a.jcc(.ne, live);
    try a.cmpRegMem(.rsi, .rdi, t.size);
    try a.jcc(.b, skip);
}

pub fn walk(a: *A, probe: L, order: ?Code) !void {
    const first = try a.label();
    const advance = try a.label();
    const scan = try a.label();
    const hash = try a.label();
    const continue_hash = try a.label();
    const empty = try a.label();
    try t.normalize(a, empty);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, first);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.ne, continue_hash);
    try a.cmpRegMem(.rsi, .rdi, t.size);
    try a.jcc(.ae, continue_hash);
    a.bind(advance);
    try a.incReg(.rsi);
    try a.jmp(scan);
    a.bind(first);
    try a.xorRegReg(.rsi, .rsi);
    try a.movRegImm32(.rdx, 1);
    a.bind(scan);
    try a.cmpRegMem(.rsi, .rdi, t.size);
    try a.jcc(.ae, hash);
    try call(a, probe);
    try a.cmpQwordMemImm32(.rax, 24, 0);
    try a.jcc(.e, advance);
    try a.ret();
    a.bind(continue_hash);
    if (order) |c| {
        const step = try a.label();
        const next = try a.label();
        const live = try a.label();
        try skipPlain(a, empty);
        try call(a, c.lookup);
        try a.cmpRegImm32(.r8, 0);
        try a.jcc(.e, empty);
        try a.jmp(next);
        a.bind(hash);
        try skipPlain(a, empty);
        try a.movRegMem(.r9, .rdi, heap.end);
        try a.movRegReg(.r8, .r9);
        try a.addRegImm32(.r8, header);
        try a.jmp(step);
        a.bind(next);
        try a.addRegImm32(.r8, 32);
        a.bind(step);
        try a.movRegMem(.rcx, .r9, len);
        try a.shlRegImm8(.rcx, 5);
        try a.leaRegMemSib(.rcx, .r9, .rcx, 1, header);
        const loop = try a.label();
        a.bind(loop);
        try a.cmpRegReg(.r8, .rcx);
        try a.jcc(.ae, empty);
        try a.movRegMem(.rsi, .r8, 0);
        try a.movRegMem(.rdx, .r8, 8);
        try a.addRegImm32(.r8, 32);
        try skipInactive(a, loop, live);
        a.bind(live);
        try a.jmp(probe);
    } else a.bind(hash);
    a.bind(empty);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
}
