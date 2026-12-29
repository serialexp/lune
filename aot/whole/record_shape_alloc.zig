//! Linux OS-shim for closed-shape retained record arrays.
//! Confines mmap/munmap/mremap/madvise syscalls to this file.
//! Gate 4 rules:
//! - Overflow-checked byte sizing before any allocation.
//! - n == 0 skips allocation (0 memory syscalls).
//! - Bounded stack scratch (<= 32 KiB) for proven non-escaping small arrays.
//! - Single anonymous private mmap + munmap on all exits above stack cutoff.
//! - MADV_HUGEPAGE + MADV_POPULATE_WRITE ONLY when natural size >= 2 MiB
//!   (NEVER round < 2 MiB up to 2 MiB).
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;

/// 48-byte ArrayDesc layout in the stack frame:
///   +0  base_ptr   (start of stack scratch or mmap; ctrl starts here when split)
///   +8  length     (initialized row count)
///   +16 cap_rows   (allocated row capacity)
///   +24 map_bytes  (0 when empty or stack scratch; exact mmap len when mapped)
///   +32 cold_ptr   (precomputed start of cold sibling array, or 0)
///   +40 hot_ptr    (precomputed start of hot AoS array; equals base_ptr for flat AoS)
pub const base_ptr = 0;
pub const length = 8;
pub const cap_rows = 16;
pub const map_bytes = 24;
pub const cold_ptr = 32;
pub const hot_ptr = 40;
pub const desc_size = 48;
pub const stack_limit: u32 = 32768;
pub const huge_threshold: u32 = 2 * 1024 * 1024;

pub fn address(a: *A, dst: x.Reg, offset: i32) !void {
    try a.movRegReg(dst, .rbp);
    try a.addRegImm32(dst, offset);
}

pub fn clear(a: *A, offset: i32) !void {
    inline for (.{ base_ptr, length, cap_rows, map_bytes, cold_ptr, hot_ptr }) |k| {
        try a.movMemImm32(.rbp, offset + k, 0);
    }
}

fn linux(a: *A, nr: u32) !void {
    try a.movRegImm32(.rax, nr);
    try rt.raw(a, &.{ 0x0f, 0x05 });
}

