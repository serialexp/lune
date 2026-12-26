//! Build-time operand labels for x86-64 copy-and-patch stencils. Emit
//! (offset, width, slot) outside .text. The linker resolves the local
//! label against the zero-based image; no opcode scanning or sentinels.
pub inline fn immediate(comptime T: type, comptime slot: u8) T {
    const metadata = "\n0:\n.pushsection .bindings,\"a\"\n.short 0b-" ++ (if (T == u64) "8" else "4") ++ "\n.byte " ++ (if (T == u64) "8" else "4") ++ ",%[slot:c]\n.popsection";
    const instruction = switch (T) {
        u32 => "movl $0, %[out]",
        u64 => "movabsq $0, %[out]",
        else => @compileError("unsupported operand"),
    };
    return asm (instruction ++ metadata
        : [out] "=r" (-> T),
        : [slot] "i" (slot),
    );
}
// The placeholder forces the wide encoding; only the linked operand field
// is replaced. Callers must prove sign extension harmless for 64-bit imul.
pub inline fn multiply(comptime T: type, x: T, comptime slot: u8) T {
    const op = if (T == u32) "imull" else if (T == u64) "imulq" else @compileError("unsupported multiply");
    return asm (op ++ " $256, %[in], %[out]\n0:\n.pushsection .bindings,\"a\"\n.short 0b-4\n.byte 4,%[slot:c]\n.popsection"
        : [out] "=r" (-> T),
        : [in] "r" (x),
          [slot] "i" (slot),
        : .{ .cc = true });
}

pub inline fn shift(x: u64, comptime slot: u8) u64 {
    return asm ("shrq $2, %[out]\n0:\n.pushsection .bindings,\"a\"\n.short 0b-1\n.byte 1,%[slot:c]\n.popsection"
        : [out] "=r" (-> u64),
        : [in] "0" (x),
          [slot] "i" (slot),
        : .{ .cc = true });
}
