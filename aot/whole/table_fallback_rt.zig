//! General lifetime-owned dynamic Table runtime in x86-64-v3 for Phase 2C
//! table-fallback-v1 (100% deterministic lifetimes, ZERO tracing GC).
//!
//! Gate 4 proven rules (aot/trials/records/table-fallback-v1/bounds.md §4):
//! - Stable 64 B TableHeader with deterministic monotonic `id` (ASLR-independent).
//! - Split `9 B/entry` dense array part (`u64 bits[cap] + u8 tags[cap]`),
//!   init at cap=16 for 0<=k<16, doubling when >= 50% occupied + hash migration.
//! - Small `cap == 8` inline 24 B/slot hash with backward-shift delete (0 tombstones).
//! - Seamless upgrade at > 6 hash keys to `18 B/slot` 16-byte SSE2 SwissTable:
//!   `[ctrl: cap+16][tags: cap][kvs: 16*cap]`, `CTRL_EMPTY=0x00`, `13/16` load,
//!   Abseil `was_never_full` deletion, in-place compaction vs 2x growth.
//! - Integer-only IEEE-754 key canonicalization (`-0.0 -> 0`, exact integral
//!   `f64 in [-2^63, 2^63) -> i64`, `nil -> KEY_NIL`, `NaN -> KEY_NAN`).
//! - Exact Lua 5.4 `#t` border semantics (O(1) dense fast path excluding key 0,
//!   binary search in array, exponential+binary search in hash).
//! - Deterministic `table_clear_reuse` (loop-scratch O(1) reset) and recursive
//!   `table_drop` (`HDR_OWNS_CHILDREN` automatic reclamation).
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const alloc = @import("table_fallback_alloc.zig");
const q = @import("table_fallback_proof.zig");
const A = x.Assembler;
const L = x.Label;

pub const hdr_arr_buf: i32 = 0;
pub const hdr_arr_cap: i32 = 8;
pub const hdr_arr_live: i32 = 12;
pub const hdr_hash_buf: i32 = 16;
pub const hdr_hash_cap: i32 = 24;
pub const hdr_hash_live: i32 = 28;
pub const hdr_hash_used: i32 = 32;
pub const hdr_flags: i32 = 36;
pub const hdr_ext_size: i32 = 40;
pub const hdr_ext_hashed: i32 = 44;
pub const hdr_ext_thresh: i32 = 48;
pub const hdr_id: i32 = 56;
pub const hdr_size: u32 = 64;

pub const flag_owns_children: u16 = 1;
pub const flag_is_swiss: u16 = 2;

pub const key_ok: u32 = 0;
pub const key_nil: u32 = 1;
pub const key_nan: u32 = 2;
pub const status_oom: u32 = 4;

// Small inline hash: 8 slots * 24 B = 192 B
const small_cap: u32 = 8;
const small_slot_bytes: u32 = 24;
const small_total_bytes: u32 = small_cap * small_slot_bytes; // 192

// SSE2 encoding helpers (keeps src/x64.zig untouched)
fn pxorXmm2Xmm2(a: *A) !void {
    try rt.raw(a, &.{ 0x66, 0x0f, 0xef, 0xd2 });
}

/// Broadcast low byte of eax into all 16 bytes of xmm1.
fn broadcastEaxToXmm1(a: *A) !void {
    try rt.raw(a, &.{
        0x66, 0x0f, 0x6e, 0xc8, // movd xmm1, eax
        0x66, 0x0f, 0x60, 0xc9, // punpcklbw xmm1, xmm1
        0x66, 0x0f, 0x61, 0xc9, // punpcklwd xmm1, xmm1
        0x66, 0x0f, 0x70, 0xc9, 0x00, // pshufd xmm1, xmm1, 0
    });
}

/// Emit `movdqu xmm0, [base]` where `base` is rax/rcx/rdx/rsi/rdi/r8..r11 (not rsp/rbp/r12/r13).
fn movdquXmm0Base(a: *A, base: x.Reg) !void {
    const b: u8 = @backingInt(base);
    if (b >= 8) {
        try rt.raw(a, &.{ 0xf3, 0x41, 0x0f, 0x6f, b & 7 });
    } else {
        try rt.raw(a, &.{ 0xf3, 0x0f, 0x6f, b & 7 });
    }
}

/// Emit `movdqa xmm3, xmm0; pcmpeqb xmm3, xmm1; pmovmskb eax, xmm3`.
fn matchXmm0WithXmm1ToEax(a: *A) !void {
    try rt.raw(a, &.{
        0x66, 0x0f, 0x6f, 0xd8, // movdqa xmm3, xmm0
        0x66, 0x0f, 0x74, 0xd9, // pcmpeqb xmm3, xmm1
        0x66, 0x0f, 0xd7, 0xc3, // pmovmskb eax, xmm3
    });
}

/// Emit `pcmpeqb xmm0, xmm2; pmovmskb eax, xmm0` (clobbers xmm0; xmm2 must be 0).
fn matchXmm0EmptyToEax(a: *A) !void {
    try rt.raw(a, &.{
        0x66, 0x0f, 0x74, 0xc2, // pcmpeqb xmm0, xmm2
        0x66, 0x0f, 0xd7, 0xc0, // pmovmskb eax, xmm0
    });
}

/// Emit `bsr ecx, eax` (32-bit bit scan reverse).
fn bsr32EcxEax(a: *A) !void {
    try rt.raw(a, &.{ 0x0f, 0xbd, 0xc8 });
}

/// Emit `rep stosb` (fill rcx bytes at [rdi] with al).
fn repStosb(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0xaa });
}

/// Emit `rep stosq` (fill rcx qwords at [rdi] with rax).
fn repStosq(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0x48, 0xab });
}

/// Emit `test reg32, imm32` or `test reg, imm8` using x.Assembler.testRegImm32.
fn writeCtrlMirror(a: *A, ctrl_base: x.Reg, slot: x.Reg, cap: x.Reg, val_reg: x.Reg) !void {
    // ctrl_base[slot] = val_reg (low byte); if (slot < 16) ctrl_base[cap + slot] = val_reg
    const no_mirror = try a.label();
    try a.storeMemSibReg(ctrl_base, slot, 1, 0, val_reg);
    try a.cmpRegImm32(slot, 16);
    try a.jcc(.ae, no_mirror);
    try a.leaRegMemSib(.rax, cap, slot, 1, 0);
    try a.storeMemSibReg(ctrl_base, .rax, 1, 0, val_reg);
    a.bind(no_mirror);
}