pub const Labels = struct {
    /// rdi = desc*, rsi = cap_rows (u64 > 0), rdx = ctrl_stride, rcx = cold_stride,
    /// r8 = hot_stride, r9 = stack_ptr (0 if none).
    /// Returns rax = 0 on success, 1 on overflow or OOM.
    /// Preserves rbx, rbp, r12, r13, r14, r15.
    reserve: x.Label,
    /// rdi = desc*, rsi = needed_rows (u64 > 0), rdx = row_stride (flat AoS only).
    /// Returns rax = 0 on success, 1 on overflow or OOM.
    grow: x.Label,
    /// rdi = desc*. Releases mmap if map_bytes != 0 and clears desc.
    /// Preserves rbx, rbp, r12, r13, r14, r15.
    release: x.Label,

    pub fn init(a: *A) !Labels {
        return .{
            .reserve = try a.label(),
            .grow = try a.label(),
            .release = try a.label(),
        };
    }

    pub fn emit(l: Labels, a: *A) !void {
        try emitReserve(l, a);
        try emitGrow(l, a);
        try emitRelease(l, a);
    }

    fn emitReserve(l: Labels, a: *A) !void {
        const ok = try a.label();
        const fail = try a.label();
        const fail_pop = try a.label();
        const use_mmap = try a.label();
        const setup_ptrs = try a.label();
        const no_advice = try a.label();

        a.bind(l.reserve);
        // Quick skip if already enough capacity.
        try a.cmpRegMem(.rsi, .rdi, cap_rows);
        try a.jcc(.be, ok);
        // Reject negative / absurd row counts (>= 2^52) before multiplying.
        try a.movRegReg(.rax, .rsi);
        try a.shrRegImm8(.rax, 52);
        try a.jcc(.ne, fail);

        // Save callee-saved / caller args we need across syscalls.
        try a.push(.rbx);
        try a.push(.r12);
        try a.push(.rdi); // [rsp+16] = desc
        try a.push(.rsi); // [rsp+8]  = cap_rows
        try a.push(.r9); //  [rsp+0]  = stack_ptr

        // Compute aligned group sizes:
        // r10 = ctrl_bytes = align64(cap_rows * ctrl_stride)
        // r11 = cold_bytes = align64(cap_rows * cold_stride)
        // rbx = hot_bytes  = align64(cap_rows * hot_stride)
        // Check overflow via high-half of mul (64x64 -> 128) or cap_rows < 2^52 & stride <= 512 -> never overflows 64-bit!
        // Still check total_bytes < 2^60 so align4096 cannot wrap.
        try a.movRegReg(.r10, .rsi);
        try a.imulRegReg(.r10, .rdx);
        try a.addRegImm32(.r10, 63);
        try a.andRegImm32(.r10, -64);

        try a.movRegReg(.r11, .rsi);
        try a.imulRegReg(.r11, .rcx);
        try a.addRegImm32(.r11, 63);
        try a.andRegImm32(.r11, -64);

        try a.movRegReg(.rbx, .rsi);
        try a.imulRegReg(.rbx, .r8);
        try a.addRegImm32(.rbx, 63);
        try a.andRegImm32(.rbx, -64);

        // r12 = total_bytes = r10 + r11 + rbx
        try a.movRegReg(.r12, .r10);
        try a.addRegReg(.r12, .r11);
        try a.addRegReg(.r12, .rbx);
        try a.movRegReg(.rax, .r12);
        try a.shrRegImm8(.rax, 60);
        try a.jcc(.ne, fail_pop);

        // Zero-byte rows (e.g. all always-nil fields) need no mapping at all.
        const nonzero = try a.label();
        try a.cmpRegImm32(.r12, 0);
        try a.jcc(.ne, nonzero);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rcx, .rcx);
        try a.jmp(setup_ptrs);
        a.bind(nonzero);
        // If stack_ptr != 0 and total_bytes <= stack_limit (32 KiB), use stack scratch!
        try a.movRegMem(.rax, .rsp, 0); // stack_ptr
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.e, use_mmap);
        try a.cmpRegImm32(.r12, stack_limit);
        try a.jcc(.a, use_mmap);
        // Stack fast-path: map_bytes = 0, base = stack_ptr.
        try a.xorRegReg(.rcx, .rcx); // map_bytes = 0
        try a.jmp(setup_ptrs);

        a.bind(use_mmap);
        // Page-round total_bytes (NEVER round < 2 MiB up to 2 MiB!).
        try a.addRegImm32(.r12, 4095);
        try a.andRegImm32(.r12, -4096);
        try a.push(.r10);
        try a.push(.r11);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegReg(.rsi, .r12);
        try a.movRegImm32(.rdx, 3); // PROT_READ | PROT_WRITE
        try a.movRegImm32(.r10, 34); // MAP_PRIVATE | MAP_ANONYMOUS
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try linux(a, 9); // mmap
        try a.pop(.r11);
        try a.pop(.r10);
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.ae, fail_pop);
        try a.movRegReg(.rcx, .r12); // map_bytes

        // Apply MADV_HUGEPAGE + MADV_POPULATE_WRITE ONLY when natural map_bytes >= 2 MiB.
        try a.cmpRegImm32(.r12, huge_threshold);
        try a.jcc(.b, no_advice);
        try a.push(.rax);
        try a.push(.rcx);
        try a.push(.r10);
        try a.push(.r11);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rsi, .r12);
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try linux(a, 28);
        try a.movRegMem(.rdi, .rsp, 24);
        try a.movRegReg(.rsi, .r12);
        try a.movRegImm32(.rdx, 23); // MADV_POPULATE_WRITE
        try linux(a, 28);
        try a.pop(.r11);
        try a.pop(.r10);
        try a.pop(.rcx);
        try a.pop(.rax);
        a.bind(no_advice);

        a.bind(setup_ptrs);
        // rax = base_ptr, rcx = map_bytes, r10 = ctrl_bytes, r11 = cold_bytes
        try a.movRegMem(.rdi, .rsp, 16); // desc
        try a.movRegMem(.rsi, .rsp, 8); // cap_rows
        // If desc previously held an mmap, unmap it first (should not happen on fresh fill, safe if reused).
        const no_old = try a.label();
        try a.cmpQwordMemImm8(.rdi, map_bytes, 0);
        try a.jcc(.e, no_old);
        try a.push(.rax);
        try a.push(.rcx);
        try a.push(.r10);
        try a.push(.r11);
        try a.push(.rdi);
        try a.push(.rsi);
        try a.movRegMem(.rsi, .rdi, map_bytes);
        try a.movRegMem(.rdi, .rdi, base_ptr);
        try linux(a, 11); // munmap
        try a.pop(.rsi);
        try a.pop(.rdi);
        try a.pop(.r11);
        try a.pop(.r10);
        try a.pop(.rcx);
        try a.pop(.rax);
        a.bind(no_old);

        try a.movMemReg(.rdi, base_ptr, .rax);
        try a.movMemReg(.rdi, cap_rows, .rsi);
        try a.movMemReg(.rdi, map_bytes, .rcx);
        // cold_ptr = base_ptr + ctrl_bytes
        try a.movRegReg(.rdx, .rax);
        try a.addRegReg(.rdx, .r10);
        try a.movMemReg(.rdi, cold_ptr, .rdx);
        // hot_ptr = cold_ptr + cold_bytes
        try a.addRegReg(.rdx, .r11);
        try a.movMemReg(.rdi, hot_ptr, .rdx);

        try a.addRegImm32(.rsp, 24);
        try a.pop(.r12);
        try a.pop(.rbx);
        a.bind(ok);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(fail_pop);
        try a.addRegImm32(.rsp, 24);
        try a.pop(.r12);
        try a.pop(.rbx);
        a.bind(fail);
        try a.movRegImm32(.rax, 1);
        try a.ret();
    }

    fn emitGrow(l: Labels, a: *A) !void {
        const ok = try a.label();
        const fail = try a.label();
        const fail_pop = try a.label();
        const do_mmap = try a.label();
        const do_retry = try a.label();
        const mapped = try a.label();
        const no_adv = try a.label();

        a.bind(l.grow);
        // rdi = desc*, rsi = needed_rows, rdx = row_stride (> 0)
        try a.cmpRegMem(.rsi, .rdi, cap_rows);
        try a.jcc(.be, ok);
        try a.movRegReg(.rax, .rsi);
        try a.shrRegImm8(.rax, 52);
        try a.jcc(.ne, fail);

        try a.push(.rbx);
        try a.push(.r12);
        try a.push(.rdi); // desc
        try a.push(.rdx); // row_stride

        // Compute exact needed bytes = align4096(needed_rows * row_stride) -> rbx
        try a.movRegReg(.rbx, .rsi);
        try a.imulRegReg(.rbx, .rdx);
        try a.addRegImm32(.rbx, 4095);
        try a.andRegImm32(.rbx, -4096);

        // Check existing map_bytes
        try a.movRegMem(.r12, .rdi, map_bytes);
        try a.cmpRegImm32(.r12, 0);
        try a.jcc(.e, do_mmap);

        // Geometric x2 growth from old map_bytes (r12), clamped at least needed (rbx).
        try a.movRegReg(.rdx, .r12);
        try a.addRegReg(.rdx, .rdx);
        try a.cmpRegReg(.rdx, .rbx);
        try a.cmovccRegReg(.b, .rdx, .rbx);
        // rdx = desired new_size, rbx = exact min new_size
        a.bind(do_retry);
        try a.movRegMem(.rdi, .rsp, 8); // desc
        try a.movRegMem(.rdi, .rdi, base_ptr);
        try a.movRegReg(.rsi, .r12); // old_size
        try a.movRegImm32(.r10, 1); // MREMAP_MAYMOVE
        try a.push(.rdx);
        try linux(a, 25); // mremap
        try a.pop(.rdx);
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.b, mapped);
        try a.cmpRegReg(.rdx, .rbx);
        try a.jcc(.e, fail_pop);
        try a.movRegReg(.rdx, .rbx);
        try a.jmp(do_retry);

        a.bind(do_mmap);
        // Fresh mmap of exact needed bytes (or >= 4096).
        try a.movRegReg(.rdx, .rbx);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegReg(.rsi, .rdx);
        try a.push(.rdx);
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 34);
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try linux(a, 9);
        try a.pop(.rdx);
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.ae, fail_pop);

        a.bind(mapped);
        // rax = base_ptr, rdx = new_map_bytes
        try a.movRegMem(.rdi, .rsp, 8); // desc
        try a.movMemReg(.rdi, base_ptr, .rax);
        try a.movMemReg(.rdi, cold_ptr, .rax);
        try a.movMemReg(.rdi, hot_ptr, .rax);
        try a.movMemReg(.rdi, map_bytes, .rdx);
        // cap_rows = new_map_bytes / row_stride
        try a.push(.rax);
        try a.push(.rdx);
        try a.movRegReg(.rax, .rdx);
        try a.xorRegReg(.rdx, .rdx);
        try a.movRegMem(.rcx, .rsp, 16); // row_stride
        try rt.raw(a, &.{ 0x48, 0xf7, 0xf1 }); // div rcx
        try a.movMemReg(.rdi, cap_rows, .rax);
        try a.pop(.rdx);
        try a.pop(.rax);

        try a.cmpRegImm32(.rdx, huge_threshold);
        try a.jcc(.b, no_adv);
        try a.push(.rax);
        try a.push(.rdx);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rsi, .rdx);
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try linux(a, 28);
        try a.movRegMem(.rdi, .rsp, 8);
        try a.movRegMem(.rsi, .rsp, 0);
        try a.movRegImm32(.rdx, 23); // MADV_POPULATE_WRITE
        try linux(a, 28);
        try a.pop(.rdx);
        try a.pop(.rax);
        a.bind(no_adv);

        try a.addRegImm32(.rsp, 16);
        try a.pop(.r12);
        try a.pop(.rbx);
        a.bind(ok);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(fail_pop);
        try a.addRegImm32(.rsp, 16);
        try a.pop(.r12);
        try a.pop(.rbx);
        a.bind(fail);
        try a.movRegImm32(.rax, 1);
        try a.ret();
    }

    fn emitRelease(l: Labels, a: *A) !void {
        const done = try a.label();
        a.bind(l.release);
        try a.movRegMem(.rsi, .rdi, map_bytes);
        try a.cmpRegImm32(.rsi, 0);
        try a.jcc(.e, done);
        try a.push(.rdi);
        try a.movRegMem(.rdi, .rdi, base_ptr);
        try linux(a, 11); // munmap
        try a.pop(.rdi);
        try a.xorRegReg(.rax, .rax);
        inline for (.{ base_ptr, length, cap_rows, map_bytes, cold_ptr, hot_ptr }) |k| {
            try a.movMemReg(.rdi, k, .rax);
        }
        a.bind(done);
        try a.ret();
    }
};
