//! Shift counts are signed, unlike x86's masked CL. Test both limits
//! before negation so even minInt reverses direction without overflow.
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
pub fn emit(a: *x.Assembler, op: ir.Binary, fail: x.Label) !void {
    try a.cmpRegImm32(.r8, 1);
    try a.jcc(.ne, fail);
    try a.cmpRegImm32(.r9, 1);
    try a.jcc(.ne, fail);
    switch (op) {
        .band => try a.andRegReg(.rax, .rcx),
        .bor => try a.orRegReg(.rax, .rcx),
        .bxor => try a.xorRegReg(.rax, .rcx),
        .shl, .shr, .sar => {
            const zero = try a.label();
            const reverse = try a.label();
            const done = try a.label();
            try a.cmpRegImm32(.rcx, -64);
            try a.jcc(.le, zero);
            try a.cmpRegImm32(.rcx, 0);
            try a.jcc(.l, reverse);
            try a.cmpRegImm32(.rcx, 64);
            if (op == .sar) {
                const normal = try a.label();
                try a.jcc(.l, normal);
                try a.sarRegImm8(.rax, 63);
                try a.jmp(done);
                a.bind(normal);
                try a.sarRegCl(.rax);
            } else {
                try a.jcc(.ge, zero);
                if (op == .shl) try a.shlRegCl(.rax) else try a.shrRegCl(.rax);
            }
            try a.jmp(done);
            a.bind(reverse);
            try a.negReg(.rcx);
            if (op == .shl) try a.shrRegCl(.rax) else try a.shlRegCl(.rax);
            try a.jmp(done);
            a.bind(zero);
            try a.xorRegReg(.rax, .rax);
            a.bind(done);
        },
        else => unreachable,
    }
}
