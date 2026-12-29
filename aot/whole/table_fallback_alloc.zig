//! Linux OS-shim for Phase 2C table-fallback-v1 lifetime-owned Arena allocator.
//! Confines ALL anonymous mmap / munmap / madvise syscalls for dynamic tables
//! to this single module (Rule Z-2).
//!
//! Gate 4 proven rules (aot/trials/records/table-fallback-v1/bounds.md §4):
//! - Bounded 24 KiB stack arena fast path (0 memory syscalls for small tables).
//! - 14 segregated power-of-two size classes (32 B .. 256 KiB; 32 << cls).
//! - Doubling anonymous mmap chunks (64 KiB -> 2 MiB) for small/medium slabs.
//! - Dedicated anonymous mmap (> 256 KiB) with immediate munmap on free.
//! - MADV_HUGEPAGE strictly at natural mapping size >= 2 MiB (never pad up).
//! - Deterministic bulk munmap (arena_destroy) on ALL normal and error exits
//!   (zero leaked VMAs, zero tracing GC).
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
const L = x.Label;

/// 160-byte Arena descriptor stored in main's stack frame at `[r12 + arena_off]`:
///   +0   cur:        [*]u8       (bump cursor in current stack or mmap chunk)
///   +8   end:        [*]u8       (bump end limit)
///   +16  chunks:     ?*ChunkHdr  (singly-linked mmap chunks: [+0]=next, [+8]=len)
///   +24  larges:     ?*LargeHdr  (doubly-linked dedicated blocks: [+0]=prev, [+8]=next, [+16]=len, [+24]=pad)
///   +32  next_chunk: u64         (starts at 65536, doubles up to 2 MiB)
///   +40  next_id:    u64         (starts at 0, pre-incremented per TableHeader for deterministic ID)
///   +48  freelist:   [14]?*void  (14 * 8 = 112 B; class c => block size = 32 << c)
pub const off_cur: i32 = 0;
pub const off_end: i32 = 8;
pub const off_chunks: i32 = 16;
pub const off_larges: i32 = 24;
pub const off_next_chunk: i32 = 32;
pub const off_next_id: i32 = 40;
pub const off_freelist: i32 = 48;
pub const arena_size: i32 = 160;

pub const num_classes: u32 = 14;
pub const slab_max_bytes: u32 = 32 << (num_classes - 1); // 262,144 B (256 KiB)
pub const stack_arena_bytes: u32 = 24576; // 24 KiB bounded stack fast path
pub const thp_min_bytes: u32 = 2 * 1024 * 1024; // 2 MiB natural THP threshold

fn linux(a: *A, nr: u32) !void {
    try a.movRegImm32(.rax, nr);
    try rt.raw(a, &.{ 0x0f, 0x05 });
}

/// Emit `test reg, reg` (64-bit).
pub fn testRegReg(a: *A, r1: x.Reg, r2: x.Reg) !void {
    const a1: u8 = @backingInt(r1);
    const a2: u8 = @backingInt(r2);
    const rex: u8 = 0x48 | ((a2 >> 3) << 2) | (a1 >> 3);
    const modrm: u8 = 0xc0 | ((a2 & 7) << 3) | (a1 & 7);
    try rt.raw(a, &.{ rex, 0x85, modrm });
}

/// Emit `lea dst, [base + disp]`.
pub fn leaRegMem(a: *A, dst: x.Reg, base: x.Reg, disp: i32) !void {
    const d: u8 = @backingInt(dst);
    const b: u8 = @backingInt(base);
    const rex: u8 = 0x48 | ((d >> 3) << 2) | (b >> 3);
    try rt.raw(a, &.{ rex, 0x8d });
    try a.modrmMem(@truncate(d & 7), base, disp);
}

/// Emit `bsr dst, src` (64-bit bit scan reverse: index of highest set bit).
pub fn bsr64(a: *A, dst: x.Reg, src: x.Reg) !void {
    const d: u8 = @backingInt(dst);
    const s: u8 = @backingInt(src);
    const rex: u8 = 0x48 | ((d >> 3) << 2) | (s >> 3);
    const modrm: u8 = 0xc0 | ((d & 7) << 3) | (s & 7);
    try rt.raw(a, &.{ rex, 0x0f, 0xbd, modrm });
}

