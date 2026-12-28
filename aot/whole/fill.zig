//! Collapse one-effect counted regions to a range-guarded byte stream.
//! Encoding: zero is absent, one false, two true. The original loop remains
//! reachable for float bounds, negative strides and unproved ranges.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const Id = ir.Id;
const Fill = struct { table: Id, byte: u8 };
fn derive(g: *const ir.Graph, id: usize) ?Fill {
    const blocks = g.blocks.items;
    if (blocks[id].term != .counted) return null;
    const t = blocks[id].term.counted;
    if (t.advance or !t.integral or t.done <= id + 1 or t.done >= blocks.len or t.done - id > 12) return null;
    const end = t.done - 1;
    if (blocks[end].term != .counted or !blocks[end].term.counted.advance or blocks[end].term.counted.body != t.body or blocks[end].first != blocks[end].end) return null;
    var known: ?Id = null;
    var byte: u8 = 0;
    var result: ?Fill = null;
    for (blocks[t.body..end], t.body..) |b, i| {
        if (b.term != .jump or b.term.jump != i + 1) return null;
        for (g.ops.items[b.first..b.end]) |op| switch (op) {
            .copy => |c| {
                if (c.dst < t.base + 4 or c.src != .boolean) return null;
                known = c.dst;
                byte = 1 + @as(u8, @intFromBool(c.src.boolean));
            },
            .store => |s| {
                if (result != null or s.table >= t.base or s.index != .reg or s.index.reg != t.base + 3 or s.value != .reg or s.value.reg != known) return null;
                if (!g.ops.items[blocks[s.owner].first].array.flags) return null;
                result = .{ .table = s.table, .byte = byte };
            },
            else => return null,
        };
    }
    return result;
}
pub fn emit(g: *const ir.Graph, v: V, id: usize, labels: []const x.Label) !void {
    const f = derive(g, id) orelse return;
    const t = g.blocks.items[id].term.counted;
    const a = v.a;
    const done = labels[t.done];
    const slow = try a.label();
    try a.cmpQwordMemImm32(.rbp, V.offset(t.base + 1) + 8, 1);
    try a.jcc(.ne, slow);
    try v.read(t.base, .rcx);
    try v.read(t.base + 1, .rdx);
    try v.read(t.base + 2, .r8);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.le, slow);
    try a.cmpRegReg(.rcx, .rdx);
    try a.jcc(.g, done);
    try a.cmpRegImm32(.rcx, 1);
    try a.jcc(.l, slow);
    try v.read(f.table, .r10);
    try a.cmpRegMem(.rdx, .r10, 8);
    try a.jcc(.g, slow);
    try a.movRegMem(.rdi, .r10, 16);
    if (t.step == 1) {
        // The final index is exactly the inclusive limit. One length update,
        // then a broadcast, a full-vector loop and an overlapping final store.
        const old = try a.label();
        try a.cmpRegMem(.rdx, .r10, 0);
        try a.jcc(.le, old);
        try a.movMemReg(.r10, 0, .rdx);
        a.bind(old);
        try a.addRegReg(.rdi, .rcx);
        try a.subRegReg(.rdx, .rcx);
        try a.addRegImm32(.rdx, 1);
        const tail = try a.label();
        const loop = try a.label();
        try a.movRegImm32(.rax, f.byte);
        try a.cmpRegImm32(.rdx, 32);
        try a.jcc(.b, tail);
        try a.movqXmmReg(x.xmm0, .rax);
        try a.code.appendSlice(a.gpa, &.{ 0xc4, 0xe2, 0x7d, 0x78, 0xc0 }); // vpbroadcastb ymm0,xmm0
        a.bind(loop);
        try a.code.appendSlice(a.gpa, &.{ 0xc5, 0xfe, 0x7f, 0x07 });
        try a.addRegImm32(.rdi, 32);
        try a.subRegImm32(.rdx, 32);
        try a.cmpRegImm32(.rdx, 32);
        try a.jcc(.ae, loop);
        try a.code.appendSlice(a.gpa, &.{ 0xc5, 0xfe, 0x7f, 0x44, 0x17, 0xe0, 0xc5, 0xf8, 0x77 });
        try a.jmp(done);
        a.bind(tail);
        try a.movRegReg(.rcx, .rdx);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0xaa });
        try a.jmp(done);
    } else {
        // An overwrite may not extend the high water mark. For an extension,
        // use the graph's ordinary stores so the last actual index wins.
        try a.cmpRegMem(.rdx, .r10, 0);
        try a.jcc(.g, slow);
        const loop = try a.label();
        a.bind(loop);
        try a.code.appendSlice(a.gpa, &.{ 0xc6, 0x04, 0x0f, f.byte }); // mov byte [rdi+rcx],imm8
        try a.addRegReg(.rcx, .r8);
        try a.cmpRegReg(.rcx, .rdx);
        try a.jcc(.be, loop);
        try a.jmp(done);
    }
    a.bind(slow);
}
