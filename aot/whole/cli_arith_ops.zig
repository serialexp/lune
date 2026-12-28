//! Per-opcode bodies, shared only among equivalent proven operand kinds.
//! rsi:rdx and rcx:r8 -> rax:rdx; r11 carries the faulting source line.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const proof = @import("cli_arith.zig");
const Code = proof.Code;
const Kind = proof.Kind;
const Faults = @import("cli_arith_fault.zig").Faults;
const kinds = @typeInfo(Kind).@"enum".field_names.len;
const codes = @typeInfo(Code).@"enum".field_names.len;
pub const Bodies = struct {
    entries: [codes][kinds][kinds]?x.Label = @splat(@splat(@splat(null))),
    faults: Faults = .{},
    remainder: ?x.Label = null,
    pub fn call(self: *Bodies, a: *A, op: proof.Apply) !void {
        const slot = &self.entries[@backingInt(op.code)][@backingInt(op.left.kind)][@backingInt(op.right.kind)];
        if (slot.* == null) slot.* = try a.label();
        try rt.call(a, slot.*.?);
    }
    pub fn emit(self: *Bodies, a: *A) !void {
        for (self.entries, 0..) |lefts, i| for (lefts, 0..) |rights, j| for (rights, 0..) |entry, k| if (entry) |label| {
            a.bind(label);
            try self.body(a, @fromBackingInt(@intCast(i)), @fromBackingInt(@intCast(j)), @fromBackingInt(@intCast(k)));
        };
        if (self.remainder) |label| {
            a.bind(label);
            try @import("cli_arith_mod.zig").emit(a);
        }
    }
    fn body(self: *Bodies, a: *A, code: Code, left: Kind, right: Kind) !void {
        if (code == .floor or code == .neg) {
            if (left == .dynamic) {
                try a.cmpRegImm32(.rdx, 1);
                try a.jcc(.b, try self.faults.edge(a, if (code == .floor) .floor_nil else .nil));
                const floating = try a.label();
                try a.jcc(.a, floating);
                try unaryInt(a, code);
                a.bind(floating);
            }
            if (left == .integer) return unaryInt(a, code);
            return unaryFloat(a, code);
        }
        if (left == .dynamic and right == .dynamic) {
            const mixed = try a.label();
            const floats = try a.label();
            try a.movRegReg(.rax, .rdx);
            try a.andRegReg(.rax, .r8);
            try a.cmpRegImm32(.rax, 1);
            try a.jcc(.b, mixed);
            try a.jcc(.a, floats);
            if (code == .div) {
                try promote(a, .integer, .integer);
                try floatingPoint(self, a, code);
            } else try integer(self, a, code);
            a.bind(mixed);
            try a.movRegReg(.rax, .rdx);
            try a.orRegReg(.rax, .r8);
            try a.cmpRegImm32(.rax, 3);
            try a.jcc(.ne, try self.faults.edge(a, .nil));
            // Exactly one integer. Select the matching conversion; the other
            // operand is bit-preserved, including any signaling NaN.
            try a.cvtsi2sdRegReg(x.xmm2, .rsi);
            try a.cvtsi2sdRegReg(x.xmm4, .rcx);
            try promote(a, .float, .float);
            try a.shlRegImm8(.rdx, 63);
            try a.movqXmmReg(x.xmm3, .rdx);
            try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x4b, 0xc2, 0x30 }); // vblendvpd xmm0,xmm0,xmm2,xmm3
            try rt.raw(a, &.{ 0xc4, 0xe3, 0x59, 0x4b, 0xc9, 0x30 }); // vblendvpd xmm1,xmm4,xmm1,xmm3
            const ready = try a.label();
            try a.jmp(ready);
            a.bind(floats);
            try promote(a, .float, .float);
            a.bind(ready);
            return floatingPoint(self, a, code);
        }
        if (left == .dynamic or right == .dynamic) {
            const floats = try a.label();
            try a.cmpRegImm32(if (left == .dynamic) .rdx else .r8, 1);
            try a.jcc(.b, try self.faults.edge(a, .nil));
            try a.jcc(.a, floats);
            if (code != .div and left != .float and right != .float) {
                try integer(self, a, code);
            } else {
                try promote(a, if (left == .dynamic) .integer else left, if (right == .dynamic) .integer else right);
                try floatingPoint(self, a, code);
            }
            a.bind(floats);
        } else if (code != .div and left == .integer and right == .integer) return integer(self, a, code);
        try promote(a, left, right);
        try floatingPoint(self, a, code);
    }
};
fn unaryInt(a: *A, code: Code) !void {
    try a.movRegReg(.rax, .rsi);
    if (code == .neg) try a.negReg(.rax);
    try a.movRegImm32(.rdx, 1);
    try a.ret();
}
fn unaryFloat(a: *A, code: Code) !void {
    if (code == .neg) {
        try a.movRegReg(.rax, .rsi);
        try rt.raw(a, &.{ 0x48, 0x0f, 0xba, 0xf8, 63 }); // btc rax,63
    } else {
        const integerResult = try a.label();
        try a.movqXmmReg(x.xmm0, .rsi);
        try roundDown(a);
        try a.cvttsd2siRegReg(.rax, x.xmm0);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.no, integerResult);
        try a.movqRegXmm(.rcx, x.xmm0);
        try a.movRegImm64(.r9, @bitCast(@as(u64, 0xc3e0000000000000)));
        try a.cmpRegReg(.rcx, .r9);
        try a.jcc(.e, integerResult);
        try a.movRegReg(.rax, .rcx);
        try a.movRegImm32(.rdx, 2);
        try a.ret();
        a.bind(integerResult);
        try a.movRegImm32(.rdx, 1);
        return a.ret();
    }
    try a.movRegImm32(.rdx, 2);
    try a.ret();
}
fn roundDown(a: *A) !void {
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 }); // vroundsd xmm0,xmm0,xmm0,9
}
fn promote(a: *A, left: Kind, right: Kind) !void {
    if (left == .integer) try a.cvtsi2sdRegReg(x.xmm0, .rsi) else try a.movqXmmReg(x.xmm0, .rsi);
    if (right == .integer) try a.cvtsi2sdRegReg(x.xmm1, .rcx) else try a.movqXmmReg(x.xmm1, .rcx);
}
fn floatingPoint(self: *Bodies, a: *A, code: Code) !void {
    switch (code) {
        .add => try a.addsdRegReg(x.xmm0, x.xmm1),
        .sub => try a.subsdRegReg(x.xmm0, x.xmm1),
        .mul => try a.mulsdRegReg(x.xmm0, x.xmm1),
        .div, .idiv => {
            try a.divsdRegReg(x.xmm0, x.xmm1);
            if (code == .idiv) try roundDown(a);
        },
        .mod => {
            if (self.remainder == null) self.remainder = try a.label();
            return a.jmp(self.remainder.?);
        },
        else => unreachable,
    }
    try a.movqRegXmm(.rax, x.xmm0);
    try a.movRegImm32(.rdx, 2);
    try a.ret();
}
fn integer(self: *Bodies, a: *A, code: Code) !void {
    try a.movRegReg(.rax, .rsi);
    switch (code) {
        .add => try a.addRegReg(.rax, .rcx),
        .sub => try a.subRegReg(.rax, .rcx),
        .mul => try a.imulRegReg(.rax, .rcx),
        .idiv, .mod => {
            const special = try a.label();
            const done = try a.label();
            try a.movRegReg(.r9, .rcx);
            try a.incReg(.r9);
            try a.cmpRegImm32(.r9, 1);
            try a.jcc(.be, special);
            try a.cqo();
            try a.idivReg(.rcx);
            if (code == .mod) {
                try a.movRegReg(.rax, .rdx);
                try a.movRegReg(.r9, .rcx);
            }
            try a.xorRegReg(.rcx, .rdx);
            try a.sarRegImm8(.rcx, 63);
            try a.cmpRegImm32(.rdx, 0);
            try a.cmovccRegReg(.e, .rcx, .rdx);
            if (code == .mod) try a.andRegReg(.rcx, .r9);
            try a.addRegReg(.rax, .rcx);
            try a.jmp(done);
            a.bind(special);
            try a.cmpRegImm32(.rcx, 0);
            try a.jcc(.e, try self.faults.edge(a, .zero));
            if (code == .idiv) try a.negReg(.rax) else try a.xorRegReg(.rax, .rax);
            a.bind(done);
        },
        else => unreachable,
    }
    try a.movRegImm32(.rdx, 1);
    try a.ret();
}