pub const Labels = struct {
    /// rdi=kbits, rsi=ktag -> rax=status(0/1/2), rdi=norm_kbits, rsi=norm_ktag
    canon_key: L,
    /// rdi=kbits, rsi=ktag -> rax=u64 hash. Preserves rdi, rsi, rbx, rbp, r12..r15.
    hash_key: L,
    /// rdi=arena*, rsi=flags -> rax=hdr* (or 0 on OOM).
    table_new: L,
    /// rdi=hdr*, rsi=kbits, rdx=ktag -> rax=vbits, rdx=vtag.
    table_get: L,
    /// rdi=arena*, rsi=hdr*, rdx=kbits, rcx=ktag, r8=vbits, r9=vtag -> rax=status(0/1/2/4).
    table_set: L,
    /// rdi=hdr* -> rax=i64 border.
    table_len: L,
    /// rdi=arena*, rsi=hdr* -> void (O(1) loop-scratch reset).
    table_clear_reuse: L,
    /// rdi=arena*, rsi=hdr* -> void (recursive drop if HDR_OWNS_CHILDREN).
    table_drop: L,
    /// Internal: rdi=arena*, rsi=hdr*, rdx=new_cap -> rax=status(0/4).
    swiss_rehash: L,
    /// Internal: rdi=hdr*, rsi=kbits, rdx=ktag -> updates logical extent on new key insert.
    ext_on_insert: L,
    /// Internal: rdi=hdr*, rsi=kbits, rdx=ktag -> updates logical extent on existing key overwrite (only k==ext_size or ext_size==0&&k==1).
    ext_on_overwrite: L,
    /// Internal: rdi=hdr*, rsi=kbits, rdx=ktag -> updates logical extent on existing key delete.
    ext_on_delete: L,
    /// Shared numeric comparison (`dense_loop_compare.emit`).
    compare_num: L,
    /// Shared float floor modulo (`cli_arith_mod.emit`).
    float_mod: L,

    pub fn init(a: *A) !Labels {
        return .{
            .canon_key = try a.label(),
            .hash_key = try a.label(),
            .table_new = try a.label(),
            .table_get = try a.label(),
            .table_set = try a.label(),
            .table_len = try a.label(),
            .table_clear_reuse = try a.label(),
            .table_drop = try a.label(),
            .swiss_rehash = try a.label(),
            .ext_on_insert = try a.label(),
            .ext_on_overwrite = try a.label(),
            .ext_on_delete = try a.label(),
            .compare_num = try a.label(),
            .float_mod = try a.label(),
        };
    }

    pub fn emit(l: Labels, a: *A, al: alloc.Labels) !void {
        try emitCanonKey(l, a);
        try emitHashKey(l, a);
        try emitTableNew(l, a, al);
        try emitTableGet(l, a);
        try emitSwissRehash(l, a, al);
        try emitExtOnInsert(l, a);
        try emitExtOnDelete(l, a);
        try emitTableSet(l, a, al);
        try emitTableLen(l, a);
        try emitTableClearReuse(l, a);
        try emitTableDrop(l, a, al);
        a.bind(l.compare_num);
        try @import("dense_loop_compare.zig").emit(a);
        a.bind(l.float_mod);
        try @import("cli_arith_mod.zig").emit(a);
    }

    fn emitCanonKey(l: Labels, a: *A) !void {
        const not_nil = try a.label();
        const is_f64 = try a.label();
        const is_zero = try a.label();
        const is_nan = try a.label();
        const exp_1086 = try a.label();
        const shift_left = try a.label();
        const apply_sign = try a.label();
        const keep_ok = try a.label();

        a.bind(l.canon_key);
        try a.cmpRegImm32(.rsi, q.tag_nil);
        try a.jcc(.ne, not_nil);
        try a.movRegImm32(.rax, key_nil);
        try a.ret();

        a.bind(not_nil);
        try a.cmpRegImm32(.rsi, q.tag_f64);
        try a.jcc(.e, is_f64);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(is_f64);
        // rcx = abs_bits = rdi & 0x7fff_ffff_ffff_ffff
        try a.movRegReg(.rcx, .rdi);
        try a.shlRegImm8(.rcx, 1);
        try a.shrRegImm8(.rcx, 1);
        try a.jcc(.e, is_zero);

        // NaN check: abs_bits > 0x7ff0_0000_0000_0000
        try a.movRegImm64(.rdx, 0x7ff0_0000_0000_0000);
        try a.cmpRegReg(.rcx, .rdx);
        try a.jcc(.a, is_nan);

        // exp = abs_bits >> 52
        try a.movRegReg(.rax, .rcx);
        try a.shrRegImm8(.rax, 52);
        try a.cmpRegImm32(.rax, 1023);
        try a.jcc(.b, keep_ok);
        try a.cmpRegImm32(.rax, 1086);
        try a.jcc(.a, keep_ok);
        try a.jcc(.e, exp_1086);

        // 1023 <= exp <= 1085: e = exp - 1023 (0..62)
        try a.subRegImm32(.rax, 1023);
        // m = (abs_bits & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000
        try a.movRegImm64(.r8, 0x000f_ffff_ffff_ffff);
        try a.andRegReg(.r8, .rcx);
        try a.movRegImm64(.r9, 0x0010_0000_0000_0000);
        try a.orRegReg(.r8, .r9);

        try a.cmpRegImm32(.rax, 52);
        try a.jcc(.ae, shift_left);

        // e < 52: f = 52 - e (1..52); check low f bits are 0
        try a.movRegImm32(.rdx, 52);
        try a.subRegReg(.rdx, .rax); // rdx = f
        try a.movRegImm32(.rcx, 64);
        try a.subRegReg(.rcx, .rdx); // rcx = 64 - f
        try a.movRegReg(.r9, .r8);
        try a.shlRegCl(.r9);
        try alloc.testRegReg(a, .r9, .r9);
        try a.jcc(.ne, keep_ok);
        try a.movRegReg(.rcx, .rdx);
        try a.shrRegCl(.r8);
        try a.jmp(apply_sign);

        a.bind(shift_left);
        try a.movRegReg(.rcx, .rax);
        try a.subRegImm32(.rcx, 52);
        try a.shlRegCl(.r8);

        a.bind(apply_sign);
        try alloc.testRegReg(a, .rdi, .rdi);
        const pos = try a.label();
        try a.jcc(.ns, pos);
        try a.negReg(.r8);
        a.bind(pos);
        try a.movRegReg(.rdi, .r8);
        try a.movRegImm32(.rsi, q.tag_i64);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(exp_1086);
        try a.movRegImm64(.rdx, @bitCast(@as(u64, 0xc3e0_0000_0000_0000)));
        try a.cmpRegReg(.rdi, .rdx);
        try a.jcc(.ne, keep_ok);
        try a.movRegImm64(.rdi, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
        try a.movRegImm32(.rsi, q.tag_i64);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(is_zero);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rsi, q.tag_i64);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(is_nan);
        try a.movRegImm32(.rax, key_nan);
        try a.ret();

        a.bind(keep_ok);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
    }

    fn emitHashKey(l: Labels, a: *A) !void {
        // rdi = kbits, rsi = ktag -> rax = SplitMix64(seed)
        // For TAG_TABLE, use deterministic monotonic [rdi + hdr_id] (ASLR-independent!).
        const not_tbl = try a.label();
        a.bind(l.hash_key);
        try a.movRegReg(.rax, .rdi);
        try a.cmpRegImm32(.rsi, q.tag_table);
        try a.jcc(.ne, not_tbl);
        try a.movRegMem(.rax, .rdi, hdr_id);
        a.bind(not_tbl);
        // Mix tag into seed: rax ^= (rsi * 0x9e3779b97f4a7c15)
        try a.movRegImm64(.rcx, @bitCast(@as(u64, 0x9e37_79b9_7f4a_7c15)));
        try a.imulRegReg(.rcx, .rsi);
        try a.xorRegReg(.rax, .rcx);
        // SplitMix64 finalizer
        try a.movRegReg(.rcx, .rax);
        try a.shrRegImm8(.rcx, 30);
        try a.xorRegReg(.rax, .rcx);
        try a.movRegImm64(.rcx, @bitCast(@as(u64, 0xbf58_476d_1ce4_e5b9)));
        try a.imulRegReg(.rax, .rcx);
        try a.movRegReg(.rcx, .rax);
        try a.shrRegImm8(.rcx, 27);
        try a.xorRegReg(.rax, .rcx);
        try a.movRegImm64(.rcx, @bitCast(@as(u64, 0x94d0_49bb_1331_11eb)));
        try a.imulRegReg(.rax, .rcx);
        try a.movRegReg(.rcx, .rax);
        try a.shrRegImm8(.rcx, 31);
        try a.xorRegReg(.rax, .rcx);
        try a.ret();
    }

    fn emitTableNew(l: Labels, a: *A, al: alloc.Labels) !void {
        // rdi = arena*, rsi = flags -> rax = hdr* (or 0 on OOM)
        const oom = try a.label();
        a.bind(l.table_new);
        try a.push(.rdi);
        try a.push(.rsi);
        try a.movRegImm32(.rsi, hdr_size);
        try rt.call(a, al.alloc_zero);
        try a.pop(.rsi);
        try a.pop(.rdi);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, oom);
        // hdr->flags = rsi (16-bit); hdr->ext_thresh = 4 (matching src/table.zig)
        try a.storeMemReg(.rax, 2, hdr_flags, .rsi);
        try a.movRegImm32(.rcx, 4);
        try a.movMemReg32(.rax, hdr_ext_thresh, .rcx);
        // id = ++arena->next_id
        try a.movRegMem(.rcx, .rdi, alloc.off_next_id);
        try a.incReg(.rcx);
        try a.movMemReg(.rdi, alloc.off_next_id, .rcx);
        try a.movMemReg(.rax, hdr_id, .rcx);
        a.bind(oom);
        try a.ret();
    }

    fn emitTableGet(l: Labels, a: *A) !void {
        // rdi = hdr*, rsi = kbits, rdx = ktag -> rax = vbits, rdx = vtag
        // Preserves rbx, rbp, r12..r15.
        const need_canon = try a.label();
        const after_canon = try a.label();
        const check_hash = try a.label();
        const swiss_probe = try a.label();
        const small_loop = try a.label();
        const small_next = try a.label();
        const swiss_group = try a.label();
        const swiss_match_loop = try a.label();
        const swiss_match_next = try a.label();
        const not_found = try a.label();

        a.bind(l.table_get);
        // Fast path: ktag == TAG_I64 (skip canon_key call completely!)
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, need_canon);

        // Dense array check: unsigned rsi < hdr->arr_cap
        try a.movRegMem32(.rax, .rdi, hdr_arr_cap);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.ae, check_hash);
        // Load arr_buf -> rcx, check arr_tags[rsi] at rcx + arr_cap*8 + rsi
        try a.movRegMem(.rcx, .rdi, hdr_arr_buf);
        try a.leaRegMemSib(.r8, .rcx, .rax, 8, 0); // r8 = arr_tags
        try a.loadRegMemSib(.rdx, .r8, .rsi, 1, false, 0); // rdx = tag
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, not_found);
        try a.loadRegMemSib(.rax, .rcx, .rsi, 8, false, 0); // rax = bits
        try a.ret();

        a.bind(need_canon);
        try a.cmpRegImm32(.rdx, q.tag_nil);
        try a.jcc(.e, not_found);
        try a.cmpRegImm32(.rdx, q.tag_f64);
        try a.jcc(.ne, check_hash);
        try a.push(.rdi);
        try a.movRegReg(.rdi, .rsi);
        try a.movRegReg(.rsi, .rdx);
        try rt.call(a, l.canon_key);
        try a.movRegReg(.rdx, .rsi);
        try a.movRegReg(.rsi, .rdi);
        try a.pop(.rdi);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, not_found);
        // If float canonicalized to i64, re-check dense array!
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, check_hash);
        a.bind(after_canon);
        try a.movRegMem32(.rax, .rdi, hdr_arr_cap);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.ae, check_hash);
        try a.movRegMem(.rcx, .rdi, hdr_arr_buf);
        try a.leaRegMemSib(.r8, .rcx, .rax, 8, 0);
        try a.loadRegMemSib(.rdx, .r8, .rsi, 1, false, 0);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, not_found);
        try a.loadRegMemSib(.rax, .rcx, .rsi, 8, false, 0);
        try a.ret();

        a.bind(check_hash);
        // Check if hash_live == 0
        try a.cmpDwordMemImm(.rdi, hdr_hash_live, 0);
        try a.jcc(.e, not_found);

        // Compute hash(rsi=kbits, rdx=ktag) -> r8
        try a.push(.rdi); // save hdr*
        try a.movRegReg(.rdi, .rsi);
        try a.movRegReg(.rsi, .rdx);
        try rt.call(a, l.hash_key);
        try a.movRegReg(.r8, .rax); // r8 = hash
        try a.movRegReg(.rdx, .rsi); // rdx = ktag
        try a.movRegReg(.rsi, .rdi); // rsi = kbits
        try a.pop(.rdi); // rdi = hdr*

        try a.movzxRegMem16(.rax, .rdi, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, swiss_probe);

        // --- Small cap=8 inline linear probe (24 B/slot) ---
        // rdi=hdr*, rsi=kbits, rdx=ktag, r8=hash
        try a.movRegMem(.r9, .rdi, hdr_hash_buf); // r9 = hash_buf
        try a.movRegReg(.rcx, .r8);
        try a.andRegImm32(.rcx, small_cap - 1); // rcx = slot (0..7)
        try a.movRegImm32(.r10, small_cap); // r10 = remaining
        a.bind(small_loop);
        try a.leaRegMemSib(.r11, .rcx, .rcx, 2, 0); // rcx * 3
        try a.leaRegMemSib(.r11, .r9, .r11, 8, 0); // r11 = hash_buf + rcx * 24
        try a.movzxRegMem8(.rax, .r11, 16); // slot.ktag
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, not_found);
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.ne, small_next);
        try a.cmpRegMem(.rsi, .r11, 0);
        try a.jcc(.ne, small_next);
        // Found!
        try a.movRegMem(.rax, .r11, 8);
        try a.movzxRegMem8(.rdx, .r11, 17);
        try a.ret();

        a.bind(small_next);
        try a.incReg(.rcx);
        try a.andRegImm32(.rcx, small_cap - 1);
        try a.subRegImm32(.r10, 1);
        try a.jcc(.ne, small_loop);
        try a.jmp(not_found);

        // --- 18 B/slot 16-byte SSE2 SwissTable lookup ---
        a.bind(swiss_probe);
        // rdi=hdr*, rsi=kbits, rdx=ktag, r8=hash
        try a.push(.rbx);
        try a.push(.r13);
        try a.movRegMem(.r9, .rdi, hdr_hash_buf); // r9 = ctrl_base
        try a.movRegMem32(.r10, .rdi, hdr_hash_cap); // r10 = cap
        try a.movRegReg(.r11, .r10);
        try a.subRegImm32(.r11, 1); // r11 = mask (cap - 1)
        // h2 = (hash >> 57) | 0x80 -> broadcast to xmm1; xmm2 = 0
        try a.movRegReg(.rax, .r8);
        try a.shrRegImm8(.rax, 57);
        try a.orRegImm32(.rax, 0x80);
        try broadcastEaxToXmm1(a);
        try pxorXmm2Xmm2(a);

        try a.movRegReg(.rbx, .r8);
        try a.andRegReg(.rbx, .r11); // rbx = pos = hash & mask
        try a.xorRegReg(.r13, .r13); // r13 = step = 0

        a.bind(swiss_group);
        try a.leaRegMemSib(.rax, .r9, .rbx, 1, 0); // rax = ctrl_base + pos
        try movdquXmm0Base(a, .rax);
        try matchXmm0WithXmm1ToEax(a); // eax = H2 match mask
        try alloc.testRegReg(a, .rax, .rax);
        const check_empty = try a.label();
        try a.jcc(.e, check_empty);

        a.bind(swiss_match_loop);
        try alloc.bsf32(a, .rcx, .rax); // rcx = bit index (0..15)
        try a.addRegReg(.rcx, .rbx);
        try a.andRegReg(.rcx, .r11); // rcx = slot = (pos + bit) & mask
        // tags_base = ctrl_base + cap + 16; load tags[slot]
        try a.leaRegMemSib(.rdi, .r9, .r10, 1, 16);
        try a.loadRegMemSib(.rdi, .rdi, .rcx, 1, false, 0); // rdi = packed tag byte
        try a.movRegReg(.r8, .rdi);
        try a.andRegImm32(.r8, 0x0f); // ktag
        try a.cmpRegReg(.r8, .rdx);
        try a.jcc(.ne, swiss_match_next);
        // kvs_base = ctrl_base + 2*cap + 16; kvs[slot] = kvs_base + slot*16
        try a.leaRegMemSib(.r8, .r9, .r10, 2, 16);
        try a.movRegReg(.rcx, .rcx);
        try a.shlRegImm8(.rcx, 4);
        try a.addRegReg(.r8, .rcx);
        try a.cmpRegMem(.rsi, .r8, 0);
        try a.jcc(.ne, swiss_match_next);
        // Found!
        try a.movRegMem(.rax, .r8, 8);
        try a.movRegReg(.rdx, .rdi);
        try a.shrRegImm8(.rdx, 4);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        a.bind(swiss_match_next);
        // Clear lowest set bit in eax: rcx = rax - 1; rax &= rcx
        try alloc.leaRegMem(a, .rcx, .rax, -1);
        try a.andRegReg(.rax, .rcx);
        try a.jcc(.ne, swiss_match_loop);

        a.bind(check_empty);
        try matchXmm0EmptyToEax(a);
        try alloc.testRegReg(a, .rax, .rax);
        const swiss_not_found = try a.label();
        try a.jcc(.ne, swiss_not_found);
        try a.addRegImm32(.r13, 16);
        try a.addRegReg(.rbx, .r13);
        try a.andRegReg(.rbx, .r11);
        try a.jmp(swiss_group);

        a.bind(swiss_not_found);
        try a.pop(.r13);
        try a.pop(.rbx);

        a.bind(not_found);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.ret();
    }

    fn emitSwissRehash(l: Labels, a: *A, al: alloc.Labels) !void {
        // Internal: rdi = arena*, rsi = hdr*, rdx = new_cap (>= 16, power of 2)
        // Returns rax = 0 (ok) or 4 (OOM). Preserves rbx, rbp, r12..r15.
        const oom = try a.label();
        const migrate_done = try a.label();
        const old_is_swiss_lbl = try a.label();
        const small_scan = try a.label();
        const small_skip = try a.label();
        const swiss_scan = try a.label();
        const swiss_skip = try a.label();
        const insert_entry = try a.label();
        const probe_empty = try a.label();

        a.bind(l.swiss_rehash);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        // Save locals on stack:
        // [rsp+0]  = arena*
        // [rsp+8]  = hdr*
        // [rsp+16] = new_cap
        // [rsp+24] = new_bytes
        // [rsp+32] = new_buf
        // [rsp+40] = old_buf
        // [rsp+48] = old_cap
        // [rsp+56] = old_bytes
        try a.subRegImm32(.rsp, 64);
        try a.movMemReg(.rsp, 0, .rdi);
        try a.movMemReg(.rsp, 8, .rsi);
        try a.movMemReg(.rsp, 16, .rdx);

        // new_bytes = new_cap * 18 + 16
        try a.imulRegRegImm32(.rax, .rdx, 18);
        try a.addRegImm32(.rax, 16);
        try a.movMemReg(.rsp, 24, .rax);

        // alloc_zero(arena, new_bytes)
        try a.movRegReg(.rsi, .rax);
        try rt.call(a, al.alloc_zero);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, oom);
        try a.movMemReg(.rsp, 32, .rax); // new_buf

        // Save old hash metadata
        try a.movRegMem(.rsi, .rsp, 8); // hdr*
        try a.movRegMem(.rcx, .rsi, hdr_hash_buf);
        try a.movMemReg(.rsp, 40, .rcx);
        try a.movRegMem32(.rax, .rsi, hdr_hash_cap);
        try a.movMemReg(.rsp, 48, .rax);
        // old_hash_bytes = (is_swiss ? old_cap * 18 + 16 : 192)
        try a.movzxRegMem16(.rdx, .rsi, hdr_flags);
        try a.testRegImm32(.rdx, flag_is_swiss);
        const old_bytes_small = try a.label();
        const old_bytes_done = try a.label();
        try a.jcc(.e, old_bytes_small);
        try a.imulRegRegImm32(.rax, .rax, 18);
        try a.addRegImm32(.rax, 16);
        try a.jmp(old_bytes_done);
        a.bind(old_bytes_small);
        try a.movRegImm32(.rax, small_total_bytes);
        a.bind(old_bytes_done);
        try a.movMemReg(.rsp, 56, .rax);

        // If old_buf == 0 or old hash_live == 0, skip migration!
        try alloc.testRegReg(a, .rcx, .rcx);
        try a.jcc(.e, migrate_done);
        try a.cmpDwordMemImm(.rsi, hdr_hash_live, 0);
        try a.jcc(.e, migrate_done);

        // Prepare r13 = new_buf, r14 = new_cap, r15 = new_cap - 1 (mask), xmm2 = 0
        try a.movRegMem(.r13, .rsp, 32);
        try a.movRegMem(.r14, .rsp, 16);
        try a.movRegReg(.r15, .r14);
        try a.subRegImm32(.r15, 1);
        try pxorXmm2Xmm2(a);

        try a.movzxRegMem16(.rax, .rsi, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, old_is_swiss_lbl);

        // --- Migrate from small cap=8 ---
        try a.xorRegReg(.rbx, .rbx); // rbx = idx 0..7
        a.bind(small_scan);
        try a.cmpRegImm32(.rbx, small_cap);
        try a.jcc(.ae, migrate_done);
        try a.movRegMem(.rcx, .rsp, 40); // old_buf
        try a.leaRegMemSib(.rax, .rbx, .rbx, 2, 0); // rbx*3
        try a.leaRegMemSib(.rax, .rcx, .rax, 8, 0); // slot*
        try a.movzxRegMem8(.rsi, .rax, 16); // ktag
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, small_skip);
        try a.movRegMem(.rdi, .rax, 0); // kbits
        try a.movRegMem(.r8, .rax, 8); // vbits
        try a.movzxRegMem8(.r9, .rax, 17); // vtag
        // Insert into new_buf via local subroutine
        try rt.call(a, insert_entry);
        a.bind(small_skip);
        try a.incReg(.rbx);
        try a.jmp(small_scan);

        // --- Migrate from old SwissTable ---
        a.bind(old_is_swiss_lbl);
        try a.xorRegReg(.rbx, .rbx);
        a.bind(swiss_scan);
        try a.cmpRegMem(.rbx, .rsp, 48); // old_cap
        try a.jcc(.ae, migrate_done);
        try a.movRegMem(.rcx, .rsp, 40); // old_ctrl
        try a.loadRegMemSib(.rax, .rcx, .rbx, 1, false, 0);
        try a.testRegImm32(.rax, 0x80);
        try a.jcc(.e, swiss_skip);
        try a.movRegMem(.rdx, .rsp, 48); // old_cap
        // old_tags[rbx]
        try a.leaRegMemSib(.r10, .rcx, .rdx, 1, 16);
        try a.loadRegMemSib(.r10, .r10, .rbx, 1, false, 0);
        try a.movRegReg(.rsi, .r10);
        try a.andRegImm32(.rsi, 0x0f); // ktag
        try a.movRegReg(.r9, .r10);
        try a.shrRegImm8(.r9, 4); // vtag
        // old_kvs[rbx]
        try a.leaRegMemSib(.r10, .rcx, .rdx, 2, 16);
        try a.movRegReg(.rax, .rbx);
        try a.shlRegImm8(.rax, 4);
        try a.addRegReg(.r10, .rax);
        try a.movRegMem(.rdi, .r10, 0); // kbits
        try a.movRegMem(.r8, .r10, 8); // vbits
        try rt.call(a, insert_entry);
        a.bind(swiss_skip);
        try a.incReg(.rbx);
        try a.jmp(swiss_scan);

        // Local insert helper: rdi=kbits, rsi=ktag, r8=vbits, r9=vtag
        // Uses r13=new_buf, r14=new_cap, r15=mask, xmm2=0. Preserves rbx, r13..r15.
        a.bind(insert_entry);
        try rt.call(a, l.hash_key); // rax = hash (preserves rdi, rsi!)
        try a.movRegReg(.r10, .rax);
        try a.shrRegImm8(.r10, 57);
        try a.orRegImm32(.r10, 0x80); // r10 = h2
        try a.movRegReg(.r11, .rax);
        try a.andRegReg(.r11, .r15); // r11 = pos
        try a.xorRegReg(.rdx, .rdx); // rdx = step = 0
        a.bind(probe_empty);
        try a.leaRegMemSib(.rax, .r13, .r11, 1, 0);
        try movdquXmm0Base(a, .rax);
        try matchXmm0EmptyToEax(a);
        try alloc.testRegReg(a, .rax, .rax);
        const found_empty = try a.label();
        try a.jcc(.ne, found_empty);
        try a.addRegImm32(.rdx, 16);
        try a.addRegReg(.r11, .rdx);
        try a.andRegReg(.r11, .r15);
        try a.jmp(probe_empty);

        a.bind(found_empty);
        try alloc.bsf32(a, .rcx, .rax);
        try a.addRegReg(.rcx, .r11);
        try a.andRegReg(.rcx, .r15); // rcx = slot
        // Write ctrl[slot] = h2 (with mirror)
        try writeCtrlMirror(a, .r13, .rcx, .r14, .r10);
        // Write tags[slot] = ktag | (vtag << 4)
        try a.movRegReg(.rax, .r9);
        try a.shlRegImm8(.rax, 4);
        try a.orRegReg(.rax, .rsi);
        try a.leaRegMemSib(.rdx, .r13, .r14, 1, 16);
        try a.storeMemSibReg(.rdx, .rcx, 1, 0, .rax);
        // Write kvs[slot] = {kbits, vbits}
        try a.leaRegMemSib(.rdx, .r13, .r14, 2, 16);
        try a.shlRegImm8(.rcx, 4);
        try a.addRegReg(.rdx, .rcx);
        try a.movMemReg(.rdx, 0, .rdi);
        try a.movMemReg(.rdx, 8, .r8);
        try a.ret();

        a.bind(migrate_done);
        // Free old_buf if non-null
        try a.movRegMem(.rsi, .rsp, 40);
        try alloc.testRegReg(a, .rsi, .rsi);
        const no_free = try a.label();
        try a.jcc(.e, no_free);
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegMem(.rdx, .rsp, 56); // old_bytes
        try rt.call(a, al.free_buf);
        a.bind(no_free);

        // Install new SwissTable into hdr
        try a.movRegMem(.rsi, .rsp, 8); // hdr*
        try a.movRegMem(.rax, .rsp, 32); // new_buf
        try a.movMemReg(.rsi, hdr_hash_buf, .rax);
        try a.movRegMem(.rax, .rsp, 16); // new_cap
        try a.movMemReg32(.rsi, hdr_hash_cap, .rax);
        try a.movRegMem32(.rax, .rsi, hdr_hash_live);
        try a.movMemReg32(.rsi, hdr_hash_used, .rax);
        try a.movzxRegMem16(.rax, .rsi, hdr_flags);
        try a.orRegImm32(.rax, flag_is_swiss);
        try a.storeMemReg(.rsi, 2, hdr_flags, .rax);

        try a.addRegImm32(.rsp, 64);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.xorRegReg(.rax, .rax);
        try a.ret();

        a.bind(oom);
        try a.addRegImm32(.rsp, 64);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.movRegImm32(.rax, status_oom);
        try a.ret();
    }

    fn emitExtOnDelete(l: Labels, a: *A) !void {
        // rdi = hdr*, rsi = kbits, rdx = ktag. Preserves rbx, rbp, r12..r15.
        const dec_hashed = try a.label();
        const done = try a.label();
        a.bind(l.ext_on_delete);
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, dec_hashed);
        try a.movRegMem32(.rax, .rdi, hdr_ext_size);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.b, done); // unsigned kbits < ext_size => logical array slot
        a.bind(dec_hashed);
        try a.movRegMem32(.rax, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rax);
        a.bind(done);
        try a.ret();
    }

    fn emitExtOnInsert(l: Labels, a: *A) !void {
        // rdi = hdr*, rsi = kbits (canon), rdx = ktag (canon).
        // Mirrors src/table.zig set() + rehash() + migrateFromHash() 1-to-1 for
        // deterministic `#t` borders regardless of physical array/SwissTable layout.
        // Preserves rbx, rbp, r12..r15.
        const inc_hashed = try a.label();
        const done = try a.label();
        const do_append = try a.label();
        const migrate_loop = try a.label();
        const check_rehash = try a.label();

        a.bind(l.ext_on_insert);
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, inc_hashed);

        try a.movRegMem32(.rax, .rdi, hdr_ext_size); // rax = ext_size (zero-ext u32)
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.b, done); // unsigned kbits < ext_size => already in logical array
        try a.jcc(.e, do_append); // kbits == ext_size => contiguous append

        // Check fresh 1-based seed: ext_size == 0 && kbits == 1 (src/table.zig:480)
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, check_rehash);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.ne, check_rehash);
        try a.movRegImm32(.rcx, 2);
        try a.movMemReg32(.rdi, hdr_ext_size, .rcx);
        try a.cmpDwordMemImm(.rdi, hdr_ext_hashed, 0);
        try a.jcc(.e, done);
        // If key 0 was already live in logical hash, absorb it into logical array [0..1]
        try a.push(.rdi);
        try a.xorRegReg(.rsi, .rsi);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try a.pop(.rdi);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, migrate_loop);
        try a.movRegMem32(.rax, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rax);
        try a.jmp(migrate_loop);

        // Overwrite of existing key: only migrates if ktag==tag_i64 && (k==ext_size || (ext_size==0 && k==1)),
        // matching src/table.zig:470-511 where contiguous append / 1-seed absorbs an already-hashed key!
        a.bind(l.ext_on_overwrite);
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, done);
        try a.movRegMem32(.rax, .rdi, hdr_ext_size);
        try a.cmpRegReg(.rsi, .rax);
        try a.jcc(.b, done);
        const ov_append = try a.label();
        try a.jcc(.e, ov_append);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, done);
        try a.cmpRegImm32(.rsi, 1);
        try a.jcc(.ne, done);
        try a.movRegMem32(.rcx, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rcx, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rcx);
        try a.movRegImm32(.rcx, 2);
        try a.movMemReg32(.rdi, hdr_ext_size, .rcx);
        try a.cmpDwordMemImm(.rdi, hdr_ext_hashed, 0);
        try a.jcc(.e, done);
        try a.push(.rdi);
        try a.xorRegReg(.rsi, .rsi);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try a.pop(.rdi);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, migrate_loop);
        try a.movRegMem32(.rax, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rax);
        try a.jmp(migrate_loop);

        a.bind(ov_append);
        try a.movRegMem32(.rcx, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rcx, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rcx);

        a.bind(do_append);
        try a.addRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_size, .rax);

        a.bind(migrate_loop);
        try a.cmpDwordMemImm(.rdi, hdr_ext_hashed, 0);
        try a.jcc(.e, done);
        try a.push(.rdi);
        try a.movRegMem32(.rsi, .rdi, hdr_ext_size);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try a.pop(.rdi);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, done);
        try a.movRegMem32(.rax, .rdi, hdr_ext_hashed);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rax);
        try a.movRegMem32(.rax, .rdi, hdr_ext_size);
        try a.addRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_size, .rax);
        try a.jmp(migrate_loop);

        a.bind(inc_hashed);
        try a.movRegMem32(.rax, .rdi, hdr_ext_hashed);
        try a.addRegImm32(.rax, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rax);
        a.bind(done);
        try a.ret();

        a.bind(check_rehash);
        // Non-contiguous integer key k >= ext_size (and not ext_size==0, k==1).
        // Trigger histogram rehash iff ext_hashed + 1 >= ext_thresh (src/table.zig:527).
        try a.movRegMem32(.rcx, .rdi, hdr_ext_hashed);
        try a.addRegImm32(.rcx, 1);
        try a.movRegMem32(.rdx, .rdi, hdr_ext_thresh);
        try a.cmpRegReg(.rcx, .rdx);
        try a.jcc(.b, inc_hashed);

        // --- Histogram Rehash (49 bins u32[49] on stack, 208 B) ---
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.r13, .rdi); // r13 = hdr*
        try a.movRegReg(.r14, .rsi); // r14 = pending kbits (already live in backing!)
        try a.subRegImm32(.rsp, 208);

        // Zero nums[0..48] (26 qwords = 208 B)
        try a.movRegReg(.rdi, .rsp);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, 26);
        try repStosq(a);

        // 1. Scan physical arr_buf
        const scan_hash = try a.label();
        try a.movRegMem32(.r15, .r13, hdr_arr_cap);
        try alloc.testRegReg(a, .r15, .r15);
        try a.jcc(.e, scan_hash);
        try a.cmpDwordMemImm(.r13, hdr_arr_live, 0);
        try a.jcc(.e, scan_hash);
        try a.movRegMem(.rbx, .r13, hdr_arr_buf);
        try a.leaRegMemSib(.r8, .rbx, .r15, 8, 0); // r8 = arr_tags
        try a.xorRegReg(.r9, .r9); // idx = 0
        const arr_loop = try a.label();
        const arr_next = try a.label();
        const arr_bin0 = try a.label();
        a.bind(arr_loop);
        try a.loadRegMemSib(.rax, .r8, .r9, 1, false, 0);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, arr_next);
        try a.movRegReg(.rax, .r9);
        try a.xorRegReg(.rcx, .rcx);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, arr_bin0);
        try rt.raw(a, &.{ 0x48, 0x0f, 0xbd, 0xc8 }); // bsr rcx, rax
        try a.addRegImm32(.rcx, 1);
        a.bind(arr_bin0);
        try a.loadRegMemSib(.rdx, .rsp, .rcx, 4, false, 0);
        try a.addRegImm32(.rdx, 1);
        try a.storeMemSibReg(.rsp, .rcx, 4, 0, .rdx);
        a.bind(arr_next);
        try a.incReg(.r9);
        try a.cmpRegReg(.r9, .r15);
        try a.jcc(.b, arr_loop);

        // 2. Scan physical hash_buf
        a.bind(scan_hash);
        const compute_opt = try a.label();
        const scan_swiss = try a.label();
        try a.movRegMem(.rbx, .r13, hdr_hash_buf);
        try alloc.testRegReg(a, .rbx, .rbx);
        try a.jcc(.e, compute_opt);
        try a.cmpDwordMemImm(.r13, hdr_hash_live, 0);
        try a.jcc(.e, compute_opt);
        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, scan_swiss);

        // Small cap=8 scan
        try a.xorRegReg(.r9, .r9);
        const sm_loop = try a.label();
        const sm_next = try a.label();
        const sm_bin0 = try a.label();
        a.bind(sm_loop);
        try a.leaRegMemSib(.r8, .r9, .r9, 2, 0);
        try a.leaRegMemSib(.r8, .rbx, .r8, 8, 0);
        try a.movzxRegMem8(.rax, .r8, 16);
        try a.cmpRegImm32(.rax, q.tag_i64);
        try a.jcc(.ne, sm_next);
        try a.movRegMem(.rax, .r8, 0);
        try a.movRegReg(.rdx, .rax);
        try a.shrRegImm8(.rdx, 48);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.ne, sm_next);
        try a.xorRegReg(.rcx, .rcx);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, sm_bin0);
        try rt.raw(a, &.{ 0x48, 0x0f, 0xbd, 0xc8 }); // bsr rcx, rax
        try a.addRegImm32(.rcx, 1);
        a.bind(sm_bin0);
        try a.loadRegMemSib(.rdx, .rsp, .rcx, 4, false, 0);
        try a.addRegImm32(.rdx, 1);
        try a.storeMemSibReg(.rsp, .rcx, 4, 0, .rdx);
        a.bind(sm_next);
        try a.incReg(.r9);
        try a.cmpRegImm32(.r9, small_cap);
        try a.jcc(.b, sm_loop);
        try a.jmp(compute_opt);

        // SwissTable scan
        a.bind(scan_swiss);
        try a.movRegMem32(.r15, .r13, hdr_hash_cap);
        try a.leaRegMemSib(.r8, .rbx, .r15, 1, 16); // tags_base
        try a.leaRegMemSib(.r10, .rbx, .r15, 2, 16); // kvs_base
        try a.xorRegReg(.r9, .r9);
        const sw_loop = try a.label();
        const sw_next = try a.label();
        const sw_bin0 = try a.label();
        a.bind(sw_loop);
        try a.loadRegMemSib(.rax, .rbx, .r9, 1, false, 0);
        try a.testRegImm32(.rax, 0x80);
        try a.jcc(.e, sw_next);
        try a.loadRegMemSib(.rax, .r8, .r9, 1, false, 0);
        try a.andRegImm32(.rax, 0x0f);
        try a.cmpRegImm32(.rax, q.tag_i64);
        try a.jcc(.ne, sw_next);
        try a.movRegReg(.rcx, .r9);
        try a.shlRegImm8(.rcx, 1);
        try a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0);
        try a.movRegReg(.rdx, .rax);
        try a.shrRegImm8(.rdx, 48);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.ne, sw_next);
        try a.xorRegReg(.rcx, .rcx);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, sw_bin0);
        try rt.raw(a, &.{ 0x48, 0x0f, 0xbd, 0xc8 }); // bsr rcx, rax
        try a.addRegImm32(.rcx, 1);
        a.bind(sw_bin0);
        try a.loadRegMemSib(.rdx, .rsp, .rcx, 4, false, 0);
        try a.addRegImm32(.rdx, 1);
        try a.storeMemSibReg(.rsp, .rcx, 4, 0, .rdx);
        a.bind(sw_next);
        try a.incReg(.r9);
        try a.cmpRegReg(.r9, .r15);
        try a.jcc(.b, sw_loop);

        // 3. computeArraySize: pick largest 2^i with nums[i] > 0 && 2^i <= a * 3
        a.bind(compute_opt);
        try a.xorRegReg(.r8, .r8); // a = cumulative count
        try a.xorRegReg(.r9, .r9); // optimal
        try a.xorRegReg(.r10, .r10); // opt_a (count in 0..optimal-1 incl k)
        try a.movRegImm32(.r11, 1); // twotoi = 1
        try a.xorRegReg(.rcx, .rcx); // i = 0..48
        const opt_loop = try a.label();
        const opt_next = try a.label();
        a.bind(opt_loop);
        try a.loadRegMemSib(.rax, .rsp, .rcx, 4, false, 0);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, opt_next);
        try a.addRegReg(.r8, .rax);
        try a.imulRegRegImm32(.rax, .r8, 3);
        try a.cmpRegReg(.r11, .rax);
        try a.jcc(.a, opt_next);
        try a.movRegReg(.r9, .r11);
        try a.movRegReg(.r10, .r8);
        a.bind(opt_next);
        try a.addRegReg(.r11, .r11);
        try a.incReg(.rcx);
        try a.cmpRegImm32(.rcx, 49);
        try a.jcc(.b, opt_loop);

        // 4. Update ext_size and compute hash_excl_k (rdx) + new_ext_size (r8)
        const no_grow = try a.label();
        const set_thresh = try a.label();
        try a.movRegMem32(.rax, .r13, hdr_ext_size);
        try a.cmpRegReg(.r9, .rax);
        try a.jcc(.be, no_grow);
        try a.movMemReg32(.r13, hdr_ext_size, .r9);
        // total_live_before = (arr_live + hash_live) - 1
        try a.movRegMem32(.rdx, .r13, hdr_arr_live);
        try a.movRegMem32(.rcx, .r13, hdr_hash_live);
        try a.addRegReg(.rdx, .rcx);
        try a.subRegImm32(.rdx, 1);
        // If pending k < optimal, opt_a included k => exclude k
        try a.cmpRegReg(.r14, .r9);
        const k_outside_opt = try a.label();
        try a.jcc(.ae, k_outside_opt);
        try a.subRegImm32(.r10, 1);
        a.bind(k_outside_opt);
        try a.subRegReg(.rdx, .r10); // rdx = hash_excl_k
        try a.movRegReg(.r8, .r9); // r8 = new_ext_size
        try a.jmp(set_thresh);

        a.bind(no_grow);
        try a.movRegReg(.r8, .rax); // r8 = old_ext_size
        try a.movRegMem32(.rdx, .r13, hdr_ext_hashed); // rdx = hash_excl_k

        a.bind(set_thresh);
        // hdr->ext_thresh = max(hash_excl_k * 2, 4) (src/table.zig:745)
        try a.leaRegMemSib(.rax, .rdx, .rdx, 1, 0);
        try a.movRegImm32(.rcx, 4);
        try a.cmpRegReg(.rax, .rcx);
        try a.cmovccRegReg(.b, .rax, .rcx);
        try a.movMemReg32(.r13, hdr_ext_thresh, .rax);

        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .r14);
        try a.addRegImm32(.rsp, 208);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);

        // 5. Finalize pending key k (rsi) against new_ext_size (r8), hash_excl_k (rdx)
        const k_covered = try a.label();
        const k_is_append = try a.label();
        try a.cmpRegReg(.rsi, .r8);
        try a.jcc(.b, k_covered);
        try a.jcc(.e, k_is_append);
        // Stays in logical hash
        try a.addRegImm32(.rdx, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rdx);
        try a.ret();

        a.bind(k_is_append);
        try alloc.testRegReg(a, .r8, .r8);
        const k_append_zero = try a.label();
        try a.jcc(.e, k_append_zero);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rdx);
        try a.addRegImm32(.r8, 1);
        try a.movMemReg32(.rdi, hdr_ext_size, .r8);
        try a.jmp(migrate_loop);
        a.bind(k_append_zero);
        try a.addRegImm32(.rdx, 1);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rdx);
        try a.ret();

        a.bind(k_covered);
        try a.movMemReg32(.rdi, hdr_ext_hashed, .rdx);
        try a.ret();
    }

    fn emitTableSet(l: Labels, a: *A, al: alloc.Labels) !void {
        // rdi = arena*, rsi = hdr*, rdx = kbits, rcx = ktag, r8 = vbits, r9 = vtag
        // -> rax = status (0 ok, 1 KEY_NIL, 2 KEY_NAN, 4 OOM).
        // Preserves rbx, rbp, r12..r15.
        const need_canon = try a.label();
        const try_arr = try a.label();
        const arr_in_range = try a.label();
        const arr_del = try a.label();
        const arr_maybe_grow = try a.label();
        const arr_init16 = try a.label();
        const arr_double = try a.label();
        const hash_path = try a.label();
        const hash_is_swiss = try a.label();
        const small_search = try a.label();
        const small_next = try a.label();
        const small_found = try a.label();
        const small_del_shift = try a.label();
        const small_del_done = try a.label();
        const small_insert_slot = try a.label();
        const swiss_set_start = try a.label();
        const swiss_group = try a.label();
        const swiss_match_loop = try a.label();
        const swiss_match_next = try a.label();
        const swiss_found = try a.label();
        const swiss_del = try a.label();
        const swiss_not_found = try a.label();
        const ret_ok = try a.label();
        const ret_ok_inserted = try a.label();
        const ret_ok_overwritten = try a.label();
        const ret_ok_deleted = try a.label();
        const ret_status = try a.label();
        const ret_oom = try a.label();

        a.bind(l.table_set);
        // Save callee-saved + frame (64 B):
        // [rsp+0]  = arena*
        // [rsp+8]  = hdr*
        // [rsp+16] = kbits
        // [rsp+24] = ktag
        // [rsp+32] = vbits
        // [rsp+40] = vtag
        // [rsp+48] = temp1 (hash / new_cap / first_del)
        // [rsp+56] = temp2 (old_cap / step)
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.subRegImm32(.rsp, 64);
        try a.movMemReg(.rsp, 0, .rdi);
        try a.movMemReg(.rsp, 8, .rsi);
        try a.movMemReg(.rsp, 16, .rdx);
        try a.movMemReg(.rsp, 24, .rcx);
        try a.movMemReg(.rsp, 32, .r8);
        try a.movMemReg(.rsp, 40, .r9);

        // Fast path: ktag == TAG_I64 skips canon_key!
        try a.cmpRegImm32(.rcx, q.tag_i64);
        try a.jcc(.e, try_arr);

        a.bind(need_canon);
        try a.movRegReg(.rdi, .rdx);
        try a.movRegReg(.rsi, .rcx);
        try rt.call(a, l.canon_key);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, ret_status); // KEY_NIL (1) or KEY_NAN (2) even if vtag == TAG_NIL!
        try a.movMemReg(.rsp, 16, .rdi); // norm kbits
        try a.movMemReg(.rsp, 24, .rsi); // norm ktag
        try a.cmpRegImm32(.rsi, q.tag_i64);
        try a.jcc(.ne, hash_path);

        // --- Dense Array Path (ktag == TAG_I64) ---
        a.bind(try_arr);
        try a.movRegMem(.r13, .rsp, 8); // r13 = hdr*
        try a.movRegMem(.rdx, .rsp, 16); // rdx = kbits
        try a.movRegMem32(.rax, .r13, hdr_arr_cap); // rax = arr_cap
        try a.cmpRegReg(.rdx, .rax);
        try a.jcc(.ae, arr_maybe_grow);

        a.bind(arr_in_range);
        // r13=hdr*, rdx=kbits, rax=arr_cap
        try a.movRegMem(.rcx, .r13, hdr_arr_buf);
        try a.leaRegMemSib(.r14, .rcx, .rax, 8, 0); // r14 = arr_tags
        try a.loadRegMemSib(.rbx, .r14, .rdx, 1, false, 0); // rbx = old_tag
        try a.movRegMem(.r9, .rsp, 40); // vtag
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, arr_del);

        // Store non-nil into arr[k]
        try a.movRegMem(.r8, .rsp, 32); // vbits
        // If HDR_OWNS_CHILDREN and old_tag == TAG_TABLE and old_bits != vbits, drop old
        try a.cmpRegImm32(.rbx, q.tag_table);
        const arr_no_drop = try a.label();
        try a.jcc(.ne, arr_no_drop);
        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, arr_no_drop);
        try a.loadRegMemSib(.rsi, .rcx, .rdx, 8, false, 0); // old_bits
        try a.cmpRegReg(.r9, .rbx); // both TAG_TABLE?
        const arr_do_drop = try a.label();
        try a.jcc(.ne, arr_do_drop);
        try a.cmpRegReg(.rsi, .r8);
        try a.jcc(.e, arr_no_drop); // self-assignment!
        a.bind(arr_do_drop);
        // Write new value first so table state is consistent before recursive drop
        try a.storeMemSibReg(.rcx, .rdx, 8, 0, .r8);
        try a.storeMemSibReg(.r14, .rdx, 1, 0, .r9);
        try a.movRegMem(.rdi, .rsp, 0);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_overwritten);

        a.bind(arr_no_drop);
        try a.storeMemSibReg(.rcx, .rdx, 8, 0, .r8);
        try a.storeMemSibReg(.r14, .rdx, 1, 0, .r9);
        try alloc.testRegReg(a, .rbx, .rbx);
        try a.jcc(.ne, ret_ok_overwritten);
        try a.movRegMem32(.rax, .r13, hdr_arr_live);
        try a.incReg(.rax);
        try a.movMemReg32(.r13, hdr_arr_live, .rax);
        try a.jmp(ret_ok_inserted);

        a.bind(arr_del);
        try alloc.testRegReg(a, .rbx, .rbx);
        try a.jcc(.e, ret_ok); // already nil
        try a.movRegImm32(.rax, 0);
        try a.storeMemSibReg(.r14, .rdx, 1, 0, .rax);
        try a.movRegMem32(.rax, .r13, hdr_arr_live);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.r13, hdr_arr_live, .rax);
        try a.cmpRegImm32(.rbx, q.tag_table);
        try a.jcc(.ne, ret_ok_deleted);
        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, ret_ok_deleted);
        try a.loadRegMemSib(.rsi, .rcx, .rdx, 8, false, 0);
        try a.movRegMem(.rdi, .rsp, 0);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_deleted);

        // --- Array Init / Doubling ---
        a.bind(arr_maybe_grow);
        // Only grow on non-nil writes! (Deleting a key >= arr_cap checks hash_path directly.)
        try a.movRegMem(.r9, .rsp, 40);
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, hash_path);
        // r13=hdr*, rdx=kbits, rax=arr_cap
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, arr_init16);
        // Double iff kbits < arr_cap * 2 && arr_cap <= (1<<27) && arr_live * 2 >= arr_cap
        try a.cmpRegImm32(.rax, 1 << 27);
        try a.jcc(.a, hash_path);
        try a.leaRegMemSib(.rcx, .rax, .rax, 1, 0); // rcx = arr_cap * 2
        try a.cmpRegReg(.rdx, .rcx);
        try a.jcc(.ae, hash_path);
        try a.movRegMem32(.r8, .r13, hdr_arr_live);
        try a.shlRegImm8(.r8, 1);
        try a.cmpRegReg(.r8, .rax);
        try a.jcc(.b, hash_path);
        try a.jmp(arr_double);

        a.bind(arr_init16);
        try a.cmpRegImm32(.rdx, 16);
        try a.jcc(.ae, hash_path);
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegImm32(.rsi, 16 * 9);
        try rt.call(a, al.alloc_zero);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, ret_oom);
        try a.movMemReg(.r13, hdr_arr_buf, .rax);
        try a.movRegImm32(.rcx, 16);
        try a.movMemReg32(.r13, hdr_arr_cap, .rcx);
        try a.movRegMem(.rdx, .rsp, 16);
        try a.movRegImm32(.rax, 16);
        try a.jmp(arr_in_range);

        a.bind(arr_double);
        // r13=hdr*, rax=old_cap, rcx=new_cap
        try a.movMemReg(.rsp, 56, .rax); // old_cap
        try a.movMemReg(.rsp, 48, .rcx); // new_cap
        try a.imulRegRegImm32(.rsi, .rcx, 9); // new_bytes
        try a.push(.rsi); // save new_bytes (note: shifts rsp by 8!)
        try a.movRegMem(.rdi, .rsp, 8); // arena* (was +0)
        try rt.call(a, al.alloc_zero);
        try a.pop(.r15); // r15 = new_bytes
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, ret_oom);
        try a.movRegReg(.r14, .rax); // r14 = new_buf

        // Copy old_bits (old_cap * 8) and old_tags (old_cap)
        try a.movRegMem(.rsi, .r13, hdr_arr_buf); // old_buf
        try a.movRegMem(.rbx, .rsp, 56); // old_cap
        try a.movRegReg(.rdi, .r14);
        try a.movRegReg(.rcx, .rbx);
        try a.shlRegImm8(.rcx, 3);
        try alloc.repMovsb(a); // copies old_bits; rsi now points at old_tags!
        try a.movRegMem(.rax, .rsp, 48); // new_cap
        try a.leaRegMemSib(.rdi, .r14, .rax, 8, 0); // new_tags
        try a.movRegReg(.rcx, .rbx); // old_cap bytes
        try alloc.repMovsb(a);

        // Free old_arr_buf (old_cap * 9 bytes)
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegMem(.rsi, .r13, hdr_arr_buf);
        try a.movRegMem(.rax, .rsp, 56); // old_cap
        try a.imulRegRegImm32(.rdx, .rax, 9);
        try rt.call(a, al.free_buf);

        // Update header
        try a.movMemReg(.r13, hdr_arr_buf, .r14);
        try a.movRegMem(.rax, .rsp, 48); // new_cap
        try a.movMemReg32(.r13, hdr_arr_cap, .rax);

        // Migrate any hash entries with ktag == TAG_I64 && kbits < new_cap into new array!
        try a.cmpDwordMemImm(.r13, hdr_hash_live, 0);
        const mig_done = try a.label();
        try a.jcc(.e, mig_done);
        try emitMigrateHashToArr(a, l, al);
        a.bind(mig_done);

        // Now perform the store via normal in-range path (handles overwriting migrated key cleanly!)
        try a.movRegMem(.rdx, .rsp, 16);
        try a.movRegMem32(.rax, .r13, hdr_arr_cap);
        try a.jmp(arr_in_range);

        // --- Hash Path ---
        a.bind(hash_path);
        try a.movRegMem(.r13, .rsp, 8); // hdr*
        // If deleting and hash_live == 0 -> done immediately!
        try a.movRegMem(.r9, .rsp, 40);
        try a.cmpRegImm32(.r9, q.tag_nil);
        const hash_not_empty_del = try a.label();
        try a.jcc(.ne, hash_not_empty_del);
        try a.cmpDwordMemImm(.r13, hdr_hash_live, 0);
        try a.jcc(.e, ret_ok);
        a.bind(hash_not_empty_del);

        // If hash_buf == 0, allocate small cap=8 (192 B)
        try a.movRegMem(.rax, .r13, hdr_hash_buf);
        try alloc.testRegReg(a, .rax, .rax);
        const hash_has_buf = try a.label();
        try a.jcc(.ne, hash_has_buf);
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegImm32(.rsi, small_total_bytes);
        try rt.call(a, al.alloc_zero);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, ret_oom);
        try a.movMemReg(.r13, hdr_hash_buf, .rax);
        try a.movRegImm32(.rcx, small_cap);
        try a.movMemReg32(.r13, hdr_hash_cap, .rcx);
        a.bind(hash_has_buf);

        // Compute hash(kbits, ktag) -> [rsp+48]
        try a.movRegMem(.rdi, .rsp, 16);
        try a.movRegMem(.rsi, .rsp, 24);
        try rt.call(a, l.hash_key);
        try a.movMemReg(.rsp, 48, .rax);

        try a.movzxRegMem16(.rcx, .r13, hdr_flags);
        try a.testRegImm32(.rcx, flag_is_swiss);
        try a.jcc(.ne, hash_is_swiss);

        // --- Small cap=8 Set/Delete ---
        // r13 = hdr*, rax = hash
        try a.movRegMem(.r14, .r13, hdr_hash_buf); // r14 = hash_buf
        try a.movRegReg(.rbx, .rax);
        try a.andRegImm32(.rbx, small_cap - 1); // rbx = slot
        try a.movRegImm32(.r15, small_cap); // r15 = remaining
        try a.movRegMem(.rdx, .rsp, 16); // kbits
        try a.movRegMem(.rcx, .rsp, 24); // ktag

        a.bind(small_search);
        try a.leaRegMemSib(.rax, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.rax, .r14, .rax, 8, 0); // slot*
        try a.movzxRegMem8(.r8, .rax, 16); // slot.ktag
        try alloc.testRegReg(a, .r8, .r8);
        try a.jcc(.e, small_insert_slot);
        try a.cmpRegReg(.r8, .rcx);
        try a.jcc(.ne, small_next);
        try a.cmpRegMem(.rdx, .rax, 0);
        try a.jcc(.e, small_found);
        a.bind(small_next);
        try a.incReg(.rbx);
        try a.andRegImm32(.rbx, small_cap - 1);
        try a.subRegImm32(.r15, 1);
        try a.jcc(.ne, small_search);
        // Full (8/8) — shouldn't happen since we upgrade at >= 6, fall through to upgrade!
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .r13);
        try a.movRegImm32(.rdx, 16);
        try rt.call(a, l.swiss_rehash);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, ret_oom);
        try a.jmp(hash_is_swiss);

        a.bind(small_insert_slot);
        // Key not found; if vtag == nil -> done!
        try a.movRegMem(.r9, .rsp, 40);
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, ret_ok);
        // Upgrade to SwissTable(16) if hash_live >= 6
        try a.cmpDwordMemImm(.r13, hdr_hash_live, 6);
        const small_fits = try a.label();
        try a.jcc(.b, small_fits);
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .r13);
        try a.movRegImm32(.rdx, 16);
        try rt.call(a, l.swiss_rehash);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, ret_oom);
        try a.jmp(hash_is_swiss);

        a.bind(small_fits);
        // Store into empty slot at rax
        try a.movRegMem(.rdx, .rsp, 16);
        try a.movRegMem(.rcx, .rsp, 24);
        try a.movRegMem(.r8, .rsp, 32);
        try a.movMemReg(.rax, 0, .rdx);
        try a.movMemReg(.rax, 8, .r8);
        try a.movByteMemReg(.rax, 16, .rcx);
        try a.movByteMemReg(.rax, 17, .r9);
        try a.movRegMem32(.rcx, .r13, hdr_hash_live);
        try a.incReg(.rcx);
        try a.movMemReg32(.r13, hdr_hash_live, .rcx);
        try a.movMemReg32(.r13, hdr_hash_used, .rcx);
        try a.jmp(ret_ok_inserted);

        a.bind(small_found);
        // rax = slot*, rbx = slot index
        try a.movRegMem(.r9, .rsp, 40); // vtag
        try a.movRegMem(.r8, .rsp, 32); // vbits
        try a.movzxRegMem8(.r10, .rax, 17); // old_vtag
        try a.movRegMem(.r11, .rax, 8); // old_vbits
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, small_del_shift);
        // Overwrite value
        try a.movMemReg(.rax, 8, .r8);
        try a.movByteMemReg(.rax, 17, .r9);
        try a.cmpRegImm32(.r10, q.tag_table);
        try a.jcc(.ne, ret_ok_overwritten);
        try a.movzxRegMem16(.rcx, .r13, hdr_flags);
        try a.testRegImm32(.rcx, flag_owns_children);
        try a.jcc(.e, ret_ok_overwritten);
        try a.cmpRegImm32(.r9, q.tag_table);
        const small_ov_drop = try a.label();
        try a.jcc(.ne, small_ov_drop);
        try a.cmpRegReg(.r11, .r8);
        try a.jcc(.e, ret_ok_overwritten); // self-overwrite
        a.bind(small_ov_drop);
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .r11);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_overwritten);

        // Backward-shift delete in small cap=8!
        a.bind(small_del_shift);
        // Save old_vbits (r11) and old_vtag (r10) across shift
        try a.push(.r10);
        try a.push(.r11);
        // hole = rbx; cur = (rbx + 1) & 7
        try a.movRegReg(.r15, .rbx);
        try a.incReg(.r15);
        try a.andRegImm32(.r15, small_cap - 1);
        const shift_loop = try a.label();
        a.bind(shift_loop);
        try a.leaRegMemSib(.rax, .r15, .r15, 2, 0);
        try a.leaRegMemSib(.rax, .r14, .rax, 8, 0); // cur_slot*
        try a.movzxRegMem8(.rsi, .rax, 16); // cur.ktag
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, small_del_done);
        // Compute natural home = hash(cur.kbits, cur.ktag) & 7
        try a.movRegMem(.rdi, .rax, 0);
        try a.push(.rax);
        try rt.call(a, l.hash_key);
        try a.andRegImm32(.rax, small_cap - 1); // rax = home
        try a.pop(.rcx); // rcx = cur_slot*
        // Should move cur -> hole iff (cur - home) & 7 >= (cur - hole) & 7?
        // Equivalently: dist(home, hole) < dist(home, cur)  i.e. ((hole - home) & 7) < ((cur - home) & 7)
        try a.movRegReg(.r8, .rbx);
        try a.subRegReg(.r8, .rax);
        try a.andRegImm32(.r8, small_cap - 1); // dist(home, hole)
        try a.movRegReg(.r9, .r15);
        try a.subRegReg(.r9, .rax);
        try a.andRegImm32(.r9, small_cap - 1); // dist(home, cur)
        try a.cmpRegReg(.r8, .r9);
        const shift_skip = try a.label();
        try a.jcc(.ae, shift_skip);
        // Move cur_slot -> hole_slot (24 bytes)
        try a.leaRegMemSib(.rdx, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.rdx, .r14, .rdx, 8, 0); // hole_slot*
        try a.movRegMem(.rax, .rcx, 0);
        try a.movMemReg(.rdx, 0, .rax);
        try a.movRegMem(.rax, .rcx, 8);
        try a.movMemReg(.rdx, 8, .rax);
        try a.movRegMem(.rax, .rcx, 16);
        try a.movMemReg(.rdx, 16, .rax);
        try a.movRegReg(.rbx, .r15); // hole = cur
        a.bind(shift_skip);
        try a.incReg(.r15);
        try a.andRegImm32(.r15, small_cap - 1);
        try a.jmp(shift_loop);

        a.bind(small_del_done);
        // Clear final hole slot
        try a.leaRegMemSib(.rdx, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.rdx, .r14, .rdx, 8, 0);
        try a.movByteMemImm(.rdx, 16, 0);
        try a.movRegMem32(.rcx, .r13, hdr_hash_live);
        try a.subRegImm32(.rcx, 1);
        try a.movMemReg32(.r13, hdr_hash_live, .rcx);
        try a.movMemReg32(.r13, hdr_hash_used, .rcx);
        try a.pop(.r11); // old_vbits
        try a.pop(.r10); // old_vtag
        try a.cmpRegImm32(.r10, q.tag_table);
        try a.jcc(.ne, ret_ok_deleted);
        try a.movzxRegMem16(.rcx, .r13, hdr_flags);
        try a.testRegImm32(.rcx, flag_owns_children);
        try a.jcc(.e, ret_ok_deleted);
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .r11);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_deleted);

        // --- 18 B/slot SwissTable Set/Delete ---
        a.bind(hash_is_swiss);
        // Load-factor check before searching for insertion (only if vtag != nil)
        try a.movRegMem(.r9, .rsp, 40);
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, swiss_set_start);
        // Check if hash_used >= 13 * (hash_cap >> 4)
        try a.movRegMem32(.rax, .r13, hdr_hash_cap);
        try a.shrRegImm8(.rax, 4);
        try a.imulRegRegImm32(.rax, .rax, 13);
        try a.movRegMem32(.rcx, .r13, hdr_hash_used);
        try a.cmpRegReg(.rcx, .rax);
        try a.jcc(.b, swiss_set_start);
        // Need rehash or compaction: if (hash_live + 1) * 16 >= hash_cap * 11 -> 2x, else same cap!
        try a.movRegMem32(.rax, .r13, hdr_hash_live);
        try a.incReg(.rax);
        try a.shlRegImm8(.rax, 4);
        try a.movRegMem32(.rdx, .r13, hdr_hash_cap);
        try a.imulRegRegImm32(.rcx, .rdx, 11);
        try a.cmpRegReg(.rax, .rcx);
        const keep_same_cap = try a.label();
        try a.jcc(.b, keep_same_cap);
        try a.shlRegImm8(.rdx, 1);
        a.bind(keep_same_cap);
        try a.movRegMem(.rdi, .rsp, 0); // arena*
        try a.movRegReg(.rsi, .r13); // hdr*
        try rt.call(a, l.swiss_rehash);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, ret_oom);

        a.bind(swiss_set_start);
        // r13=hdr*, r14=ctrl_base, r15=mask, rbx=pos, [rsp+56]=step, [rsp+48]=hash
        // We also track first_del_slot in r10 (init = -1 = 0xffff_ffff_ffff_ffff)
        try a.movRegMem(.r14, .r13, hdr_hash_buf);
        try a.movRegMem32(.r15, .r13, hdr_hash_cap);
        try a.subRegImm32(.r15, 1);
        try a.movRegMem(.rax, .rsp, 48); // hash
        try a.movRegReg(.rbx, .rax);
        try a.andRegReg(.rbx, .r15); // pos
        try a.shrRegImm8(.rax, 57);
        try a.orRegImm32(.rax, 0x80); // h2
        try broadcastEaxToXmm1(a);
        try pxorXmm2Xmm2(a);
        try a.movMemImm32(.rsp, 56, 0); // step = 0
        try a.movRegImm64(.r10, -1); // first_del = -1

        a.bind(swiss_group);
        try a.leaRegMemSib(.rax, .r14, .rbx, 1, 0);
        try movdquXmm0Base(a, .rax);
        try matchXmm0WithXmm1ToEax(a);
        try alloc.testRegReg(a, .rax, .rax);
        const swiss_check_del_empty = try a.label();
        try a.jcc(.e, swiss_check_del_empty);

        try a.movRegMem32(.r8, .r13, hdr_hash_cap); // r8 = cap
        try a.movRegMem(.rsi, .rsp, 16); // kbits
        try a.movRegMem(.rdx, .rsp, 24); // ktag

        a.bind(swiss_match_loop);
        try alloc.bsf32(a, .rcx, .rax);
        try a.addRegReg(.rcx, .rbx);
        try a.andRegReg(.rcx, .r15); // rcx = slot
        try a.leaRegMemSib(.rdi, .r14, .r8, 1, 16); // tags_base
        try a.loadRegMemSib(.rdi, .rdi, .rcx, 1, false, 0);
        try a.movRegReg(.r9, .rdi);
        try a.andRegImm32(.r9, 0x0f);
        try a.cmpRegReg(.r9, .rdx);
        try a.jcc(.ne, swiss_match_next);
        try a.leaRegMemSib(.r11, .r14, .r8, 2, 16); // kvs_base
        try a.movRegReg(.r9, .rcx);
        try a.shlRegImm8(.r9, 4);
        try a.addRegReg(.r11, .r9);
        try a.cmpRegMem(.rsi, .r11, 0);
        try a.jcc(.e, swiss_found);

        a.bind(swiss_match_next);
        try alloc.leaRegMem(a, .rcx, .rax, -1);
        try a.andRegReg(.rax, .rcx);
        try a.jcc(.ne, swiss_match_loop);

        a.bind(swiss_check_del_empty);
        // If first_del == -1, record first CTRL_DELETED (0x01) in this group if any
        try a.cmpRegImm32(.r10, -1);
        const skip_del_scan = try a.label();
        try a.jcc(.ne, skip_del_scan);
        // Broadcast 0x01 into xmm3? Simpler: match CTRL_EMPTY first, and only check deleted if needed:
        // Actually we can check deleted easily: mov eax, 1 -> broadcast to xmm3 -> pcmpeqb!
        // Let's preserve xmm1 (h2) and xmm0 (ctrl):
        try rt.raw(a, &.{
            0xb8, 0x01, 0x01, 0x01, 0x01, // mov eax, 0x01010101
            0x66, 0x0f, 0x6e, 0xd8, // movd xmm3, eax
            0x66, 0x0f, 0x70, 0xdb, 0x00, // pshufd xmm3, xmm3, 0
            0x66, 0x0f, 0x74, 0xd8, // pcmpeqb xmm3, xmm0
            0x66, 0x0f, 0xd7, 0xc3, // pmovmskb eax, xmm3
        });
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, skip_del_scan);
        try alloc.bsf32(a, .r10, .rax);
        try a.addRegReg(.r10, .rbx);
        try a.andRegReg(.r10, .r15);
        a.bind(skip_del_scan);

        try matchXmm0EmptyToEax(a);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.ne, swiss_not_found);

        // Next quadratic group
        try a.movRegMem(.rcx, .rsp, 56);
        try a.addRegImm32(.rcx, 16);
        try a.movMemReg(.rsp, 56, .rcx);
        try a.addRegReg(.rbx, .rcx);
        try a.andRegReg(.rbx, .r15);
        try a.jmp(swiss_group);

        // Found existing key in SwissTable: rcx = slot, r8 = cap, rdi = old_packed_tag, r11 = &kvs[slot]
        a.bind(swiss_found);
        try a.movRegMem(.r9, .rsp, 40); // new vtag
        try a.movRegMem(.rsi, .rsp, 32); // new vbits
        try a.shrRegImm8(.rdi, 4); // rdi = old_vtag
        try a.movRegMem(.rdx, .r11, 8); // rdx = old_vbits
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, swiss_del);

        // Overwrite existing entry
        try a.movMemReg(.r11, 8, .rsi);
        try a.movRegMem(.rax, .rsp, 24); // ktag
        try a.movRegReg(.r10, .r9);
        try a.shlRegImm8(.r10, 4);
        try a.orRegReg(.r10, .rax);
        try a.leaRegMemSib(.rax, .r14, .r8, 1, 16); // tags_base
        try a.storeMemSibReg(.rax, .rcx, 1, 0, .r10);
        try a.cmpRegImm32(.rdi, q.tag_table);
        try a.jcc(.ne, ret_ok_overwritten);
        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, ret_ok_overwritten);
        try a.cmpRegImm32(.r9, q.tag_table);
        const swiss_ov_drop = try a.label();
        try a.jcc(.ne, swiss_ov_drop);
        try a.cmpRegReg(.rdx, .rsi);
        try a.jcc(.e, ret_ok_overwritten);
        a.bind(swiss_ov_drop);
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .rdx);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_overwritten);

        // Delete existing entry using Abseil `was_never_full`!
        a.bind(swiss_del);
        // rcx = slot, r8 = cap, r14 = ctrl_base, r15 = mask, rdi = old_vtag, rdx = old_vbits
        try a.push(.rdi);
        try a.push(.rdx);
        try a.movRegReg(.r11, .rcx); // r11 = slot (preserved!)
        // empty_before = match_empty(ctrl_base + ((slot - 16) & mask))
        try a.movRegReg(.rax, .r11);
        try a.subRegImm32(.rax, 16);
        try a.andRegReg(.rax, .r15);
        try a.leaRegMemSib(.rax, .r14, .rax, 1, 0);
        try movdquXmm0Base(a, .rax);
        try matchXmm0EmptyToEax(a); // eax = empty_before
        try a.movRegReg(.r9, .rax); // r9 = empty_before

        // empty_after = match_empty(ctrl_base + slot)
        try a.leaRegMemSib(.rax, .r14, .r11, 1, 0);
        try movdquXmm0Base(a, .rax);
        try matchXmm0EmptyToEax(a); // eax = empty_after

        // Check was_never_full: r9 != 0 && eax != 0 && (15 - bsr(r9)) + bsf(eax) < 16
        const mark_tomb = try a.label();
        const del_ctrl_done = try a.label();
        try alloc.testRegReg(a, .r9, .r9);
        try a.jcc(.e, mark_tomb);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, mark_tomb);
        try alloc.bsf32(a, .r10, .rax); // r10 = f (1..15)
        try a.movRegReg(.rax, .r9);
        try bsr32EcxEax(a); // rcx = b (0..15)
        try a.movRegImm32(.rax, 15);
        try a.subRegReg(.rax, .rcx); // 15 - b
        try a.addRegReg(.rax, .r10); // (15 - b) + f
        try a.cmpRegImm32(.rax, 16);
        try a.jcc(.ae, mark_tomb);

        // Was never full: write CTRL_EMPTY (0x00) and decrement BOTH hash_live & hash_used!
        try a.xorRegReg(.r10, .r10);
        try writeCtrlMirror(a, .r14, .r11, .r8, .r10);
        try a.movRegMem32(.rax, .r13, hdr_hash_used);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.r13, hdr_hash_used, .rax);
        try a.jmp(del_ctrl_done);

        a.bind(mark_tomb);
        // Bridged probe window: write CTRL_DELETED (0x01); hash_used stays unchanged
        try a.movRegImm32(.r10, 1);
        try writeCtrlMirror(a, .r14, .r11, .r8, .r10);

        a.bind(del_ctrl_done);
        try a.movRegMem32(.rax, .r13, hdr_hash_live);
        try a.subRegImm32(.rax, 1);
        try a.movMemReg32(.r13, hdr_hash_live, .rax);
        try a.pop(.rdx); // old_vbits
        try a.pop(.rdi); // old_vtag
        try a.cmpRegImm32(.rdi, q.tag_table);
        try a.jcc(.ne, ret_ok_deleted);
        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, ret_ok_deleted);
        try a.movRegMem(.rdi, .rsp, 0);
        try a.movRegReg(.rsi, .rdx);
        try rt.call(a, l.table_drop);
        try a.jmp(ret_ok_deleted);

        // Insert new entry into SwissTable (eax has empty mask in current group!)
        a.bind(swiss_not_found);
        try a.movRegMem(.r9, .rsp, 40); // vtag
        try a.cmpRegImm32(.r9, q.tag_nil);
        try a.jcc(.e, ret_ok); // deleting absent key is no-op
        // Choose slot: reuse first_del (r10) if != -1, else first EMPTY in current group!
        try a.cmpRegImm32(.r10, -1);
        const use_empty = try a.label();
        const do_swiss_insert = try a.label();
        try a.jcc(.e, use_empty);
        // Reusing tombstone: hash_used unchanged, only hash_live += 1
        try a.movRegReg(.rcx, .r10);
        try a.jmp(do_swiss_insert);

        a.bind(use_empty);
        try alloc.bsf32(a, .rcx, .rax);
        try a.addRegReg(.rcx, .rbx);
        try a.andRegReg(.rcx, .r15); // rcx = slot
        // Consumed an EMPTY slot: hash_used += 1
        try a.movRegMem32(.rax, .r13, hdr_hash_used);
        try a.incReg(.rax);
        try a.movMemReg32(.r13, hdr_hash_used, .rax);

        a.bind(do_swiss_insert);
        try a.movRegMem32(.r8, .r13, hdr_hash_cap);
        // h2 = (hash >> 57) | 0x80
        try a.movRegMem(.r10, .rsp, 48);
        try a.shrRegImm8(.r10, 57);
        try a.orRegImm32(.r10, 0x80);
        try writeCtrlMirror(a, .r14, .rcx, .r8, .r10);
        // tags[slot] = ktag | (vtag << 4)
        try a.movRegMem(.rdx, .rsp, 24); // ktag
        try a.movRegReg(.rax, .r9); // vtag
        try a.shlRegImm8(.rax, 4);
        try a.orRegReg(.rax, .rdx);
        try a.leaRegMemSib(.r10, .r14, .r8, 1, 16);
        try a.storeMemSibReg(.r10, .rcx, 1, 0, .rax);
        // kvs[slot] = {kbits, vbits}
        try a.leaRegMemSib(.r10, .r14, .r8, 2, 16);
        try a.shlRegImm8(.rcx, 4);
        try a.addRegReg(.r10, .rcx);
        try a.movRegMem(.rsi, .rsp, 16); // kbits
        try a.movRegMem(.rdi, .rsp, 32); // vbits
        try a.movMemReg(.r10, 0, .rsi);
        try a.movMemReg(.r10, 8, .rdi);
        // hash_live += 1
        try a.movRegMem32(.rax, .r13, hdr_hash_live);
        try a.incReg(.rax);
        try a.movMemReg32(.r13, hdr_hash_live, .rax);

        a.bind(ret_ok_inserted);
        try a.movRegReg(.rdi, .r13);
        try a.movRegMem(.rsi, .rsp, 16);
        try a.movRegMem(.rdx, .rsp, 24);
        try rt.call(a, l.ext_on_insert);
        try a.jmp(ret_ok);

        a.bind(ret_ok_overwritten);
        try a.movRegMem(.rdx, .rsp, 24);
        try a.cmpRegImm32(.rdx, q.tag_i64);
        try a.jcc(.ne, ret_ok);
        try a.movRegReg(.rdi, .r13);
        try a.movRegMem(.rsi, .rsp, 16);
        try rt.call(a, l.ext_on_overwrite);
        try a.jmp(ret_ok);

        a.bind(ret_ok_deleted);
        try a.movRegReg(.rdi, .r13);
        try a.movRegMem(.rsi, .rsp, 16);
        try a.movRegMem(.rdx, .rsp, 24);
        try rt.call(a, l.ext_on_delete);

        a.bind(ret_ok);
        try a.xorRegReg(.rax, .rax);
        a.bind(ret_status);
        try a.addRegImm32(.rsp, 64);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        a.bind(ret_oom);
        try a.movRegImm32(.rax, status_oom);
        try a.jmp(ret_status);
    }

    /// Helper emitted inline inside `arr_double`: moves any hash entries with
    /// `ktag == TAG_I64 && kbits < new_cap` into `hdr->arr_buf` (`r14`),
    /// deleting them from hash (no owned-child drop since ownership stays in table).
    /// Expects `r13 = hdr*`, `r14 = new_arr_buf`, `[rsp+48] = new_cap`.
    fn emitMigrateHashToArr(a: *A, l: Labels, al: alloc.Labels) !void {
        _ = al;
        const is_swiss = try a.label();
        const done = try a.label();
        const small_loop = try a.label();
        const small_next = try a.label();
        const swiss_loop = try a.label();
        const swiss_next = try a.label();

        try a.movzxRegMem16(.rax, .r13, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, is_swiss);

        // Small cap=8: scan slots; if any migrated, rebuild small table cleanly via stack temp or backward-shift?
        // Simplest & bug-free for cap=8: copy all remaining non-migrated entries into an 8-entry stack buffer,
        // zero hash_buf, reinsert remaining! (At most 6 entries, 0 syscalls, 0 tombstones!)
        try a.movRegMem(.r15, .r13, hdr_hash_buf);
        try a.xorRegReg(.rbx, .rbx); // idx 0..7
        try a.xorRegReg(.r10, .r10); // migrated count
        a.bind(small_loop);
        try a.cmpRegImm32(.rbx, small_cap);
        try a.jcc(.ae, small_next);
        try a.leaRegMemSib(.rax, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.rax, .r15, .rax, 8, 0);
        try a.movzxRegMem8(.rcx, .rax, 16);
        try a.cmpRegImm32(.rcx, q.tag_i64);
        const sm_skip = try a.label();
        try a.jcc(.ne, sm_skip);
        try a.movRegMem(.rdx, .rax, 0); // kbits
        try a.cmpRegMem(.rdx, .rsp, 48); // new_cap
        try a.jcc(.ae, sm_skip);
        // Move to arr[rdx]
        try a.movRegMem(.r8, .rax, 8); // vbits
        try a.movzxRegMem8(.r9, .rax, 17); // vtag
        try a.storeMemSibReg(.r14, .rdx, 8, 0, .r8);
        try a.movRegMem(.rcx, .rsp, 48); // new_cap
        try a.leaRegMemSib(.rcx, .r14, .rcx, 8, 0); // arr_tags
        try a.storeMemSibReg(.rcx, .rdx, 1, 0, .r9);
        try a.movRegMem32(.rcx, .r13, hdr_arr_live);
        try a.incReg(.rcx);
        try a.movMemReg32(.r13, hdr_arr_live, .rcx);
        // Mark slot empty (ktag = 0)
        try a.movByteMemImm(.rax, 16, 0);
        try a.incReg(.r10);
        a.bind(sm_skip);
        try a.incReg(.rbx);
        try a.jmp(small_loop);

        a.bind(small_next);
        try alloc.testRegReg(a, .r10, .r10);
        try a.jcc(.e, done);
        // Update hash_live -= r10, hash_used = hash_live; re-compact remaining <= 6 entries so probe chains stay unbroken!
        try a.movRegMem32(.rax, .r13, hdr_hash_live);
        try a.subRegReg(.rax, .r10);
        try a.movMemReg32(.r13, hdr_hash_live, .rax);
        try a.movMemReg32(.r13, hdr_hash_used, .rax);
        try alloc.testRegReg(a, .rax, .rax);
        try a.jcc(.e, done);
        // Copy 192 B to stack, zero hash_buf, reinsert each live entry
        try a.subRegImm32(.rsp, 192);
        try a.movRegReg(.rdi, .rsp);
        try a.movRegReg(.rsi, .r15);
        try a.movRegImm32(.rcx, 192);
        try alloc.repMovsb(a);
        try a.movRegReg(.rdi, .r15);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, 24);
        try repStosq(a);
        try a.xorRegReg(.rbx, .rbx);
        const sm_reins = try a.label();
        const sm_reins_skip = try a.label();
        const sm_reins_probe = try a.label();
        a.bind(sm_reins);
        try a.cmpRegImm32(.rbx, small_cap);
        const sm_reins_done = try a.label();
        try a.jcc(.ae, sm_reins_done);
        try a.leaRegMemSib(.rax, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.r11, .rsp, .rax, 8, 0); // src_slot*
        try a.movzxRegMem8(.rsi, .r11, 16);
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, sm_reins_skip);
        try a.movRegMem(.rdi, .r11, 0);
        try rt.call(a, l.hash_key);
        try a.andRegImm32(.rax, small_cap - 1);
        a.bind(sm_reins_probe);
        try a.leaRegMemSib(.rcx, .rax, .rax, 2, 0);
        try a.leaRegMemSib(.rcx, .r15, .rcx, 8, 0);
        try a.cmpByteMemImm(.rcx, 16, 0);
        const sm_reins_put = try a.label();
        try a.jcc(.e, sm_reins_put);
        try a.incReg(.rax);
        try a.andRegImm32(.rax, small_cap - 1);
        try a.jmp(sm_reins_probe);
        a.bind(sm_reins_put);
        try a.movRegMem(.rdx, .r11, 0);
        try a.movMemReg(.rcx, 0, .rdx);
        try a.movRegMem(.rdx, .r11, 8);
        try a.movMemReg(.rcx, 8, .rdx);
        try a.movRegMem(.rdx, .r11, 16);
        try a.movMemReg(.rcx, 16, .rdx);
        a.bind(sm_reins_skip);
        try a.incReg(.rbx);
        try a.jmp(sm_reins);
        a.bind(sm_reins_done);
        try a.addRegImm32(.rsp, 192);
        try a.jmp(done);

        // SwissTable: scan ctrl[0..hash_cap-1]; move matching entries to arr and mark CTRL_DELETED (0x01)
        a.bind(is_swiss);
        try a.movRegMem(.r15, .r13, hdr_hash_buf); // ctrl_base
        try a.movRegMem32(.r11, .r13, hdr_hash_cap); // hash_cap
        try a.xorRegReg(.rbx, .rbx);
        a.bind(swiss_loop);
        try a.cmpRegReg(.rbx, .r11);
        try a.jcc(.ae, swiss_next);
        try a.loadRegMemSib(.rax, .r15, .rbx, 1, false, 0);
        try a.testRegImm32(.rax, 0x80);
        const sw_skip = try a.label();
        try a.jcc(.e, sw_skip);
        try a.leaRegMemSib(.rcx, .r15, .r11, 1, 16); // tags_base
        try a.loadRegMemSib(.r10, .rcx, .rbx, 1, false, 0);
        try a.movRegReg(.rax, .r10);
        try a.andRegImm32(.rax, 0x0f);
        try a.cmpRegImm32(.rax, q.tag_i64);
        try a.jcc(.ne, sw_skip);
        try a.leaRegMemSib(.rcx, .r15, .r11, 2, 16); // kvs_base
        try a.movRegReg(.rax, .rbx);
        try a.shlRegImm8(.rax, 4);
        try a.addRegReg(.rcx, .rax);
        try a.movRegMem(.rdx, .rcx, 0); // kbits
        try a.cmpRegMem(.rdx, .rsp, 48); // new_cap
        try a.jcc(.ae, sw_skip);
        // Move to arr[rdx]
        try a.movRegMem(.r8, .rcx, 8); // vbits
        try a.shrRegImm8(.r10, 4); // vtag
        try a.storeMemSibReg(.r14, .rdx, 8, 0, .r8);
        try a.movRegMem(.rcx, .rsp, 48); // new_cap
        try a.leaRegMemSib(.rcx, .r14, .rcx, 8, 0);
        try a.storeMemSibReg(.rcx, .rdx, 1, 0, .r10);
        try a.movRegMem32(.rcx, .r13, hdr_arr_live);
        try a.incReg(.rcx);
        try a.movMemReg32(.r13, hdr_arr_live, .rcx);
        // Mark CTRL_DELETED (0x01) with mirror, decrement hash_live
        try a.movRegImm32(.r9, 1);
        try writeCtrlMirror(a, .r15, .rbx, .r11, .r9);
        try a.movRegMem32(.rcx, .r13, hdr_hash_live);
        try a.subRegImm32(.rcx, 1);
        try a.movMemReg32(.r13, hdr_hash_live, .rcx);
        a.bind(sw_skip);
        try a.incReg(.rbx);
        try a.jmp(swiss_loop);

        a.bind(swiss_next);
        // If hash_live dropped to 0, zero ctrl[0..hash_cap+15] and reset hash_used = 0!
        try a.cmpDwordMemImm(.r13, hdr_hash_live, 0);
        try a.jcc(.ne, done);
        try a.movRegReg(.rdi, .r15);
        try alloc.leaRegMem(a, .rcx, .r11, 16);
        try a.xorRegReg(.rax, .rax);
        try repStosb(a);
        try a.movMemReg32(.r13, hdr_hash_used, .rax);
        a.bind(done);
    }

    fn emitTableLen(l: Labels, a: *A) !void {
        // rdi = hdr* -> rax = i64 border (exact src/table.zig lengthFast + lengthSearch!).
        // Preserves rbx, rbp, r12..r15.
        const slow_path = try a.label();
        const check_hash = try a.label();
        const hash_exp = try a.label();
        const hash_bsearch = try a.label();
        const hash_bs_hi = try a.label();
        const hash_bs_done = try a.label();
        const ret_zero = try a.label();

        a.bind(l.table_len);
        // O(1) inline fast path matching src/table.zig:lengthFast:
        // if ext_hashed == 0: if ext_size <= 1 return 0; else n = ext_size - 1;
        // if n < arr_cap && arr_tags[n] != 0 return n!
        try a.movRegMem32(.rcx, .rdi, hdr_ext_size);
        try a.cmpDwordMemImm(.rdi, hdr_ext_hashed, 0);
        try a.jcc(.ne, slow_path);
        try a.cmpRegImm32(.rcx, 1);
        try a.jcc(.be, ret_zero);
        try alloc.leaRegMem(a, .rax, .rcx, -1); // rax = n = ext_size - 1
        try a.movRegMem32(.rdx, .rdi, hdr_arr_cap);
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.ae, slow_path);
        try a.movRegMem(.rsi, .rdi, hdr_arr_buf);
        try a.leaRegMemSib(.r8, .rsi, .rdx, 8, 0); // arr_tags
        try a.loadRegMemSib(.r9, .r8, .rax, 1, false, 0);
        try alloc.testRegReg(a, .r9, .r9);
        try a.jcc(.e, slow_path);
        try a.ret();

        a.bind(slow_path);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.movRegReg(.r13, .rdi); // r13 = hdr*
        // rbx = n = (ext_size <= 1 ? 0 : ext_size - 1)
        try a.xorRegReg(.rbx, .rbx);
        try a.cmpRegImm32(.rcx, 1);
        const ext_le1 = try a.label();
        try a.jcc(.be, ext_le1);
        try alloc.leaRegMem(a, .rbx, .rcx, -1);
        a.bind(ext_le1);

        try alloc.testRegReg(a, .rbx, .rbx);
        try a.jcc(.e, check_hash);

        // Check if t[n] is nil
        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .rbx);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.ne, check_hash); // t[n] != nil => border >= n

        // t[n] == nil => binary search [lo=0, hi=n] using table_get (exact lengthSearch!)
        try a.movRegReg(.r14, .rbx); // r14 = hi = n (known nil)
        try a.xorRegReg(.rbx, .rbx); // rbx = lo = 0 (treated present)
        try a.jmp(hash_bsearch);

        // Logical array is full through n (rbx = n >= 0)
        a.bind(check_hash);
        try a.cmpDwordMemImm(.r13, hdr_ext_hashed, 0);
        try a.jcc(.e, hash_bs_done); // return rbx (n)

        // Exponential then binary search in hash part using table_get!
        try alloc.leaRegMem(a, .r14, .rbx, 1); // r14 = j = i + 1
        a.bind(hash_exp);
        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, hash_bsearch);
        try a.movRegReg(.rbx, .r14);
        // Guard against overflow on j *= 2 (j <= max_i64/2)
        try a.movRegImm64(.rax, 0x3fff_ffff_ffff_ffff);
        try a.cmpRegReg(.r14, .rax);
        const exp_ok = try a.label();
        try a.jcc(.be, exp_ok);
        // Linear fallback from 1 (matching src/table.zig:799)
        try a.xorRegReg(.rbx, .rbx);
        const lin_loop = try a.label();
        a.bind(lin_loop);
        try alloc.leaRegMem(a, .rsi, .rbx, 1);
        try a.movRegReg(.rdi, .r13);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, hash_bs_done);
        try a.incReg(.rbx);
        try a.jmp(lin_loop);
        a.bind(exp_ok);
        try a.shlRegImm8(.r14, 1);
        try a.jmp(hash_exp);

        a.bind(hash_bsearch);
        try a.movRegReg(.rax, .r14);
        try a.subRegReg(.rax, .rbx);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.be, hash_bs_done);
        // m = rbx + ((r14 - rbx) >> 1) (overflow-safe!)
        try a.shrRegImm8(.rax, 1);
        try a.addRegReg(.rax, .rbx);
        try a.push(.rax);
        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .rax);
        try a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(a, l.table_get);
        try a.pop(.rax);
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, hash_bs_hi);
        try a.movRegReg(.rbx, .rax);
        try a.jmp(hash_bsearch);
        a.bind(hash_bs_hi);
        try a.movRegReg(.r14, .rax);
        try a.jmp(hash_bsearch);

        a.bind(hash_bs_done);
        try a.movRegReg(.rax, .rbx);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        try a.ret();

        a.bind(ret_zero);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
    }

    /// Helper: drop all owned TAG_TABLE children stored inside `r14 = hdr*`, with `r13 = arena*`.
    /// Preserves r13, r14, rbp, r12. Clobbers rbx, r15, caller-saved.
    fn emitDropOwnedChildren(a: *A, l: Labels) !void {
        const check_hash = try a.label();
        const arr_loop = try a.label();
        const arr_skip = try a.label();
        const hash_swiss = try a.label();
        const small_loop = try a.label();
        const small_skip = try a.label();
        const swiss_loop = try a.label();
        const swiss_skip = try a.label();
        const done = try a.label();

        // 1. Scan array part if arr_live > 0
        try a.cmpDwordMemImm(.r14, hdr_arr_live, 0);
        try a.jcc(.e, check_hash);
        try a.movRegMem32(.r15, .r14, hdr_arr_cap);
        try a.xorRegReg(.rbx, .rbx);
        a.bind(arr_loop);
        try a.cmpRegReg(.rbx, .r15);
        try a.jcc(.ae, check_hash);
        try a.movRegMem(.rax, .r14, hdr_arr_buf);
        try a.leaRegMemSib(.rcx, .rax, .r15, 8, 0); // arr_tags
        try a.loadRegMemSib(.rdx, .rcx, .rbx, 1, false, 0);
        try a.cmpRegImm32(.rdx, q.tag_table);
        try a.jcc(.ne, arr_skip);
        try a.loadRegMemSib(.rsi, .rax, .rbx, 8, false, 0);
        try a.movRegReg(.rdi, .r13);
        try rt.call(a, l.table_drop);
        a.bind(arr_skip);
        try a.incReg(.rbx);
        try a.jmp(arr_loop);

        // 2. Scan hash part if hash_live > 0
        a.bind(check_hash);
        try a.cmpDwordMemImm(.r14, hdr_hash_live, 0);
        try a.jcc(.e, done);
        try a.movzxRegMem16(.rax, .r14, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, hash_swiss);

        // Small cap=8
        try a.xorRegReg(.rbx, .rbx);
        a.bind(small_loop);
        try a.cmpRegImm32(.rbx, small_cap);
        try a.jcc(.ae, done);
        try a.movRegMem(.rax, .r14, hdr_hash_buf);
        try a.leaRegMemSib(.rcx, .rbx, .rbx, 2, 0);
        try a.leaRegMemSib(.rcx, .rax, .rcx, 8, 0);
        try a.movzxRegMem8(.rdx, .rcx, 16); // ktag
        try alloc.testRegReg(a, .rdx, .rdx);
        try a.jcc(.e, small_skip);
        try a.movzxRegMem8(.rdx, .rcx, 17); // vtag
        try a.cmpRegImm32(.rdx, q.tag_table);
        try a.jcc(.ne, small_skip);
        try a.movRegMem(.rsi, .rcx, 8);
        try a.movRegReg(.rdi, .r13);
        try rt.call(a, l.table_drop);
        a.bind(small_skip);
        try a.incReg(.rbx);
        try a.jmp(small_loop);

        // SwissTable
        a.bind(hash_swiss);
        try a.movRegMem32(.r15, .r14, hdr_hash_cap);
        try a.xorRegReg(.rbx, .rbx);
        a.bind(swiss_loop);
        try a.cmpRegReg(.rbx, .r15);
        try a.jcc(.ae, done);
        try a.movRegMem(.rax, .r14, hdr_hash_buf); // ctrl_base
        try a.loadRegMemSib(.rdx, .rax, .rbx, 1, false, 0);
        try a.testRegImm32(.rdx, 0x80);
        try a.jcc(.e, swiss_skip);
        try a.leaRegMemSib(.rcx, .rax, .r15, 1, 16); // tags_base
        try a.loadRegMemSib(.rdx, .rcx, .rbx, 1, false, 0);
        try a.shrRegImm8(.rdx, 4);
        try a.cmpRegImm32(.rdx, q.tag_table);
        try a.jcc(.ne, swiss_skip);
        try a.leaRegMemSib(.rcx, .rax, .r15, 2, 16); // kvs_base
        try a.movRegReg(.rdx, .rbx);
        try a.shlRegImm8(.rdx, 4);
        try a.addRegReg(.rcx, .rdx);
        try a.movRegMem(.rsi, .rcx, 8);
        try a.movRegReg(.rdi, .r13);
        try rt.call(a, l.table_drop);
        a.bind(swiss_skip);
        try a.incReg(.rbx);
        try a.jmp(swiss_loop);

        a.bind(done);
    }

    fn emitTableClearReuse(l: Labels, a: *A) !void {
        // rdi = arena*, rsi = hdr* -> O(1) in-place reset for loop-scratch tables!
        const done = try a.label();
        const no_drop = try a.label();
        const clear_hash = try a.label();
        const clear_swiss = try a.label();

        a.bind(l.table_clear_reuse);
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, done);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.r13, .rdi); // arena*
        try a.movRegReg(.r14, .rsi); // hdr*

        // If HDR_OWNS_CHILDREN, drop any owned child tables first!
        try a.movzxRegMem16(.rax, .r14, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, no_drop);
        try emitDropOwnedChildren(a, l);
        a.bind(no_drop);

        // Zero arr_tags[0..arr_cap-1] if arr_live > 0
        try a.cmpDwordMemImm(.r14, hdr_arr_live, 0);
        try a.jcc(.e, clear_hash);
        try a.movRegMem(.rdi, .r14, hdr_arr_buf);
        try a.movRegMem32(.rcx, .r14, hdr_arr_cap);
        try a.leaRegMemSib(.rdi, .rdi, .rcx, 8, 0); // arr_tags
        try a.xorRegReg(.rax, .rax);
        try repStosb(a);
        try a.movMemReg32(.r14, hdr_arr_live, .rax);

        a.bind(clear_hash);
        try a.cmpDwordMemImm(.r14, hdr_hash_used, 0);
        const clear_done = try a.label();
        try a.jcc(.e, clear_done);
        try a.movzxRegMem16(.rax, .r14, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        try a.jcc(.ne, clear_swiss);
        // Small cap=8: zero 192 bytes (24 qwords)
        try a.movRegMem(.rdi, .r14, hdr_hash_buf);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, 24);
        try repStosq(a);
        try a.movMemReg32(.r14, hdr_hash_live, .rax);
        try a.movMemReg32(.r14, hdr_hash_used, .rax);
        try a.jmp(clear_done);

        a.bind(clear_swiss);
        try a.movRegMem(.rdi, .r14, hdr_hash_buf);
        try a.movRegMem32(.rcx, .r14, hdr_hash_cap);
        try a.addRegImm32(.rcx, 16);
        try a.xorRegReg(.rax, .rax);
        try repStosb(a);
        try a.movMemReg32(.r14, hdr_hash_live, .rax);
        try a.movMemReg32(.r14, hdr_hash_used, .rax);

        a.bind(clear_done);
        // Reset logical extent to empty table state (ext_size=0, ext_hashed=0, ext_thresh=4)
        try a.xorRegReg(.rax, .rax);
        try a.movMemReg32(.r14, hdr_ext_size, .rax);
        try a.movMemReg32(.r14, hdr_ext_hashed, .rax);
        try a.movRegImm32(.rax, 4);
        try a.movMemReg32(.r14, hdr_ext_thresh, .rax);
        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        a.bind(done);
        try a.ret();
    }

    fn emitTableDrop(l: Labels, a: *A, al: alloc.Labels) !void {
        // rdi = arena*, rsi = hdr* -> drops owned children (if HDR_OWNS_CHILDREN) and frees buffers + hdr.
        const done = try a.label();
        const no_drop = try a.label();
        const no_arr = try a.label();
        const no_hash = try a.label();

        a.bind(l.table_drop);
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, done);
        try a.push(.rbx);
        try a.push(.r13);
        try a.push(.r14);
        try a.push(.r15);
        try a.movRegReg(.r13, .rdi); // arena*
        try a.movRegReg(.r14, .rsi); // hdr*

        try a.movzxRegMem16(.rax, .r14, hdr_flags);
        try a.testRegImm32(.rax, flag_owns_children);
        try a.jcc(.e, no_drop);
        // Clear HDR_OWNS_CHILDREN defensively before scanning
        try a.andRegImm32(.rax, ~@as(i32, flag_owns_children));
        try a.storeMemReg(.r14, 2, hdr_flags, .rax);
        try emitDropOwnedChildren(a, l);
        a.bind(no_drop);

        // Free arr_buf if non-null (arr_cap * 9 bytes)
        try a.movRegMem(.rsi, .r14, hdr_arr_buf);
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, no_arr);
        try a.movRegReg(.rdi, .r13);
        try a.movRegMem32(.rax, .r14, hdr_arr_cap);
        try a.imulRegRegImm32(.rdx, .rax, 9);
        try rt.call(a, al.free_buf);
        a.bind(no_arr);

        // Free hash_buf if non-null (is_swiss ? hash_cap * 18 + 16 : 192)
        try a.movRegMem(.rsi, .r14, hdr_hash_buf);
        try alloc.testRegReg(a, .rsi, .rsi);
        try a.jcc(.e, no_hash);
        try a.movRegReg(.rdi, .r13);
        try a.movzxRegMem16(.rax, .r14, hdr_flags);
        try a.testRegImm32(.rax, flag_is_swiss);
        const drop_hash_small = try a.label();
        const drop_hash_call = try a.label();
        try a.jcc(.e, drop_hash_small);
        try a.movRegMem32(.rax, .r14, hdr_hash_cap);
        try a.imulRegRegImm32(.rdx, .rax, 18);
        try a.addRegImm32(.rdx, 16);
        try a.jmp(drop_hash_call);
        a.bind(drop_hash_small);
        try a.movRegImm32(.rdx, small_total_bytes);
        a.bind(drop_hash_call);
        try rt.call(a, al.free_buf);
        a.bind(no_hash);

        // Free 64 B TableHeader itself
        try a.movRegReg(.rdi, .r13);
        try a.movRegReg(.rsi, .r14);
        try a.movRegImm32(.rdx, hdr_size);
        try rt.call(a, al.free_buf);

        try a.pop(.r15);
        try a.pop(.r14);
        try a.pop(.r13);
        try a.pop(.rbx);
        a.bind(done);
        try a.ret();
    }
};