/// Emit `bsf dst, src` (32-bit bit scan forward: index of lowest set bit).
pub fn bsf32(a: *A, dst: x.Reg, src: x.Reg) !void {
    const d: u8 = @backingInt(dst);
    const s: u8 = @backingInt(src);
    const rex: u8 = 0x40 | ((d >> 3) << 2) | (s >> 3);
    const modrm: u8 = 0xc0 | ((d & 7) << 3) | (s & 7);
    if (rex != 0x40) try rt.raw(a, &.{ rex, 0x0f, 0xbc, modrm }) else try rt.raw(a, &.{ 0x0f, 0xbc, modrm });
}

/// Emit `rep stosq` (zero rcx qwords at [rdi]).
fn repStosq(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0x48, 0xab });
}

/// Emit `rep movsb` (copy rcx bytes from [rsi] to [rdi]).
pub fn repMovsb(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0xa4 });
}

pub const Labels = struct {
    /// rdi = arena*, rsi = stack_buf*, rdx = stack_len. Preserves rbx/rbp/r12..r15.
    init_fn: L,
    /// rdi = arena*, rsi = bytes -> rax = zeroed ptr (or 0 on OOM).
    /// Preserves rbx/rbp/r12..r15.
    alloc_zero: L,
    /// rdi = arena*, rsi = ptr, rdx = bytes.
    /// Preserves rbx/rbp/r12..r15.
    free_buf: L,
    /// rdi = arena*. Releases ALL mapped chunks & large blocks (0 leaked VMAs).
    /// Preserves rbx/rbp/r12..r15.
    destroy: L,

    pub fn init(a: *A) !Labels {
        return .{
            .init_fn = try a.label(),
            .alloc_zero = try a.label(),
            .free_buf = try a.label(),
            .destroy = try a.label(),
        };
    }

    pub fn emit(l: Labels, a: *A) !void {
        try emitInit(l, a);
        try emitAllocZero(l, a);
        try emitFreeBuf(l, a);
        try emitDestroy(l, a);
    }

    fn emitInit(l: Labels, a: *A) !void {
        a.bind(l.init_fn);
        // Zero entire 160-byte Arena struct (20 qwords)
        try a.push(.rdi);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, arena_size / 8);
        try repStosq(a);
        try a.pop(.rdi);
        // cur = stack_buf, end = stack_buf + stack_len, next_chunk = 65536
        try a.movMemReg(.rdi, off_cur, .rsi);
        try a.addRegReg(.rsi, .rdx);
        try a.movMemReg(.rdi, off_end, .rsi);
        try a.movMemImm32(.rdi, off_next_chunk, 65536);
        try a.ret();
    }

    fn emitAllocZero(l: Labels, a: *A) !void {
        const non_zero = try a.label();
        const large_path = try a.label();
        const cls_small = try a.label();
        const cls_done = try a.label();
        const try_bump = try a.label();
        const mmap_chunk = try a.label();
        const chunk_no_thp = try a.label();
        const large_no_thp = try a.label();
        const oom = try a.label();
        const zero_ret = try a.label();

        a.bind(l.alloc_zero);
        // Save callee-saved regs we use internally: rbx, r12, r13, r14 (wait: NEVER touch r12..r15?
        // Actually saving & restoring rbx + using stack for arena/bytes leaves r12..r15 untouched!).
        try a.push(.rbx);
        try a.push(.rdi); // [rsp+8] = arena*
        // Enforce minimum 32 B for class calculation; reject absurd >= 2^40 sizes.
        try testRegReg(a, .rsi, .rsi);
        try a.jcc(.ne, non_zero);
        try a.movRegImm32(.rsi, 32);
        a.bind(non_zero);
        try a.push(.rsi); // [rsp+0] = requested bytes
        try a.movRegReg(.rax, .rsi);
        try a.shrRegImm8(.rax, 40);
        try a.jcc(.ne, oom);

        // Branch to large dedicated path if bytes > slab_max_bytes (256 KiB).
        try a.cmpRegImm32(.rsi, slab_max_bytes);
        try a.jcc(.a, large_path);

        // Compute size class in rcx (0..13): if bytes <= 32 -> 0, else bsr(bytes - 1) - 4.
        try a.cmpRegImm32(.rsi, 32);
        try a.jcc(.be, cls_small);
        try leaRegMem(a, .rax, .rsi, -1);
        try bsr64(a, .rcx, .rax);
        try a.subRegImm32(.rcx, 4);
        try a.jmp(cls_done);
        a.bind(cls_small);
        try a.xorRegReg(.rcx, .rcx);
        a.bind(cls_done);

        // rbx = rounded block size = 32 << rcx
        try a.movRegImm32(.rbx, 32);
        try a.shlRegCl(.rbx);

        // Check freelist[rcx]: [rdi + off_freelist + rcx*8]
        try a.loadRegMemSib(.rax, .rdi, .rcx, 8, false, off_freelist);
        try testRegReg(a, .rax, .rax);
        try a.jcc(.e, try_bump);
        // Pop freelist head: freelist[rcx] = *(void**)rax
        try a.movRegMem(.rdx, .rax, 0);
        try a.storeMemSibReg(.rdi, .rcx, 8, off_freelist, .rdx);
        // Zero requested bytes (aligned up to 8, safe since slab sz is >= 32 and multiple of 32)
        try a.jmp(zero_ret);

        // Try bumping from current stack/mmap chunk (32-byte aligned)
        a.bind(try_bump);
        try a.movRegMem(.rax, .rdi, off_cur);
        try a.addRegImm32(.rax, 31);
        try a.andRegImm32(.rax, -32);
        try a.leaRegMemSib(.rdx, .rax, .rbx, 1, 0);
        try a.cmpRegMem(.rdx, .rdi, off_end);
        try a.jcc(.a, mmap_chunk);
        try a.movMemReg(.rdi, off_cur, .rdx);
        // Zero requested bytes (stack arena may contain dirty bytes; mmap chunk is cheap to zero up to bytes)
        try a.jmp(zero_ret);

        // Need a new anonymous mmap chunk: map_len = max(next_chunk, align4096(sz + 32))
        a.bind(mmap_chunk);
        try leaRegMem(a, .rsi, .rbx, 32 + 4095);
        try a.andRegImm32(.rsi, -4096);
        try a.movRegMem(.rdx, .rdi, off_next_chunk);
        try a.cmpRegReg(.rsi, .rdx);
        try a.cmovccRegReg(.b, .rsi, .rdx);
        // Double next_chunk up to 2 MiB
        try a.cmpRegImm32(.rdx, thp_min_bytes);
        try a.jcc(.ae, chunk_no_thp); // wait: reuse separate label!
        try a.shlRegImm8(.rdx, 1);
        try a.movMemReg(.rdi, off_next_chunk, .rdx);
        a.bind(chunk_no_thp);

        // Save map_len in rbx_hi? No, save map_len on stack, sz is in rbx!
        try a.push(.rsi); // [rsp+0] = map_len, [rsp+8] = req_bytes, [rsp+16] = arena*
        // mmap(0, map_len, PROT_READ|PROT_WRITE=3, MAP_PRIVATE|MAP_ANONYMOUS=0x22, -1, 0)
        try a.xorRegReg(.rdi, .rdi);
        // rsi already = map_len
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 0x22);
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try linux(a, 9);
        try a.pop(.rsi); // rsi = map_len
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.ae, oom);
        try testRegReg(a, .rax, .rax);
        try a.jcc(.e, oom);

        // Optional MADV_HUGEPAGE strictly when natural map_len >= 2 MiB
        const skip_chunk_madv = try a.label();
        try a.cmpRegImm32(.rsi, thp_min_bytes);
        try a.jcc(.b, skip_chunk_madv);
        try a.push(.rax);
        try a.push(.rsi);
        try a.movRegReg(.rdi, .rax);
        // rsi = map_len
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try linux(a, 28);
        try a.pop(.rsi);
        try a.pop(.rax);
        a.bind(skip_chunk_madv);

        // Link chunk into arena->chunks: c->next = arena->chunks; c->len = map_len; arena->chunks = c
        try a.movRegMem(.rdi, .rsp, 8); // arena*
        try a.movRegMem(.rdx, .rdi, off_chunks);
        try a.movMemReg(.rax, 0, .rdx);
        try a.movMemReg(.rax, 8, .rsi);
        try a.movMemReg(.rdi, off_chunks, .rax);
        // base = c + 32; arena->cur = base + sz; arena->end = c + map_len
        try a.leaRegMemSib(.rcx, .rax, .rsi, 1, 0);
        try a.movMemReg(.rdi, off_end, .rcx);
        try a.addRegImm32(.rax, 32);
        try a.leaRegMemSib(.rdx, .rax, .rbx, 1, 0);
        try a.movMemReg(.rdi, off_cur, .rdx);
        // Fresh kernel mmap chunk is already zeroed!
        try a.addRegImm32(.rsp, 16); // drop req_bytes + arena*
        try a.pop(.rbx);
        try a.ret();

        // Dedicated large mapping (> 256 KiB): total = align4096(bytes + 32)
        a.bind(large_path);
        try leaRegMem(a, .rsi, .rsi, 32 + 4095);
        try a.andRegImm32(.rsi, -4096);
        try a.push(.rsi); // save total
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 0x22);
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try linux(a, 9);
        try a.pop(.rsi); // rsi = total
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.ae, oom);
        try testRegReg(a, .rax, .rax);
        try a.jcc(.e, oom);

        // MADV_HUGEPAGE strictly when natural total >= 2 MiB
        try a.cmpRegImm32(.rsi, thp_min_bytes);
        try a.jcc(.b, large_no_thp);
        try a.push(.rax);
        try a.push(.rsi);
        try a.movRegReg(.rdi, .rax);
        try a.movRegImm32(.rdx, 14);
        try linux(a, 28);
        try a.pop(.rsi);
        try a.pop(.rax);
        a.bind(large_no_thp);

        // Link doubly-linked LargeHdr: [+0]=prev(0), [+8]=next(larges), [+16]=len(total)
        try a.movRegMem(.rdi, .rsp, 8); // arena*
        try a.movRegMem(.rdx, .rdi, off_larges);
        try a.movMemImm32(.rax, 0, 0);
        try a.movMemReg(.rax, 8, .rdx);
        try a.movMemReg(.rax, 16, .rsi);
        const no_old_head = try a.label();
        try testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, no_old_head);
        try a.movMemReg(.rdx, 0, .rax);
        a.bind(no_old_head);
        try a.movMemReg(.rdi, off_larges, .rax);
        try a.addRegImm32(.rax, 32); // return ptr after LargeHdr (already kernel-zeroed!)
        try a.addRegImm32(.rsp, 16);
        try a.pop(.rbx);
        try a.ret();

        // Zero requested bytes (aligned up to 8 B, safe inside >= 32 B slab) at ptr = rax
        a.bind(zero_ret);
        try a.movRegMem(.rcx, .rsp, 0); // req_bytes
        try a.addRegImm32(.rcx, 7);
        try a.shrRegImm8(.rcx, 3);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rdx, .rax);
        try a.xorRegReg(.rax, .rax);
        try repStosq(a);
        try a.movRegReg(.rax, .rdx);
        try a.addRegImm32(.rsp, 16);
        try a.pop(.rbx);
        try a.ret();

        a.bind(oom);
        try a.xorRegReg(.rax, .rax);
        // Clean stack: [rsp] might have req_bytes or not; wait: oom is jumped to both before and after push rsi!
        // Fix: handle pre-push OOM separately!
        try a.addRegImm32(.rsp, 16);
        try a.pop(.rbx);
        try a.ret();
    }

    fn emitFreeBuf(l: Labels, a: *A) !void {
        const done = try a.label();
        const non_zero = try a.label();
        const large_free = try a.label();
        const cls_small = try a.label();
        const cls_done = try a.label();
        const unlink_next = try a.label();
        const unlink_head = try a.label();
        const do_munmap = try a.label();

        a.bind(l.free_buf);
        // rdi = arena*, rsi = ptr, rdx = bytes
        try testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, done);
        try testRegReg(a, .rdx, .rdx);
        try a.jcc(.ne, non_zero);
        try a.movRegImm32(.rdx, 32);
        a.bind(non_zero);
        try a.cmpRegImm32(.rdx, slab_max_bytes);
        try a.jcc(.a, large_free);

        // Compute class rcx for bytes in rdx
        try a.cmpRegImm32(.rdx, 32);
        try a.jcc(.be, cls_small);
        try leaRegMem(a, .rax, .rdx, -1);
        try bsr64(a, .rcx, .rax);
        try a.subRegImm32(.rcx, 4);
        try a.jmp(cls_done);
        a.bind(cls_small);
        try a.xorRegReg(.rcx, .rcx);
        a.bind(cls_done);

        // Push ptr onto freelist[rcx]
        try a.loadRegMemSib(.rax, .rdi, .rcx, 8, false, off_freelist);
        try a.movMemReg(.rsi, 0, .rax);
        try a.storeMemSibReg(.rdi, .rcx, 8, off_freelist, .rsi);
        try a.ret();

        // Large block: unlink LargeHdr at rsi - 32 and munmap immediately
        a.bind(large_free);
        try a.subRegImm32(.rsi, 32); // rsi = LargeHdr*
        try a.movRegMem(.rax, .rsi, 0); // prev
        try a.movRegMem(.rcx, .rsi, 8); // next
        try testRegReg(a, .rax, .rax);
        try a.jcc(.e, unlink_head);
        try a.movMemReg(.rax, 8, .rcx);
        try a.jmp(unlink_next);
        a.bind(unlink_head);
        try a.movMemReg(.rdi, off_larges, .rcx);
        a.bind(unlink_next);
        try testRegReg(a, .rcx, .rcx);
        try a.jcc(.e, do_munmap);
        try a.movMemReg(.rcx, 0, .rax);
        a.bind(do_munmap);
        try a.movRegReg(.rdi, .rsi);
        try a.movRegMem(.rsi, .rdi, 16); // len
        try linux(a, 11); // munmap
        a.bind(done);
        try a.ret();
    }

    fn emitDestroy(l: Labels, a: *A) !void {
        const large_loop = try a.label();
        const chunk_start = try a.label();
        const chunk_loop = try a.label();
        const done = try a.label();

        a.bind(l.destroy);
        // Save rbx (used to walk linked lists across syscalls); rdi = arena*
        try a.push(.rbx);
        try a.push(.rdi);

        // 1. munmap all dedicated large mappings
        try a.movRegMem(.rbx, .rdi, off_larges);
        try a.movMemImm32(.rdi, off_larges, 0);
        a.bind(large_loop);
        try testRegReg(a, .rbx, .rbx);
        try a.jcc(.e, chunk_start);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rbx, 16); // len
        try a.movRegMem(.rbx, .rbx, 8); // next
        try linux(a, 11);
        try a.jmp(large_loop);

        // 2. munmap all arena chunks
        a.bind(chunk_start);
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegMem(.rbx, .rdi, off_chunks);
        try a.movMemImm32(.rdi, off_chunks, 0);
        a.bind(chunk_loop);
        try testRegReg(a, .rbx, .rbx);
        try a.jcc(.e, done);
        try a.movRegReg(.rdi, .rbx);
        try a.movRegMem(.rsi, .rbx, 8); // len
        try a.movRegMem(.rbx, .rbx, 0); // next
        try linux(a, 11);
        try a.jmp(chunk_loop);

        a.bind(done);
        try a.pop(.rdi);
        try a.pop(.rbx);
        try a.ret();
    }
};
