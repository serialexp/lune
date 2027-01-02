//! Stratum 2: Unified Runtime ABI, Container Layout Selection & Stack Frame Planner.
//!
//! Single source of truth for:
//!   * `RuntimeCtx` offsets around global register `r12` (reuses Phase 1 `cli_print_rt`
//!     buffer layout at `[r12 + 0..4160)` while keeping `rbx, r13, r14, r15` free for loops).
//!   * Per-function stack frame layout (`i32` slot offsets, zero `u8` mul, supports `> 256` regs).
//!   * Self-describing `TableHdr` (`kind` byte at `+0`) across all storage representations:
//!     `.bool_2bit` (B1), `.bool_1byte` (B2), `.bool_1bit` (B3), `.dense_i64`, `.dense_f64`,
//!     `.boxed9`, `.record` (G3), `.dynamic` (G4).
//!   * Layout unification by `merge_group` (never picks `@ctz(sites)` across aliased sites).
//!   * Static stack-first / loop-scratch (G1) frame placement for non-escaping containers.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const cfg = @import("u_cfg.zig");
const proof = @import("u_proof.zig");

/// RuntimeCtx offsets relative to `r12`.
/// `[r12 + 0 .. r12 + 4160)` is the exact `cli_print_rt` stdout buffer (`4096 + 64`).
pub const Ctx = struct {
    pub const PRINT_BUF_SIZE: u32 = 4096;
    pub const PRINT_SCRATCH_SIZE: u32 = 64;
    pub const POS_SIZE: u32 = PRINT_BUF_SIZE + PRINT_SCRATCH_SIZE; // 4160
    pub const NEG_SIZE: u32 = 400; // 16-byte aligned negative header
    pub const TOTAL_SIZE: u32 = NEG_SIZE + POS_SIZE; // 4560

    pub const PRINT_BUF: i32 = -8; // saved r15 (== r12)
    pub const PRINT_END: i32 = -16; // saved r14 (== r12 + 4096)
    pub const PRINT_CUR: i32 = -24; // saved r13 (current cursor)
    pub const ARGC: i32 = -32; // i64
    pub const ARGV: i32 = -40; // *const [*]const u8
    pub const CALL_DEPTH: i32 = -48; // u64 (limit = 200)
    pub const REG_SLOTS: i32 = -56; // u64 (limit = 65536)
    pub const STACK_LIMIT: i32 = -64; // u64 lowest safe rsp
    pub const ARENA_HEAD: i32 = -72; // ?*ArenaChunk
    pub const ARENA_CUR: i32 = -80; // u64 bump cursor
    pub const ARENA_END: i32 = -88; // u64 chunk end
    pub const DYN_LIST: i32 = -96; // ?*DynNode (all standalone mmaps freed on exit/fault)
    pub const ALL_RES_PTR: i32 = -112; // [*]Slot16 (dynamically grown, never smashes stdout!)
    pub const ALL_RES_CAP: i32 = -120; // u64 capacity in Slot16 units
    pub const ALL_RES_COUNT: i32 = -128; // u64 current result count
    pub const FAULT_LINE: i32 = -136; // u64 active fault line
    pub const SCRATCH_0: i32 = -144;
    pub const SCRATCH_1: i32 = -152;
    pub const SCRATCH_2: i32 = -160;
    pub const SCRATCH_3: i32 = -168;
    pub const ARG_CACHE_PTR: i32 = -176; // ?*anyopaque lazily built arg[i] string table
    pub const ARG_CACHE_CAP: i32 = -184; // u64 argc+1 capacity
    pub const REC_FREE: i32 = -240; // ?*TableHdr deterministic singly-linked record free list
    pub const TBL_FREE: i32 = -264; // ?*TableHdr deterministic singly-linked non-record table free list
    pub const BUF_FREE: i32 = -344; // [10]u64 power-of-2 free list heads (64B..32KiB, buckets 0..9)
    pub const ARENA_STACK_END: i32 = -352; // end of lazy-zeroed initial stack-first arena slab
    pub const RECIP_KIND: i32 = -360; // u64 cached divisor kind (0=pos_pow2, 1=neg_pow2, 2=pos_gen, 3=neg_gen)
    pub const RECIP_SHIFT: i32 = -368; // u64 cached divisor shift
    pub const RECIP_MAGIC: i32 = -376; // u64 cached divisor magic multiplier
    pub const RECIP_D: i32 = -384; // i64 cached divisor (0 = empty)
    pub const LOOP_WARM_MASK: i32 = -392; // u64 once-per-loop cold `.text`-touch + vzeroupper mask
    pub const INIT_STACK_ARENA_SIZE: u32 = 256 * 1024; // 256 KiB lazy-zeroed stack-first arena slab (G1)

    pub const MAX_CALL_DEPTH: u64 = 200;
    pub const MAX_REG_SLOTS: u64 = 65536;
    pub const ARENA_CHUNK_SIZE: u64 = 64 * 1024; // 64 KiB non-moving chunks
};

/// Per-function stack frame fixed header offsets relative to `rbp`.
pub const FrameHdr = struct {
    pub const RET_ADDR: i32 = 8;
    pub const PREV_RBP: i32 = 0;
    pub const CLOSURE_ENV: i32 = -8; // ?*ClosureObj (pointer to closure object)
    pub const FUNC_AND_LINE: i32 = -16; // low u32 = func_id, high u32 = active call line
    pub const SAVED_RBX: i32 = -24;
    pub const SAVED_R13: i32 = -32;
    pub const SAVED_R14: i32 = -40;
    pub const SAVED_R15: i32 = -48;
    pub const CALL_NAME_PTR: i32 = -56; // ?*StrObj caller-resolved name for anonymous traceback
    pub const RESERVED: i32 = -64;
    pub const HEADER_SIZE: u32 = 64; // 16-byte aligned
};

/// Self-describing container kind stored at `[table_ptr + 0]`.
pub const TableKind = enum(u8) {
    bool_2bit = 1, // B1: 2-bit packed (00=nil, 01=false, 10=true; 32/u64, 128/YMM, 0.25 B/elem)
    dense_i64 = 2, // 8B/elem contiguous i64 (promotes in-place to .dynamic on hole/nil/non-pos)
    dense_f64 = 3, // 8B/elem contiguous f64 (promotes in-place to .dynamic on hole/nil/non-pos)
    boxed9 = 4, // 8B payload[] + 1B tag[] + BorderInfo
    record = 5, // G3: u64 presence_mask (<= 64 fields) + inline 16B/field slots
    dynamic = 6, // G4: backward-shift open-addressed table + incremental BorderInfo
    bool_1byte = 7, // B2: 1B/elem compact scalar dynamic (0=nil, 1=false, 2=true; 1 B/elem)
    bool_1bit = 8, // B3: 1-bit truth bitset (0=false, 1=true; 64/u64, 256/YMM, 0.125 B/elem; hole-free 1..LEN_OR_MASK)

    pub fn isDense(k: TableKind) bool {
        return k == .bool_2bit or k == .bool_1byte or k == .bool_1bit or k == .dense_i64 or k == .dense_f64;
    }

    pub fn isBoolDense(k: TableKind) bool {
        return k == .bool_2bit or k == .bool_1byte or k == .bool_1bit;
    }

    /// 3-state boolean sequences (`{nil, false, true}`) that retain holes in-place with B6 border tracking.
    pub fn is3StateBool(k: TableKind) bool {
        return k == .bool_2bit or k == .bool_1byte;
    }

    /// Indexed array kinds that retain holes/nil in-place and use B6 exact border tracking (`#t`).
    pub fn is3StateIndexed(k: TableKind) bool {
        return k == .bool_2bit or k == .bool_1byte or k == .boxed9;
    }

    /// Contiguous hole-free dense arrays where `1..LEN_OR_MASK` are all present (`#t == LEN_OR_MASK`).
    pub fn isHoleFreeDense(k: TableKind) bool {
        return k == .bool_1bit or k == .dense_i64 or k == .dense_f64;
    }

    /// Storage mode for `dense_reserve`: 0=1B (bool_1byte), 1=2-bit (bool_2bit), 2=1-bit (bool_1bit), 3=8B (i64/f64), 4=9B (boxed9).
    pub fn reserveMode(k: TableKind) u32 {
        return switch (k) {
            .bool_1byte => 0,
            .bool_2bit => 1,
            .bool_1bit => 2,
            .boxed9 => 4,
            else => 3,
        };
    }
};

/// Shared `TableHdr` field offsets (all heap non-record tables use `HEAP_HDR_SIZE = 240`
/// so `.bool_*` / `.dense_*` / `.boxed9` can upgrade in-place to `.dynamic` without moving pointers!).
pub const Tbl = struct {
    pub const KIND: i32 = 0; // u8 TableKind
    pub const FLAGS: i32 = 1; // u8: bit1=border_valid, bit2=owns_children, bit3=bins_dirty, bit4=track_border, bit5=wants_len
    pub const FLAG_BORDER_VALID: u8 = 2;
    pub const FLAG_OWNS_CHILDREN: u8 = 4;
    pub const FLAG_BINS_DIRTY: u8 = 8;
    pub const FLAG_TRACK_BORDER: u8 = 16;
    pub const FLAG_WANTS_LEN: u8 = 32;
    pub const FIELD_COUNT: i32 = 2; // u16 (record field count)
    pub const SCHEMA_ID: i32 = 4; // u32 (record schema index / non-record buf_alloc bucket_p1)
    pub const LEN_OR_MASK: i32 = 8; // u64: dense len (3-state: highest key) / record presence_mask / dynamic live count
    pub const CAP: i32 = 16; // u64: element or slot capacity
    pub const DATA_PTR: i32 = 24; // u64: dense data_ptr / boxed9 vals_ptr / dynamic slots_ptr
    pub const AUX_PTR: i32 = 32; // u64: boxed9 tags_ptr (never collides with BORDER_CACHED!)
    pub const BORDER_SMALL: i32 = 40; // u32 count of positive int keys in 1..(2^31-1)
    pub const LOG2_CAP: i32 = 44; // u32 (for dynamic: shift = 64 - log2_cap)
    pub const BORDER_BINS: i32 = 48; // [32]u32 (128 bytes: offsets 48..175)
    pub const BOOL_SEEN_MASK: i32 = 176; // u64 (B6 64-bit probe filter mask for 3-state indexed tables)
    pub const DYN_NODE_PTR: i32 = 184; // u64 pointer to DynNode tracking backing mmap (0 if none)
    pub const VM_ASIZE: i32 = 192; // u64 exact VM logical array.asize (src/table.zig)
    pub const VM_HASH_COUNT: i32 = 200; // u64 exact VM logical hash.count()
    pub const VM_REHASH_THRESH: i32 = 208; // u64 exact VM logical rehash_threshold (0 == 4)
    pub const BORDER_CACHED: i32 = 216; // u64 (for dynamic & 3-state bool/boxed9)
    pub const HEAP_HDR_SIZE: u32 = 240; // 16-byte aligned (30 qwords)

    /// Dynamic hash table slot layout (32 bytes = 1 << 5).
    pub const SLOT_SIZE: u32 = 32;
    pub const SLOT_KEY: i32 = 0; // u64 payload
    pub const SLOT_VAL: i32 = 8; // u64 payload
    pub const SLOT_KTAG: i32 = 16; // u8 ValTag (0 == empty!)
    pub const SLOT_VTAG: i32 = 17; // u8 ValTag
    pub const SLOT_HASH: i32 = 20; // u32 hash32

    /// Record layout: 16-byte header + `field_idx * 16` `[payload: u64, tag: u64]`.
    pub const REC_HEADER_SIZE: u32 = 16;
    pub const REC_FIELD_STRIDE: u32 = 16;

    pub fn recFieldPayloadOff(field_idx: u32) i32 {
        return @as(i32, @intCast(REC_HEADER_SIZE + field_idx * REC_FIELD_STRIDE));
    }

    pub fn recFieldTagOff(field_idx: u32) i32 {
        return recFieldPayloadOff(field_idx) + 8;
    }

    pub fn recByteSize(field_count: u32) u32 {
        return REC_HEADER_SIZE + field_count * REC_FIELD_STRIDE;
    }
};

/// String object layout (`StrObj`): `{ len: u64, hash32: u32, pad: u32, bytes... + '\0' }`.
pub const StrObj = struct {
    pub const LEN: i32 = 0;
    pub const HASH: i32 = 8;
    pub const BYTES: i32 = 16;
    pub const HEADER_SIZE: u32 = 16;

    pub fn hashBytes(bytes: []const u8) u32 {
        var h: u32 = 2166136261;
        for (bytes) |b| {
            h ^= b;
            h *%= 16777619;
        }
        return if (h == 0) 1 else h;
    }
};

/// Closure object layout (`ClosureObj`): `{ func_id: u32, num_upvals: u32, code_ptr: u64, cells[num_upvals]: *Slot16 }`.
pub const ClosureObj = struct {
    pub const FUNC_ID: i32 = 0;
    pub const NUM_UPVALS: i32 = 4;
    pub const CODE_PTR: i32 = 8;
    pub const CELLS: i32 = 16;

    pub fn cellOff(idx: u32) i32 {
        return @as(i32, @intCast(@as(u32, @intCast(CELLS)) + idx * 8));
    }

    pub fn byteSize(num_upvals: u32) u32 {
        const raw: u32 = @as(u32, @intCast(CELLS)) + num_upvals * 8;
        return (raw + 15) & ~@as(u32, 15);
    }
};

/// Arena chunk header (`ChunkHdr: { next: ?*ChunkHdr, size: u64 }`).
pub const ChunkHdr = struct {
    pub const NEXT: i32 = 0;
    pub const SIZE: i32 = 8;
    pub const HEADER_SIZE: u32 = 16;
};

/// Standalone mmap tracking node (`DynNode: { next: ?*DynNode, size: u64, ptr: u64, pad: u64 }`).
pub const DynNode = struct {
    pub const NEXT: i32 = 0;
    pub const SIZE: i32 = 8;
    pub const PTR: i32 = 16;
    pub const BYTE_SIZE: u32 = 32;
};

pub const RecordSchema = struct {
    id: u32,
    field_strs: []u32, // string_ids in field index order 0..field_count-1
    field_tags: []u8, // proven tag masks per field

    pub fn findField(self: *const RecordSchema, str_id: u32) ?u32 {
        for (self.field_strs, 0..) |s, i| {
            if (s == str_id) return @intCast(i);
        }
        return null;
    }
};

pub const SiteLayout = struct {
    site_id: u32,
    group_id: u32,
    kind: TableKind,
    lifetime: proof.LifetimeClass,
    schema_id: ?u32 = null, // non-null when kind == .record
    /// If non-null, this site's `TableHdr` lives directly on its owning function's stack frame
    /// at `[rbp + stack_off]` (zero heap/arena allocation; reset in-place on loop iteration for G1!).
    stack_off: ?i32 = null,
    /// For `.loop_ping_pong`: alternate slot `[rbp + stack_off_alt]` + unique live carry register.
    stack_off_alt: ?i32 = null,
    ping_pong_carry_reg: ?u16 = null,
    byte_size: u32 = Tbl.HEAP_HDR_SIZE,
    /// True when this site uniquely owns every `.table` value stored into it (closed-allowlist proof,
    /// trialed in `table-fallback-v1`): overwrites/erases/drops recursively call `tbl_drop`.
    owns_children: bool = false,
    /// True when every allocation from this site is uniquely owned by `owns_children` parents
    /// (or reclaimed by a `loop_local_drop` slot at every call site of its factory).
    owned_by_parent: bool = false,
    /// True when the site's alias group is queried with `#t` (enables B6 border tracking on 3-state bools).
    has_len_query: bool = false,
    /// For `.record` sites: bit `fi` is 1 iff `pr.sites[site_id]` unconditionally initializes schema
    /// field `fi` in its straight-line constructor block before any read, copy, branch, or call.
    ctor_field_mask: u64 = 0,
};

pub const FuncLayout = struct {
    func_id: u32,
    num_regs: u16,
    num_local_cells: u16,
    /// Total stack frame bytes below `rbp` (multiple of 16).
    frame_size: u32,
    /// Prefix of frame below `rbp` that must be zeroed on entry (excludes uninitialized loop hoist/split scratch).
    zero_end_bytes: u32 = 0,
    /// Prefix of the register area `[HEADER_SIZE .. HEADER_SIZE + num_regs*16)` that must be zeroed on entry
    /// (tightened to `HEADER_SIZE + max_live_in_reg * 16` whenever `!hasRealOpenRead(f)`).
    reg_zero_end_bytes: u32 = 0,
    /// Stack offsets of non-record stack-allocated tables in this function whose backing buffers
    /// must be deterministically freed when this frame exits.
    stack_dyn_offs: []i32 = &.{},
    /// Stack offsets of stack-allocated tables (record or dynamic) with `owns_children = true`
    /// whose owned children must be dropped via `tbl_drop_children` on frame exit.
    stack_owns_offs: []i32 = &.{},
    /// Per-PC stack offset for fresh-factory-returned or overflow-stack `.new_table` drop slots (active in opt & --no-opt).
    drop_slot_offs: []?i32 = &.{},
    /// Optional 2nd ping-pong drop-slot stack offset for single-owner loop-carried drop-slotted tables.
    drop_slot_alt_offs: []?i32 = &.{},
    /// Optional single non-captured carry register selecting between `drop_slot_offs[pc]` and `drop_slot_alt_offs[pc]`.
    drop_slot_carry_regs: []?u16 = &.{},
    /// Return slot index (`0..7`) carrying the fresh factory table for `.call` drop slots (`0` for `.new_table`).
    drop_slot_ret_slots: []u8 = &.{},
    /// Flat list of all drop-slot stack offsets in this function to drop on frame exit (includes alt ping-pong slots).
    all_drop_offs: []i32 = &.{},
    /// Per-PC stack offset for proven non-escaping single-instance `.closure` allocations (G1/H2).
    closure_stack_off: []?i32 = &.{},
    /// Per-local-cell stack offset when all capturing closures stay within this frame (0 arena allocs!).
    cell_stack_off: []?i32 = &.{},
    /// True if local capture cell `c` may be captured by an escaping closure and needs `.close_upvalues` detach.
    cell_escapes: []bool = &.{},
    /// Base byte offset below `rbp` for register 0 (default `FrameHdr.HEADER_SIZE`; overridden for inlined leaves).
    reg_base_abs: u32 = FrameHdr.HEADER_SIZE,
    /// Stack base offset relative to `rbp` for 4 hoisted loop-invariant dense `[DATA_PTR, AUX_PTR]` slots (64 bytes, 0 if no loops).
    hoisted_base_off: i32 = 0,
    /// Stack base offset relative to `rbp` for 12 hoisted loop-invariant read-only record field `[payload, tag]` slots (192 bytes, 0 if no loops).
    hoisted_fields_base_off: i32 = 0,
    /// Stack base offset relative to `rbp` for 3-phase interior loop splitting `[phase, orig_lim, fast_lo, fast_hi]` (32 bytes, 0 if no loops).
    split_base_off: i32 = 0,
    /// Optional zero-copy stack-slot aliases for read-only parameters of an inlined callee.
    inline_param_off: [16]?i32 = @splat(null),

    /// Offset of hoisted dense `DATA_PTR` slot `s` (0..3) relative to `rbp`.
    pub fn hoistedPtrOff(self: *const FuncLayout, slot: u8) i32 {
        return self.hoisted_base_off + @as(i32, slot) * 16;
    }
    /// Offset of hoisted `.boxed9` `AUX_PTR` (`tags_ptr`) or `any_index` bound slot `s` (0..3) relative to `rbp`.
    pub fn hoistedAuxOff(self: *const FuncLayout, slot: u8) i32 {
        return self.hoisted_base_off + @as(i32, slot) * 16 + 8;
    }
    /// Offset of hoisted read-only closed-record field payload slot `s` (0..11) relative to `rbp`.
    pub fn hoistedFieldValOff(self: *const FuncLayout, slot: u8) i32 {
        return self.hoisted_fields_base_off + @as(i32, slot) * 16;
    }
    /// Offset of hoisted read-only closed-record field tag slot `s` (0..11) relative to `rbp`.
    pub fn hoistedFieldTagOff(self: *const FuncLayout, slot: u8) i32 {
        return self.hoisted_fields_base_off + @as(i32, slot) * 16 + 8;
    }
    pub fn splitPhaseOff(self: *const FuncLayout) i32 {
        return self.split_base_off;
    }
    pub fn splitOrigLimOff(self: *const FuncLayout) i32 {
        return self.split_base_off + 8;
    }
    pub fn splitFastLoOff(self: *const FuncLayout) i32 {
        return self.split_base_off + 16;
    }
    pub fn splitFastHiOff(self: *const FuncLayout) i32 {
        return self.split_base_off + 24;
    }
    /// Offset of register `r`'s 16-byte `[payload, tag]` slot relative to `rbp` (always negative `i32`).
    pub fn regPayloadOff(self: *const FuncLayout, r: u16) i32 {
        if (r < self.inline_param_off.len) {
            if (self.inline_param_off[r]) |off| return off;
        }
        return -@as(i32, @intCast(self.reg_base_abs + (@as(u32, r) + 1) * 16));
    }

    pub fn regTagOff(self: *const FuncLayout, r: u16) i32 {
        return self.regPayloadOff(r) + 8;
    }

    /// Offset of local upvalue cell pointer `c` relative to `rbp`.
    pub fn cellPtrOff(self: *const FuncLayout, c: u16) i32 {
        const base: u32 = FrameHdr.HEADER_SIZE + @as(u32, self.num_regs) * 16;
        return -@as(i32, @intCast(base + (@as(u32, c) + 1) * 8));
    }
};

pub const LayoutResult = struct {
    funcs: []FuncLayout,
    sites: []SiteLayout,
    schemas: []RecordSchema,
    /// True if any function has a closure / upvalue / call requiring full frame header.
    needs_arena: bool = false,
    needs_dynamic_table: bool = false,
    needs_dense_table: bool = false,
    needs_boxed9_table: bool = false,
    needs_record_table: bool = false,
    any_owns_children: bool = false,
};

const GroupSummary = struct {
    used: bool = false,
    key_tags: u8 = 0,
    val_tags: u8 = 0,
    has_nil_write: bool = false,
    has_explicit_nil_write: bool = false,
    has_index_access: bool = false,
    has_field_access: bool = false,
    has_dynamic_index: bool = false,
    has_non_pos_key: bool = false,
    has_pure_int_write: bool = false,
    has_pure_float_write: bool = false,
    has_non_seq_write: bool = false,
    has_len_query: bool = false,
    has_bulk_or_stride_loop: bool = false,
    has_unit_one_init: bool = false,
    has_non_unit_loop: bool = false,
    multi_table_pressure: bool = false,
    field_overflow: bool = false,
    field_strs: [proof.max_record_fields]u32 = @splat(0),
    field_tags: [proof.max_record_fields]u8 = @splat(0),
    field_count: u8 = 0,
    kind: TableKind = .dynamic,
    schema_id: ?u32 = null,
};

/// Returns true if `f` has any open `all_results` operand that may read arbitrary prefix local registers
/// (an open `.call` with `ins.b == all_results`, or an open `.ret` NOT immediately preceded by a matching
/// tail-call `.call` at `pc - 1` with `call.a == ret.a` and `call.c == all_results`).
pub fn hasRealOpenRead(f: *const cfg.FuncCfg) bool {
    const code = f.proto.code;
    for (code, 0..) |ins, pc_u| {
        if (ins.op == .call and ins.b == bc.all_results) return true;
        if (ins.op == .ret and ins.b == bc.all_results) {
            const is_direct_tail = (pc_u > 0 and code[pc_u - 1].op == .call and
                code[pc_u - 1].a == ins.a and code[pc_u - 1].c == bc.all_results and
                f.pc_to_block[pc_u - 1] == f.pc_to_block[pc_u]);
            if (!is_direct_tail) return true;
        }
    }
    return false;
}

pub fn compute(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    no_opt: bool,
) !LayoutResult {
    const num_sites = prog.sites.len;
    const groups = try mem.alloc(GroupSummary, num_sites);
    @memset(groups, .{});

    // Detect if any site overflowed the 64-site mask (conservative soundness guard).
    var any_site_overflow = num_sites >= 64;
    if (!any_site_overflow) {
        for (pr.sites) |sp| {
            if (sp.val_sites_overflow or sp.key_sites_overflow or sp.stored_into_overflow) {
                any_site_overflow = true;
                break;
            }
        }
    }

    const site_root = try mem.alloc(u32, num_sites);
    for (pr.sites, 0..) |sp, sid| {
        site_root[sid] = if (sp.merge_group < num_sites) sp.merge_group else @as(u32, @intCast(sid));
    }

    // Step 1: Merge all site proofs by `merge_group` so aliased sites get ONE unified layout.
    for (pr.sites, 0..) |sp, sid| {
        const root = site_root[sid];
        const g = &groups[root];
        g.used = true;
        g.key_tags |= sp.key_tags;
        g.val_tags |= sp.val_tags;
        g.has_nil_write = g.has_nil_write or sp.has_nil_write;
        g.has_explicit_nil_write = g.has_explicit_nil_write or sp.has_explicit_nil_write;
        g.has_pure_int_write = g.has_pure_int_write or sp.has_pure_int_write;
        g.has_pure_float_write = g.has_pure_float_write or sp.has_pure_float_write;
        g.has_index_access = g.has_index_access or sp.has_index_access;
        g.has_field_access = g.has_field_access or sp.has_field_access;
        g.has_dynamic_index = g.has_dynamic_index or sp.has_dynamic_index;
        g.has_non_pos_key = g.has_non_pos_key or sp.has_non_pos_key;
        g.has_non_seq_write = g.has_non_seq_write or sp.has_non_seq_write;
        g.has_len_query = g.has_len_query or sp.has_len_query;
        g.field_overflow = g.field_overflow or sp.field_overflow;

        if (!g.field_overflow) {
            for (0..sp.field_count) |fi| {
                const fstr = sp.field_strs[fi];
                const ftag = sp.field_val_tags[fi];
                var found = false;
                for (0..g.field_count) |gi| {
                    if (g.field_strs[gi] == fstr) {
                        g.field_tags[gi] |= ftag;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    if (g.field_count >= proof.max_record_fields) {
                        g.field_overflow = true;
                        break;
                    }
                    g.field_strs[g.field_count] = fstr;
                    g.field_tags[g.field_count] = ftag;
                    g.field_count += 1;
                }
            }
        }
    }

    // Step 1b: Scan single-block numeric `for` loops to classify B1/B2/B3 bool array access patterns
    // (pure CFG + proof facts: bulk/strided fill loops and multi-table L1 pressure).
    if (!any_site_overflow and num_sites > 0) {
        const func_bool_groups = try mem.alloc(u16, prog.funcs.len);
        @memset(func_bool_groups, 0);
        for (prog.sites, 0..) |site, sid| {
            const sp = &pr.sites[sid];
            const root = if (sp.merge_group < num_sites) sp.merge_group else @as(u32, @intCast(sid));
            const g = &groups[root];
            const only_bools = (g.val_tags & ~(proof.TAG_BOOL | proof.TAG_NIL)) == 0 and (g.val_tags & proof.TAG_BOOL) != 0;
            if (only_bools and !g.has_field_access and !g.has_dynamic_index and !g.has_non_pos_key and
                (g.key_tags & ~proof.TAG_INT) == 0)
            {
                func_bool_groups[site.func_id] +|= 1;
            }
        }
        for (prog.sites, 0..) |site, sid| {
            if (func_bool_groups[site.func_id] >= 4) {
                const sp = &pr.sites[sid];
                const root = if (sp.merge_group < num_sites) sp.merge_group else @as(u32, @intCast(sid));
                groups[root].multi_table_pressure = true;
            }
        }

        for (prog.funcs, 0..) |f, fid| {
            const fp = &pr.funcs[fid];
            if (!fp.reachable or f.loops.len == 0 or f.num_regs == 0) continue;
            const code = f.proto.code;
            const fstate = try mem.alloc(proof.Fact, f.num_regs);
            for (f.loops, 0..) |lp, lid| {
                if (!lp.is_for_loop or lp.header_pc == 0 or code[lp.header_pc - 1].op != .for_prep) continue;
                if (lp.header_pc >= lp.latch_pc or lp.latch_pc >= code.len) continue;
                if (code[lp.latch_pc].op != .for_loop) continue;
                if (f.pc_to_block[lp.header_pc] != f.pc_to_block[lp.latch_pc]) continue;
                const prep_pc = lp.header_pc - 1;
                const prep_bi = f.pc_to_block[prep_pc];
                @memcpy(fstate, fp.block_in[prep_bi * f.num_regs .. (prep_bi + 1) * f.num_regs]);
                var ppc: u32 = f.blocks[prep_bi].start_pc;
                while (ppc < prep_pc) : (ppc += 1) {
                    stepFstate(fstate, code[ppc], fp.pc_result[ppc]);
                }
                const init_f = if (lp.for_base_reg < f.num_regs) fstate[lp.for_base_reg] else proof.Fact.top();
                const bi = f.pc_to_block[lp.header_pc];
                @memcpy(fstate, fp.block_in[bi * f.num_regs .. (bi + 1) * f.num_regs]);
                const idx_reg = lp.for_base_reg + 3;
                var pc: u32 = f.blocks[bi].start_pc;
                while (pc < lp.latch_pc) : (pc += 1) {
                    const ins = code[pc];
                    if (pc >= lp.header_pc and ins.op == .set_index and ins.b == idx_reg) {
                        const tf = if (ins.a < f.num_regs) fstate[ins.a] else proof.Fact.top();
                        if (!tf.sites_overflow and tf.sites != 0) {
                            const vf = if (ins.c < f.num_regs) fstate[ins.c] else proof.Fact.top();
                            const is_const_bool_or_nil = vf.const_kind == .boolean or vf.const_kind == .nil;
                            const step_const = pr.loop_const_step[fid][lid];
                            const is_unit_one = (step_const != null and step_const.? == 1) and
                                (init_f.const_kind == .int and init_f.const_i64 == 1);
                            const is_non_unit = step_const == null or step_const.? != 1 or
                                (init_f.const_kind == .int and init_f.const_i64 > 1);
                            var mask = tf.sites;
                            while (mask != 0) {
                                const sid: usize = @ctz(mask);
                                mask &= mask - 1;
                                if (sid < num_sites) {
                                    const root = if (pr.sites[sid].merge_group < num_sites)
                                        pr.sites[sid].merge_group
                                    else
                                        @as(u32, @intCast(sid));
                                    if (is_const_bool_or_nil) groups[root].has_bulk_or_stride_loop = true;
                                    if (is_unit_one) groups[root].has_unit_one_init = true;
                                    if (is_non_unit) groups[root].has_non_unit_loop = true;
                                }
                            }
                        }
                    }
                    stepFstate(fstate, ins, fp.pc_result[pc]);
                }
            }
        }
    }

    // Step 1c (Trialed `#10 cross-call-loop-v1` `reconcileFlatMask`): Unify compatible pure-flat `.record`
    // candidate groups whose sites meet in any reachable polymorphic `Fact` (param, cell/upval, block_in,
    // or pc_result) whenever their field union fits in `<= proof.max_record_fields` (64).
    if (!any_site_overflow and num_sites > 0) {
        const mergeRecFact = struct {
            fn run(fact: proof.Fact, s_root: []u32, grps: []GroupSummary) void {
                if (fact.sites_overflow or @popCount(fact.sites) < 2) return;
                // Collect distinct group roots and verify all are pure-flat record candidates.
                var roots_buf: [64]u32 = undefined;
                var n_roots: usize = 0;
                var mask = fact.sites;
                while (mask != 0) {
                    const sid: usize = @ctz(mask);
                    mask &= mask - 1;
                    if (sid >= s_root.len) return;
                    const r = s_root[sid];
                    const g = &grps[r];
                    if (!g.used or g.has_index_access or g.has_dynamic_index or g.field_overflow) return;
                    var seen = false;
                    for (roots_buf[0..n_roots]) |er| {
                        if (er == r) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) {
                        roots_buf[n_roots] = r;
                        n_roots += 1;
                    }
                }
                if (n_roots < 2) return;
                // Check field union fits within `proof.max_record_fields` (64).
                var u_strs: [proof.max_record_fields]u32 = undefined;
                var u_tags: [proof.max_record_fields]u8 = undefined;
                var u_cnt: usize = 0;
                var dst_root: u32 = roots_buf[0];
                for (roots_buf[0..n_roots]) |r| {
                    if (r < dst_root) dst_root = r;
                    const g = &grps[r];
                    for (0..g.field_count) |fi| {
                        const fs_id = g.field_strs[fi];
                        const ft = g.field_tags[fi];
                        var found = false;
                        for (0..u_cnt) |ui| {
                            if (u_strs[ui] == fs_id) {
                                u_tags[ui] |= ft;
                                found = true;
                                break;
                            }
                        }
                        if (!found) {
                            if (u_cnt >= proof.max_record_fields) return;
                            u_strs[u_cnt] = fs_id;
                            u_tags[u_cnt] = ft;
                            u_cnt += 1;
                        }
                    }
                }
                const dg = &grps[dst_root];
                for (roots_buf[0..n_roots]) |r| {
                    if (r == dst_root) continue;
                    const sg = &grps[r];
                    dg.key_tags |= sg.key_tags;
                    dg.val_tags |= sg.val_tags;
                    dg.has_nil_write = dg.has_nil_write or sg.has_nil_write;
                    dg.has_explicit_nil_write = dg.has_explicit_nil_write or sg.has_explicit_nil_write;
                    dg.has_pure_int_write = dg.has_pure_int_write or sg.has_pure_int_write;
                    dg.has_pure_float_write = dg.has_pure_float_write or sg.has_pure_float_write;
                    dg.has_field_access = dg.has_field_access or sg.has_field_access;
                    dg.has_len_query = dg.has_len_query or sg.has_len_query;
                    sg.used = false;
                    for (s_root) |*sr| {
                        if (sr.* == r) sr.* = dst_root;
                    }
                }
                @memcpy(dg.field_strs[0..u_cnt], u_strs[0..u_cnt]);
                @memcpy(dg.field_tags[0..u_cnt], u_tags[0..u_cnt]);
                dg.field_count = @intCast(u_cnt);
            }
        }.run;

        for (prog.funcs, 0..) |_, fid| {
            const fp = &pr.funcs[fid];
            if (!fp.reachable) continue;
            for (fp.param_facts) |pf| mergeRecFact(pf, site_root, groups);
            for (fp.cell_facts) |cf| mergeRecFact(cf, site_root, groups);
            for (fp.block_in) |bf| mergeRecFact(bf, site_root, groups);
            for (fp.pc_result) |rf| mergeRecFact(rf, site_root, groups);
        }
    }

    // Step 2: Select unified `TableKind` and build `RecordSchema`s per merge group.
    var schemas = std.ArrayList(RecordSchema).empty;
    var needs_dynamic = false;
    var needs_dense = false;
    var needs_boxed9 = false;
    var needs_record = false;

    for (groups) |*g| {
        if (!g.used) continue;
        if (any_site_overflow) {
            g.kind = .dynamic;
            needs_dynamic = true;
            continue;
        }
        const only_fields = !g.has_index_access and !g.has_dynamic_index and !g.field_overflow;
        if (only_fields and g.has_field_access and g.field_count > 0) {
            // G3 closed-shape record with u64 presence mask.
            // Canonicalize field order by `str_id` and intern identical field sets so distinct
            // allocation sites with the same closed field shape share a single `schema_id`
            // (enabling direct record-field accesses across helpers called on multiple records).
            const fc = g.field_count;
            var i_sort: usize = 1;
            while (i_sort < fc) : (i_sort += 1) {
                const key_s = g.field_strs[i_sort];
                const key_t = g.field_tags[i_sort];
                var j_sort: usize = i_sort;
                while (j_sort > 0 and g.field_strs[j_sort - 1] > key_s) : (j_sort -= 1) {
                    g.field_strs[j_sort] = g.field_strs[j_sort - 1];
                    g.field_tags[j_sort] = g.field_tags[j_sort - 1];
                }
                g.field_strs[j_sort] = key_s;
                g.field_tags[j_sort] = key_t;
            }
            var matched_sid: ?u32 = null;
            for (schemas.items) |*ex| {
                if (ex.field_strs.len == fc and std.mem.eql(u32, ex.field_strs, g.field_strs[0..fc])) {
                    for (0..fc) |fi| ex.field_tags[fi] |= g.field_tags[fi];
                    matched_sid = ex.id;
                    break;
                }
            }
            const schema_id: u32 = matched_sid orelse blk_new: {
                const sid: u32 = @intCast(schemas.items.len);
                const fstrs = try mem.alloc(u32, fc);
                const ftags = try mem.alloc(u8, fc);
                @memcpy(fstrs, g.field_strs[0..fc]);
                @memcpy(ftags, g.field_tags[0..fc]);
                try schemas.append(mem, .{
                    .id = sid,
                    .field_strs = fstrs,
                    .field_tags = ftags,
                });
                break :blk_new sid;
            };
            g.kind = .record;
            g.schema_id = schema_id;
            needs_record = true;
        } else if (only_fields and !g.has_field_access) {
            // Unused / empty `{}` table (identity + `#t == 0`), interned.
            var matched_sid: ?u32 = null;
            for (schemas.items) |ex| {
                if (ex.field_strs.len == 0) {
                    matched_sid = ex.id;
                    break;
                }
            }
            const schema_id: u32 = matched_sid orelse blk_empty: {
                const sid: u32 = @intCast(schemas.items.len);
                try schemas.append(mem, .{
                    .id = sid,
                    .field_strs = &.{},
                    .field_tags = &.{},
                });
                break :blk_empty sid;
            };
            g.kind = .record;
            g.schema_id = schema_id;
            needs_record = true;
        } else if (!g.has_field_access and !g.has_dynamic_index and !g.has_non_pos_key and
            (g.key_tags & ~(proof.TAG_INT | proof.TAG_FLOAT | proof.TAG_NIL)) == 0)
        {
            // Pure integer-keyed table: select dense typed lane where valid.
            // Note: dense_i64/dense_f64 automatically promote in-place to .dynamic
            // if a runtime hole, non-positive key, or nil write occurs!
            // Trialed `bool-array-v1` representation selection (B1 / B2 / B3):
            // - B3 (`bool_1bit`, 0.125 B/elem): non-nil contiguous boolean sequences (O(1) `#t`).
            // - B1 (`bool_2bit`, 0.25 B/elem): 3-state `{nil, bool}` or offset/strided sequences with
            //   bulk/strided loops or multi-table pressure (full B4/B5 AVX2 + B6 `#t`).
            // - B2 (`bool_1byte`, 1 B/elem): compact scalar-only `{nil, bool}` sequences (0 RMW stall + B6 `#t`).
            const only_bools = (g.val_tags & ~(proof.TAG_BOOL | proof.TAG_NIL)) == 0 and (g.val_tags & proof.TAG_BOOL) != 0;
            if (only_bools) {
                if (!g.has_nil_write and (!g.has_non_unit_loop or g.has_unit_one_init)) {
                    g.kind = .bool_1bit;
                } else if (g.has_bulk_or_stride_loop or g.multi_table_pressure) {
                    g.kind = .bool_2bit;
                } else {
                    g.kind = .bool_1byte;
                }
                needs_dense = true;
                needs_dynamic = true;
            } else if (!g.has_explicit_nil_write and (g.val_tags & ~proof.TAG_NIL) == proof.TAG_INT and (g.val_tags & proof.TAG_INT) != 0) {
                g.kind = .dense_i64;
                needs_dense = true;
                needs_boxed9 = true;
                needs_dynamic = true;
            } else if (!g.has_explicit_nil_write and (g.val_tags & ~proof.TAG_NIL) == proof.TAG_FLOAT and (g.val_tags & proof.TAG_FLOAT) != 0) {
                g.kind = .dense_f64;
                needs_dense = true;
                needs_boxed9 = true;
                needs_dynamic = true;
            } else if (!g.has_explicit_nil_write and !(g.has_pure_int_write and g.has_pure_float_write) and
                (g.val_tags & ~(proof.TAG_INT | proof.TAG_FLOAT | proof.TAG_NIL)) == 0 and
                (g.val_tags & proof.TAG_INT) != 0 and (g.val_tags & proof.TAG_FLOAT) != 0)
            {
                // Polymorphic numeric `int | float` array (e.g. seeded from `tonumber(arg[1])`): start `.dense_i64`
                // so integer runs stay 8 B/elem + AVX2, float-first runs flip in-place to `.dense_f64`.
                // Arrays with BOTH pure-int AND pure-float writes go directly to `.boxed9` (below) to avoid promotion.
                g.kind = .dense_i64;
                needs_dense = true;
                needs_boxed9 = true;
                needs_dynamic = true;
            } else {
                g.kind = .boxed9;
                needs_boxed9 = true;
                needs_dynamic = true;
            }
        } else {
            g.kind = .dynamic;
            needs_dynamic = true;
        }
    }

    // Step 3: Build per-site layouts and per-function stack frame layouts.
    const site_layouts = try mem.alloc(SiteLayout, num_sites);
    const func_layouts = try mem.alloc(FuncLayout, prog.funcs.len);

    // Track per-function running stack offset for stack-allocated non-escaping containers.
    const func_stack_bytes = try mem.alloc(u32, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const base_regs: u32 = FrameHdr.HEADER_SIZE + @as(u32, f.num_regs) * 16 + @as(u32, f.num_local_cells) * 8;
        func_stack_bytes[fid] = (base_regs + 15) & ~@as(u32, 15);
    }

    var needs_arena = prog.has_any_closure;

    // Precompute sites whose stack placement would block an acyclic parent container from owning
    // all its children (`owns_children`): if a site `sid` is stored into a parent `p` whose group
    // also receives a heap-allocated (escaping/loop-allocated) child, keep `sid` on the heap so
    // `p` can uniformly `tbl_drop` both initial and loop-replaced children.
    const keep_heap_for_owner = try mem.alloc(bool, num_sites);
    @memset(keep_heap_for_owner, false);
    if (!any_site_overflow and num_sites < 64) {
        const site_would_heap = try mem.alloc(bool, num_sites);
        for (prog.sites, 0..) |site_h, sid_h| {
            const sp_h = &pr.sites[sid_h];
            const is_pp_h = (sp_h.lifetime == .loop_ping_pong and sp_h.ping_pong_carry_reg != null);
            const root_h = site_root[sid_h];
            const bsz_h: u32 = if (groups[root_h].kind == .record) Tbl.recByteSize(groups[root_h].field_count) else Tbl.HEAP_HDR_SIZE;
            const asz_h = (bsz_h + 15) & ~@as(u32, 15);
            const need_h: u32 = if (is_pp_h) asz_h * 2 else asz_h;
            const would_stack = (sp_h.lifetime == .stack_frame or sp_h.lifetime == .loop_scratch or is_pp_h) and
                !sp_h.escapes_func and func_stack_bytes[site_h.func_id] + need_h <= 32768;
            site_would_heap[sid_h] = !would_stack;
        }
        const group_stored = try mem.alloc(u64, num_sites);
        @memset(group_stored, 0);
        const group_has_cycle = try mem.alloc(bool, num_sites);
        @memset(group_has_cycle, false);
        for (pr.sites, 0..) |psp, psid| {
            const proot = site_root[psid];
            group_stored[proot] |= psp.stored_into_sites;
            if (psp.has_cycle or psp.stored_into_overflow) group_has_cycle[proot] = true;
        }
        for (0..num_sites) |gid_c| {
            if (group_has_cycle[gid_c] or group_stored[gid_c] == 0) continue;
            var has_heap_child = false;
            var sm_c = group_stored[gid_c];
            while (sm_c != 0) {
                const csid: usize = @ctz(sm_c);
                sm_c &= sm_c - 1;
                if (csid < num_sites and site_would_heap[csid]) {
                    has_heap_child = true;
                    break;
                }
            }
            if (!has_heap_child) continue;
            sm_c = group_stored[gid_c];
            while (sm_c != 0) {
                const csid: usize = @ctz(sm_c);
                sm_c &= sm_c - 1;
                if (csid < num_sites and !site_would_heap[csid] and !pr.sites[csid].has_cycle) {
                    keep_heap_for_owner[csid] = true;
                }
            }
        }
    }

    for (prog.sites, 0..) |site, sid| {
        const sp = &pr.sites[sid];
        const root = site_root[sid];
        const g = &groups[root];
        const byte_size: u32 = if (g.kind == .record)
            Tbl.recByteSize(g.field_count)
        else
            Tbl.HEAP_HDR_SIZE;

        var ctor_mask: u64 = 0;
        if (g.kind == .record) {
            if (g.schema_id) |sc_id| {
                const sc = schemas.items[sc_id];
                for (sc.field_strs, 0..) |fstr_id, fi| {
                    if (fi < 64 and sp.hasCtorField(fstr_id)) {
                        ctor_mask |= (@as(u64, 1) << @intCast(fi));
                    }
                }
            }
        }

        var sl = SiteLayout{
            .site_id = @intCast(sid),
            .group_id = root,
            .kind = g.kind,
            .lifetime = sp.lifetime,
            .schema_id = g.schema_id,
            .stack_off = null,
            .byte_size = byte_size,
            .has_len_query = g.has_len_query,
            .ctor_field_mask = ctor_mask,
        };

        // Place strictly non-escaping stack_frame / loop_scratch / loop_ping_pong containers
        // directly on the function's stack frame in BOTH full-opt AND `--no-opt` (G1 lifetime model)!
        _ = no_opt;
        const aligned_sz = (byte_size + 15) & ~@as(u32, 15);
        const is_ping_pong = (sp.lifetime == .loop_ping_pong and sp.ping_pong_carry_reg != null);
        const needed_bytes: u32 = if (is_ping_pong) aligned_sz * 2 else aligned_sz;
        const can_stack =
            (sp.lifetime == .stack_frame or sp.lifetime == .loop_scratch or is_ping_pong) and
            !sp.escapes_func and
            !keep_heap_for_owner[sid] and
            func_stack_bytes[site.func_id] + needed_bytes <= 32768;

        if (can_stack) {
            func_stack_bytes[site.func_id] += aligned_sz;
            sl.stack_off = -@as(i32, @intCast(func_stack_bytes[site.func_id]));
            if (is_ping_pong) {
                func_stack_bytes[site.func_id] += aligned_sz;
                sl.stack_off_alt = -@as(i32, @intCast(func_stack_bytes[site.func_id]));
                sl.ping_pong_carry_reg = sp.ping_pong_carry_reg;
            }
        } else {
            needs_arena = true;
        }

        site_layouts[sid] = sl;
    }

    // Step 2b: Deterministic stack-placement for non-escaping closures, their capture cells,
    // and loop/function-local tables captured only by those stack closures (active in BOTH
    // full-opt AND `--no-opt`, dynamic-width bitsets). Computed before `computeOwnsChildren`
    // and `func_drop_offs` so both can safely handle stack-captured records/borrowed children.
    const func_cl_offs = try mem.alloc([]?i32, prog.funcs.len);
    const func_cell_offs = try mem.alloc([]?i32, prog.funcs.len);
    const func_cell_esc = try mem.alloc([]bool, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const cl_offs = try mem.alloc(?i32, f.proto.code.len);
        @memset(cl_offs, null);
        const cell_offs = try mem.alloc(?i32, f.num_local_cells);
        @memset(cell_offs, null);
        const cell_esc = try mem.alloc(bool, f.num_local_cells);
        @memset(cell_esc, true);

        const fp = &pr.funcs[fid];
        if (fp.reachable and f.proto.code.len > 0 and f.num_regs > 0 and fp.live_words > 0) {
            if (f.num_local_cells > 0) @memset(cell_esc, false);

            for (f.proto.code, 0..) |ins, cpc| {
                if (ins.op != .closure) continue;
                const child_fid = f.child_func_ids[ins.b];
                const child_f = &prog.funcs[child_fid];
                const ok = try analyzeStackClosure(mem, prog, pr, &f, fp, child_f, @intCast(cpc), cell_esc);
                if (ok) {
                    const cl_sz = (ClosureObj.byteSize(@intCast(child_f.upvals.len)) + 15) & ~@as(u32, 15);
                    if (func_stack_bytes[fid] + cl_sz <= 32768) {
                        func_stack_bytes[fid] += cl_sz;
                        cl_offs[cpc] = -@as(i32, @intCast(func_stack_bytes[fid]));
                    }
                }
            }

            if (f.num_local_cells > 0) {
                for (f.proto.code, 0..) |ins, cpc| {
                    if (ins.op != .closure) continue;
                    const child_fid = f.child_func_ids[ins.b];
                    const child_f = &prog.funcs[child_fid];
                    const is_stack = (cl_offs[cpc] != null) and !childCapturesParentUpval(prog, child_f);
                    if (!is_stack) {
                        for (child_f.upvals) |uv| {
                            if (uv.in_stack and uv.parent_cell_idx < f.num_local_cells) {
                                cell_esc[uv.parent_cell_idx] = true;
                            }
                        }
                    }
                }
                for (0..f.num_local_cells) |ci| {
                    if (!cell_esc[ci] and func_stack_bytes[fid] + 16 <= 32768) {
                        func_stack_bytes[fid] += 16;
                        cell_offs[ci] = -@as(i32, @intCast(func_stack_bytes[fid]));
                    } else {
                        cell_esc[ci] = true;
                    }
                }

                // Stack-place loop-local / function-local tables captured ONLY by non-escaping stack closures!
                for (prog.sites, 0..) |sinfo, sid| {
                    if (sinfo.func_id != fid or site_layouts[sid].stack_off != null) continue;
                    const sl = &site_layouts[sid];
                    const aligned_sz = (sl.byte_size + 15) & ~@as(u32, 15);
                    if (func_stack_bytes[fid] + aligned_sz > 32768) continue;
                    if (try analyzeStackCapturedTable(mem, prog, pr, &f, fp, sinfo.pc, cl_offs, cell_offs, cell_esc)) {
                        func_stack_bytes[fid] += aligned_sz;
                        sl.stack_off = -@as(i32, @intCast(func_stack_bytes[fid]));
                        sl.lifetime = if (sinfo.loop_id != null) .loop_scratch else .stack_frame;
                    }
                }
            }
        }
        func_cl_offs[fid] = cl_offs;
        func_cell_offs[fid] = cell_offs;
        func_cell_esc[fid] = cell_esc;
    }

    // Step 3: Closed-allowlist `owns_children` ownership graph (trialed in `table-fallback-v1`,
    // generalized uniformly to arrays, dynamic tables, flat records, and nested acyclic containers;
    // active in BOTH full-opt AND `--no-opt`, dynamic-width bitsets, ZERO fixed 256/512 caps).
    const any_owns_children = try computeOwnsChildren(
        mem,
        prog,
        pr,
        site_layouts,
        groups,
        any_site_overflow,
        func_cl_offs,
        func_cell_offs,
        func_cell_esc,
    );

    // Step 4: Per-function drop-slot allocations for BOTH fresh-factory calls (`mk(i)` in loops OR
    // helpers called from loops!) AND non-escaping `.new_table` sites that exceeded the 32 KiB stack
    // frame budget (`stack_off == null`), supporting 1-slot (including stack-captured!) and 2-slot ping-pong!
    const func_drop_offs = try mem.alloc([]?i32, prog.funcs.len);
    const func_drop_alt_offs = try mem.alloc([]?i32, prog.funcs.len);
    const func_drop_carry_regs = try mem.alloc([]?u16, prog.funcs.len);
    const func_drop_ret_slots = try mem.alloc([]u8, prog.funcs.len);
    const func_all_drops = try mem.alloc([]i32, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const doffs = try mem.alloc(?i32, f.proto.code.len);
        @memset(doffs, null);
        const daoffs = try mem.alloc(?i32, f.proto.code.len);
        @memset(daoffs, null);
        const dcregs = try mem.alloc(?u16, f.proto.code.len);
        @memset(dcregs, null);
        const drslots = try mem.alloc(u8, f.proto.code.len);
        @memset(drslots, 0);
        var dlist: std.ArrayList(i32) = .empty;
        const fp = &pr.funcs[fid];
        if (fp.reachable and f.num_regs > 0 and fp.live_words > 0) {
            const fstate = try mem.alloc(proof.Fact, f.num_regs);
            var fsc = try FactoryScratch.init(mem, f.blocks.len, fp.live_words, f.num_regs);
            for (f.blocks, 0..) |b, bi| {
                @memcpy(fstate, fp.block_in[bi * f.num_regs .. (bi + 1) * f.num_regs]);
                var pc: u32 = b.start_pc;
                while (pc < b.end_pc) : (pc += 1) {
                    const ins = f.proto.code[pc];
                    defer stepFstate(fstate, ins, fp.pc_result[pc]);
                    var prod_owns_children = false;
                    var all_own_children = true;
                    var ret_slot: u8 = 0;
                    if (ins.op == .call) {
                        if (ins.a >= f.num_regs) continue;
                        const cf = fp.readReg(&f, pc, fstate, ins.a);
                        if ((cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0 or cf.funcs_overflow or cf.funcs == 0) continue;
                        var all_factories = true;
                        var slot_set = false;
                        var fm = cf.funcs;
                        while (fm != 0) {
                            const cfid: usize = @ctz(fm);
                            fm &= fm - 1;
                            if (cfid >= prog.funcs.len or pr.funcs[cfid].is_recursive) {
                                all_factories = false;
                                break;
                            }
                            const fmask = pr.funcs[cfid].fresh_table_factory_sites;
                            if (fmask == 0) {
                                all_factories = false;
                                break;
                            }
                            if (!slot_set) {
                                ret_slot = pr.funcs[cfid].fresh_table_factory_ret_slot;
                                slot_set = true;
                            } else if (ret_slot != pr.funcs[cfid].fresh_table_factory_ret_slot) {
                                all_factories = false;
                                break;
                            }
                            var sm = fmask;
                            while (sm != 0) {
                                const csid: usize = @ctz(sm);
                                sm &= sm - 1;
                                if (csid >= site_layouts.len or site_layouts[csid].stack_off != null) {
                                    all_factories = false;
                                    break;
                                }
                                if (site_layouts[csid].owns_children) {
                                    prod_owns_children = true;
                                } else if ((pr.sites[csid].val_tags & proof.TAG_TABLE) != 0) {
                                    all_own_children = false;
                                }
                            }
                            if (!all_factories) break;
                        }
                        if (!all_factories) continue;
                        if (ins.c == bc.all_results) {
                            if (pc + 1 >= b.end_pc) continue;
                            const next_ins = f.proto.code[pc + 1];
                            if (next_ins.op != .call or next_ins.b != bc.all_results or next_ins.a >= ins.a) continue;
                            const arg_idx: usize = @as(usize, ins.a - next_ins.a - 1) + @as(usize, ret_slot);
                            const ncf = fp.readReg(&f, pc + 1, fstate, next_ins.a);
                            var next_ok = false;
                            if (ncf.singleBuiltin()) |nbid| {
                                next_ok = (nbid == .b_print or nbid == .b_type);
                            } else if ((ncf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !ncf.funcs_overflow and ncf.funcs != 0) {
                                next_ok = true;
                                var nfm = ncf.funcs;
                                while (nfm != 0) {
                                    const nfid: usize = @ctz(nfm);
                                    nfm &= nfm - 1;
                                    if (nfid >= prog.funcs.len) {
                                        next_ok = false;
                                        break;
                                    }
                                    if (arg_idx < pr.funcs[nfid].param_escapes.len and pr.funcs[nfid].param_escapes[arg_idx]) {
                                        next_ok = false;
                                        break;
                                    }
                                }
                            }
                            if (!next_ok) continue;
                            const live_after_next = try mem.alloc(u64, fp.live_words);
                            computeLiveAfterPc(&f, fp, @intCast(bi), pc + 1, live_after_next);
                            if (proof.hasBitSlice(live_after_next, ins.a)) continue;
                            const aligned_base = (func_stack_bytes[fid] + 7) & ~@as(u32, 7);
                            if (aligned_base + 8 <= 32768) {
                                func_stack_bytes[fid] = aligned_base + 8;
                                const doff0 = -@as(i32, @intCast(func_stack_bytes[fid]));
                                doffs[pc] = doff0;
                                drslots[pc] = ret_slot;
                                try dlist.append(mem, doff0);
                            }
                            continue;
                        }
                    } else if (ins.op == .new_table) {
                        const sid = f.pc_site_id[pc] orelse continue;
                        if (sid >= site_layouts.len or site_layouts[sid].stack_off != null) continue;
                        if (ins.a >= f.num_regs) continue;
                        if (pr.sites[sid].has_cycle) continue;
                        if (site_layouts[sid].owns_children) {
                            prod_owns_children = true;
                        } else if ((pr.sites[sid].val_tags & proof.TAG_TABLE) != 0) {
                            all_own_children = false;
                        }
                    } else {
                        continue;
                    }
                    if (try analyzeLoopLocalFactoryCall(
                        mem,
                        prog,
                        pr,
                        &f,
                        fp,
                        pc,
                        ret_slot,
                        prod_owns_children,
                        all_own_children,
                        func_cl_offs[fid],
                        func_cell_offs[fid],
                        func_cell_esc[fid],
                        &fsc,
                    )) |dres| {
                        const need_b: u32 = if (dres.carry_reg != null) 16 else 8;
                        const aligned_base = (func_stack_bytes[fid] + 7) & ~@as(u32, 7);
                        if (aligned_base + need_b <= 32768) {
                            func_stack_bytes[fid] = aligned_base + 8;
                            const doff0 = -@as(i32, @intCast(func_stack_bytes[fid]));
                            doffs[pc] = doff0;
                            drslots[pc] = ret_slot;
                            try dlist.append(mem, doff0);
                            if (dres.carry_reg) |creg| {
                                func_stack_bytes[fid] += 8;
                                const doff1 = -@as(i32, @intCast(func_stack_bytes[fid]));
                                daoffs[pc] = doff1;
                                dcregs[pc] = creg;
                                try dlist.append(mem, doff1);
                            }
                        }
                    }
                }
            }
        }
        func_drop_offs[fid] = doffs;
        func_drop_alt_offs[fid] = daoffs;
        func_drop_carry_regs[fid] = dcregs;
        func_drop_ret_slots[fid] = drslots;
        func_all_drops[fid] = try dlist.toOwnedSlice(mem);
    }

    // Compute `owned_by_parent` for every site (used by H2 retention gate in `u_plan.zig`).
    try markOwnedByParent(mem, prog, pr, site_layouts, func_drop_offs);

    for (prog.funcs, 0..) |f, fid| {
        // Record end of initialized register/cell/table/drop area BEFORE adding loop scratch (never read before write).
        var zero_end = (func_stack_bytes[fid] + 7) & ~@as(u32, 7);
        var has_stack_cl = false;
        for (func_cl_offs[fid]) |co| {
            if (co != null) {
                has_stack_cl = true;
                break;
            }
        }
        var has_stack_tbl = false;
        for (prog.sites, 0..) |sinfo, sid| {
            if (sinfo.func_id == fid and (site_layouts[sid].stack_off != null or site_layouts[sid].stack_off_alt != null)) {
                has_stack_tbl = true;
                break;
            }
        }
        const open_read = hasRealOpenRead(&f);
        const regs_area_end = FrameHdr.HEADER_SIZE + @as(u32, f.num_regs) * 16;
        var reg_zero_end: u32 = @min(zero_end, regs_area_end);
        if (!open_read and f.blocks.len > 0) {
            var max_init_r: u32 = f.proto.num_params;
            for (f.proto.num_params..f.num_regs) |r_u| {
                if (proof.isLiveIn(&pr.funcs[fid], 0, @intCast(r_u))) {
                    max_init_r = @intCast(r_u + 1);
                }
            }
            const tight = FrameHdr.HEADER_SIZE + max_init_r * 16;
            if (tight < reg_zero_end) reg_zero_end = tight;
            if (f.num_local_cells == 0 and !has_stack_cl and !has_stack_tbl and func_all_drops[fid].len == 0) {
                if (tight < zero_end) zero_end = tight;
            }
        }
        // Reserve 256 bytes for up to 16 hoisted loop-invariant dense [DATA_PTR, AUX_PTR] slots
        // and 192 bytes for up to 12 hoisted read-only closed-record field [payload, tag] slots when function has loops.
        var hoisted_base_off: i32 = 0;
        var hoisted_fields_base_off: i32 = 0;
        var split_base_off: i32 = 0;
        if (f.loops.len > 0) {
            func_stack_bytes[fid] = (func_stack_bytes[fid] + 7) & ~@as(u32, 7);
            func_stack_bytes[fid] += 256;
            hoisted_base_off = -@as(i32, @intCast(func_stack_bytes[fid]));
            func_stack_bytes[fid] += 192;
            hoisted_fields_base_off = -@as(i32, @intCast(func_stack_bytes[fid]));
            func_stack_bytes[fid] += 32;
            split_base_off = -@as(i32, @intCast(func_stack_bytes[fid]));
        }

        // Reserve 16-byte aligned frame size (keep minimum 64 bytes).
        const sz = (func_stack_bytes[fid] + 15) & ~@as(u32, 15);
        var dyn_offs: std.ArrayList(i32) = .empty;
        var owns_offs: std.ArrayList(i32) = .empty;
        for (prog.sites, 0..) |sinfo, sid| {
            if (sinfo.func_id != fid) continue;
            const sl = site_layouts[sid];
            if (sl.kind != .record) {
                if (sl.stack_off) |off0| try dyn_offs.append(mem, off0);
                if (sl.stack_off_alt) |off1| try dyn_offs.append(mem, off1);
            }
            if (sl.owns_children) {
                if (sl.stack_off) |off0| try owns_offs.append(mem, off0);
                if (sl.stack_off_alt) |off1| try owns_offs.append(mem, off1);
            }
        }
        func_layouts[fid] = .{
            .func_id = @intCast(fid),
            .num_regs = f.num_regs,
            .num_local_cells = f.num_local_cells,
            .frame_size = sz,
            .zero_end_bytes = zero_end,
            .reg_zero_end_bytes = reg_zero_end,
            .stack_dyn_offs = try dyn_offs.toOwnedSlice(mem),
            .stack_owns_offs = try owns_offs.toOwnedSlice(mem),
            .drop_slot_offs = func_drop_offs[fid],
            .drop_slot_alt_offs = func_drop_alt_offs[fid],
            .drop_slot_carry_regs = func_drop_carry_regs[fid],
            .drop_slot_ret_slots = func_drop_ret_slots[fid],
            .all_drop_offs = func_all_drops[fid],
            .closure_stack_off = func_cl_offs[fid],
            .cell_stack_off = func_cell_offs[fid],
            .cell_escapes = func_cell_esc[fid],
            .hoisted_base_off = hoisted_base_off,
            .hoisted_fields_base_off = hoisted_fields_base_off,
            .split_base_off = split_base_off,
        };
    }

    return .{
        .funcs = func_layouts,
        .sites = site_layouts,
        .schemas = try schemas.toOwnedSlice(mem),
        .needs_arena = needs_arena,
        .needs_dynamic_table = needs_dynamic,
        .needs_dense_table = needs_dense,
        .needs_boxed9_table = needs_boxed9,
        .needs_record_table = needs_record,
        .any_owns_children = any_owns_children,
    };
}

fn childCapturesParentUpval(prog: *const cfg.Program, child_f: *const cfg.FuncCfg) bool {
    for (child_f.proto.code) |cins| {
        if (cins.op != .closure) continue;
        const gfid = child_f.child_func_ids[cins.b];
        const gf = &prog.funcs[gfid];
        for (gf.upvals) |guv| {
            if (!guv.in_stack) return true;
        }
    }
    return false;
}

fn factHasGroup(fact: proof.Fact, site_layouts: []const SiteLayout, group_id: u32) bool {
    if ((fact.tags & proof.TAG_TABLE) == 0) return false;
    if (fact.sites_overflow) return true;
    var m = fact.sites;
    while (m != 0) {
        const sid: usize = @ctz(m);
        m &= m - 1;
        if (sid < site_layouts.len and site_layouts[sid].group_id == group_id) return true;
    }
    return false;
}

fn computeLiveAfterPc(
    f: *const cfg.FuncCfg,
    fp: *const proof.FuncProof,
    bid: u32,
    pc: u32,
    out_live: []u64,
) void {
    const words = fp.live_words;
    const base = @as(usize, bid) * words;
    @memcpy(out_live, fp.live_out[base .. base + words]);
    const blk = f.blocks[bid];
    var ipc: u32 = blk.end_pc;
    while (ipc > pc + 1) {
        ipc -= 1;
        proof.livenessStep(out_live, f, f.proto.code[ipc]);
    }
}

/// Exact single-instruction forward step for per-register `Fact` state (`fstate`),
/// handling multi-destination `.call` / `.tfor_call` and `.for_prep` / `.for_loop` in addition
/// to single-destination `cfg.writtenReg(ins)` ops.
fn stepFstate(fstate: []proof.Fact, ins: bc.Instr, pc_res: proof.Fact) void {
    const nreg = fstate.len;
    switch (ins.op) {
        .call => {
            if (ins.c == bc.all_results) {
                var rr: usize = ins.a;
                while (rr < nreg) : (rr += 1) fstate[rr] = proof.Fact.top();
            } else {
                var rk: usize = 0;
                while (rk < ins.c and @as(usize, ins.a) + rk < nreg) : (rk += 1) {
                    fstate[@as(usize, ins.a) + rk] = if (rk == 0) pc_res else proof.Fact.top();
                }
            }
        },
        .for_prep, .for_loop => {
            const idx_r: usize = @as(usize, ins.a) + 3;
            if (idx_r < nreg) fstate[idx_r] = pc_res;
        },
        else => {
            if (cfg.writtenReg(ins)) |wr| {
                if (wr < nreg) fstate[wr] = pc_res;
            }
        },
    }
}

/// Closed-allowlist ownership solver for `owns_children` (trialed in `table-fallback-v1`).
/// Uses dynamic-width `[]u64` bitsets (zero fixed 256/512 caps) and strict closed allowlists
/// for producers, single-owning-store dead-after-store, and temporary non-escaping borrows.
fn computeOwnsChildren(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    site_layouts: []SiteLayout,
    groups: []const GroupSummary,
    any_site_overflow: bool,
    func_cl_offs: []const []?i32,
    func_cell_offs: []const []?i32,
    func_cell_esc: []const []bool,
) !bool {
    if (any_site_overflow or prog.sites.len == 0 or prog.sites.len >= 64) return false;

    const nfn = prog.funcs.len;
    // Transitive per-function mutation mask over group IDs (bit g set => function may mutate group g).
    const func_mut_groups = try mem.alloc(u64, nfn);
    @memset(func_mut_groups, 0);
    for (prog.funcs, 0..) |f, fid| {
        const fp = &pr.funcs[fid];
        if (!fp.reachable or f.num_regs == 0) continue;
        const fstate = try mem.alloc(proof.Fact, f.num_regs);
        for (f.blocks, 0..) |b, bi| {
            @memcpy(fstate, fp.block_in[bi * f.num_regs .. (bi + 1) * f.num_regs]);
            var pc: u32 = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                const ins = f.proto.code[pc];
                defer stepFstate(fstate, ins, fp.pc_result[pc]);
                switch (ins.op) {
                    .set_index, .set_field, .set_index2 => {
                        if (ins.a < f.num_regs) {
                            const tf = fp.readReg(&f, pc, fstate, ins.a);
                            if (tf.sites_overflow) {
                                func_mut_groups[fid] = ~@as(u64, 0);
                            } else {
                                var m = tf.sites;
                                while (m != 0) {
                                    const sid: usize = @ctz(m);
                                    m &= m - 1;
                                    if (sid < site_layouts.len) {
                                        func_mut_groups[fid] |= (@as(u64, 1) << @intCast(site_layouts[sid].group_id));
                                    }
                                }
                            }
                        }
                    },
                    .set_list => {
                        if (ins.c < f.num_regs) {
                            const tf = fp.readReg(&f, pc, fstate, ins.c);
                            if (tf.sites_overflow) {
                                func_mut_groups[fid] = ~@as(u64, 0);
                            } else {
                                var m = tf.sites;
                                while (m != 0) {
                                    const sid: usize = @ctz(m);
                                    m &= m - 1;
                                    if (sid < site_layouts.len) {
                                        func_mut_groups[fid] |= (@as(u64, 1) << @intCast(site_layouts[sid].group_id));
                                    }
                                }
                            }
                        }
                    },
                    .call => {
                        const cf = fp.readReg(&f, pc, fstate, ins.a);
                        if (cf.singleBuiltin() == null and (cf.funcs_overflow or (cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0)) {
                            func_mut_groups[fid] = ~@as(u64, 0);
                        }
                    },
                    else => {},
                }
            }
        }
    }
    var cg_changed = true;
    while (cg_changed) {
        cg_changed = false;
        for (0..nfn) |fid| {
            for (pr.call_edges[fid]) |callee| {
                if (callee < nfn) {
                    const next = func_mut_groups[fid] | func_mut_groups[callee];
                    if (next != func_mut_groups[fid]) {
                        func_mut_groups[fid] = next;
                        cg_changed = true;
                    }
                }
            }
        }
    }

    var any_owns = false;
    var progressed = true;
    while (progressed) {
        progressed = false;
        for (groups, 0..) |g, gid_u| {
            if (!g.used) continue;
            if (g.kind != .dynamic and g.kind != .boxed9 and g.kind != .record) continue;
            if ((g.val_tags & proof.TAG_TABLE) == 0) continue;
            const gid: u32 = @intCast(gid_u);

            // Skip if already proven
            var already = false;
            var g_site_mask: u64 = 0;
            var acyclic = true;
            for (site_layouts, 0..) |sl, sid| {
                if (sl.group_id != gid) continue;
                if (sl.owns_children) already = true;
                g_site_mask |= (@as(u64, 1) << @intCast(sid));
                if (pr.sites[sid].has_cycle or pr.sites[sid].stored_into_overflow) {
                    acyclic = false;
                    break;
                }
            }
            if (already or !acyclic or g_site_mask == 0) continue;

            if (try verifyGroupOwnsChildren(mem, prog, pr, site_layouts, func_mut_groups, gid, g_site_mask, func_cl_offs, func_cell_offs, func_cell_esc)) {
                for (site_layouts) |*sl| {
                    if (sl.group_id == gid) sl.owns_children = true;
                }
                any_owns = true;
                progressed = true;
            }
        }
    }
    return any_owns;
}

fn verifyGroupOwnsChildren(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    site_layouts: []const SiteLayout,
    func_mut_groups: []const u64,
    gid: u32,
    g_site_mask: u64,
    func_cl_offs: []const []?i32,
    func_cell_offs: []const []?i32,
    func_cell_esc: []const []bool,
) !bool {
    const g_bit: u64 = @as(u64, 1) << @intCast(gid);
    var saw_table_store = false;

    // Post-store borrow seeds per (func, pc): aliases of a fresh child that remain live after
    // storing it into `gid` seamlessly transition into Pass 2's closed-allowlist borrow tracker `B`.
    const func_post_seeds = try mem.alloc([]?[]u64, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const seeds = try mem.alloc(?[]u64, f.proto.code.len);
        @memset(seeds, null);
        func_post_seeds[fid] = seeds;
    }

    // Pass 1 across ALL reachable functions: verify every write touching `gid` uses the closed
    // allowlist AND every `.table` value written into `gid` is strictly fresh & single-store.
    for (prog.funcs, 0..) |f, fid| {
        const fp = &pr.funcs[fid];
        if (!fp.reachable or f.num_regs == 0 or fp.live_words == 0) continue;
        const nreg = f.num_regs;
        const fstate = try mem.alloc(proof.Fact, nreg);

        for (f.blocks, 0..) |b, bi| {
            @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
            var pc: u32 = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                const ins = f.proto.code[pc];
                defer stepFstate(fstate, ins, fp.pc_result[pc]);
                switch (ins.op) {
                    .set_index2 => {
                        if (ins.a < nreg and factHasGroup(fp.readReg(&f, pc, fstate, ins.a), site_layouts, gid)) return false;
                    },
                    .call => {
                        // Reject passing a `gid` container to an unknown call
                        var g_arg = false;
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a + 1;
                            while (r < nreg) : (r += 1) {
                                if (factHasGroup(fp.readReg(&f, pc, fstate, r), site_layouts, gid)) g_arg = true;
                            }
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                                if (factHasGroup(fp.readReg(&f, pc, fstate, ins.a + 1 + k), site_layouts, gid)) g_arg = true;
                            }
                        }
                        if (g_arg) {
                            const cf = fp.readReg(&f, pc, fstate, ins.a);
                            if (cf.singleBuiltin()) |bid| {
                                switch (bid) {
                                    .b_print, .b_type => {},
                                    else => return false,
                                }
                            } else if ((cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                // Known user callees are checked uniformly across all reachable functions.
                            } else {
                                return false;
                            }
                        }
                    },
                    .set_index, .set_field => {
                        if (ins.a >= nreg or !factHasGroup(fp.readReg(&f, pc, fstate, ins.a), site_layouts, gid)) continue;
                        if (ins.c >= nreg) return false;
                        const vf = fp.readReg(&f, pc, fstate, ins.c);
                        if ((vf.tags & proof.TAG_TABLE) == 0) continue;
                        saw_table_store = true;
                        if (!try verifyFreshChildStore(mem, prog, pr, site_layouts, &f, fp, pc, ins.c, vf, g_site_mask, func_cl_offs, func_cell_offs, func_cell_esc, func_post_seeds, 0)) {
                            return false;
                        }
                    },
                    .set_list => {
                        if (ins.c >= nreg or !factHasGroup(fp.readReg(&f, pc, fstate, ins.c), site_layouts, gid)) continue;
                        if (ins.b == bc.all_results) return false;
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                            const vreg = ins.a + k;
                            const vf = fp.readReg(&f, pc, fstate, vreg);
                            if ((vf.tags & proof.TAG_TABLE) == 0) continue;
                            saw_table_store = true;
                            if (!try verifyFreshChildStore(mem, prog, pr, site_layouts, &f, fp, pc, vreg, vf, g_site_mask, func_cl_offs, func_cell_offs, func_cell_esc, func_post_seeds, 0)) {
                                return false;
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    // Pass 2 across ALL reachable functions: closed-allowlist temporary borrow tracker `B` for
    // every `.table` element read out of `gid` AND every fresh child kept live after storing into `gid`.
    for (prog.funcs, 0..) |f, fid| {
        const fp = &pr.funcs[fid];
        if (!fp.reachable or f.num_regs == 0 or fp.live_words == 0) continue;
        const nreg = f.num_regs;
        const nblk = f.blocks.len;
        const words = fp.live_words;

        const fstate = try mem.alloc(proof.Fact, nreg);
        const cl_offs = func_cl_offs[fid];
        const cell_offs = func_cell_offs[fid];
        const cell_esc = func_cell_esc[fid];
        const post_seeds = func_post_seeds[fid];

        const borrow_in = try mem.alloc(u64, nblk * words);
        @memset(borrow_in, 0);
        const cur_b = try mem.alloc(u64, words);
        const live_tmp = try mem.alloc(u64, words);
        const borrowed_cells = try mem.alloc(bool, f.num_local_cells);
        @memset(borrowed_cells, false);
        const mut_pcs = try mem.alloc(bool, f.proto.code.len);
        @memset(mut_pcs, false);

        var b_changed = true;
        while (b_changed) {
            b_changed = false;
            for (f.blocks, 0..) |b, bi| {
                @memcpy(cur_b, borrow_in[bi * words .. (bi + 1) * words]);
                @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
                var pc: u32 = b.start_pc;
                while (pc < b.end_pc) : (pc += 1) {
                    const ins = f.proto.code[pc];
                    defer stepFstate(fstate, ins, fp.pc_result[pc]);

                    // Check if `pc` can mutate `gid` (direct store, stack reset, or mutating call):
                    // NO borrowed child register may remain live across a mutation of `gid`!
                    var mutates_g = false;
                    switch (ins.op) {
                        .set_index, .set_field, .set_index2 => {
                            if (ins.a < nreg and factHasGroup(fp.readReg(&f, pc, fstate, ins.a), site_layouts, gid)) mutates_g = true;
                        },
                        .set_list => {
                            if (ins.c < nreg and factHasGroup(fp.readReg(&f, pc, fstate, ins.c), site_layouts, gid)) mutates_g = true;
                        },
                        .new_table => {
                            if (f.pc_site_id[pc]) |sid| {
                                if (sid < site_layouts.len and site_layouts[sid].group_id == gid and site_layouts[sid].stack_off != null) {
                                    mutates_g = true;
                                }
                            }
                        },
                        .call => {
                            const cf = fp.readReg(&f, pc, fstate, ins.a);
                            if (cf.singleBuiltin() != null) {
                                // No admitted builtin mutates a table.
                            } else if ((cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                var fm = cf.funcs;
                                while (fm != 0) {
                                    const cfid: usize = @ctz(fm);
                                    fm &= fm - 1;
                                    if (cfid < func_mut_groups.len and (func_mut_groups[cfid] & g_bit) != 0) {
                                        mutates_g = true;
                                    }
                                }
                            } else {
                                mutates_g = true;
                            }
                        },
                        else => {},
                    }
                    if (mutates_g) {
                        mut_pcs[pc] = true;
                        computeLiveAfterPc(&f, fp, @intCast(bi), pc, live_tmp);
                        for (0..words) |w| {
                            if ((cur_b[w] & live_tmp[w]) != 0) return false;
                        }
                    }

                    // Closed allowlist on every instruction reading/writing borrowed regs `cur_b`
                    switch (ins.op) {
                        .move => {
                            if (proof.hasBitSlice(cur_b, ins.b)) {
                                if (ins.a >= nreg) return false;
                                if (f.reg_captured[ins.a]) {
                                    const ci = f.reg_cell_idx[ins.a] orelse return false;
                                    if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;
                                    borrowed_cells[ci] = true;
                                }
                                proof.setBitSlice(cur_b, ins.a);
                            } else {
                                proof.clearBitSlice(cur_b, ins.a);
                            }
                        },
                        .get_field, .get_index => {
                            if (ins.op == .get_index and proof.hasBitSlice(cur_b, ins.c)) return false;
                            const from_g = ins.b < nreg and factHasGroup(fp.readReg(&f, pc, fstate, ins.b), site_layouts, gid);
                            const from_b = proof.hasBitSlice(cur_b, ins.b);
                            const res_is_tbl = (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0;
                            if ((from_g or from_b) and res_is_tbl) {
                                if (ins.a >= nreg) return false;
                                if (f.reg_captured[ins.a]) {
                                    const ci = f.reg_cell_idx[ins.a] orelse return false;
                                    if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;
                                    borrowed_cells[ci] = true;
                                }
                                proof.setBitSlice(cur_b, ins.a);
                            } else {
                                proof.clearBitSlice(cur_b, ins.a);
                            }
                        },
                        .get_index2 => {
                            if (proof.hasBitSlice(cur_b, ins.c)) return false;
                            if (ins.aux >= 0 and proof.hasBitSlice(cur_b, @intCast(ins.aux))) return false;
                            const from_g = ins.b < nreg and factHasGroup(fp.readReg(&f, pc, fstate, ins.b), site_layouts, gid);
                            const from_b = proof.hasBitSlice(cur_b, ins.b);
                            const res_is_tbl = (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0;
                            if ((from_g or from_b) and res_is_tbl) {
                                if (ins.a >= nreg) return false;
                                if (f.reg_captured[ins.a]) {
                                    const ci = f.reg_cell_idx[ins.a] orelse return false;
                                    if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;
                                    borrowed_cells[ci] = true;
                                }
                                proof.setBitSlice(cur_b, ins.a);
                            } else {
                                proof.clearBitSlice(cur_b, ins.a);
                            }
                        },
                        .len, .not, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                            proof.clearBitSlice(cur_b, ins.a);
                        },
                        .eq, .ne => {
                            proof.clearBitSlice(cur_b, ins.a);
                        },
                        .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
                            proof.clearBitSlice(cur_b, ins.a);
                        },
                        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                            // Scalar arithmetic/comparison/concat faults on `.table` and never produces or escapes a table.
                            proof.clearBitSlice(cur_b, ins.a);
                        },
                        .set_global => {
                            if (proof.hasBitSlice(cur_b, ins.a)) return false;
                        },
                        .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                            proof.clearBitSlice(cur_b, ins.a);
                        },
                        .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues => {},
                        .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => {},
                        .for_prep, .for_loop => {
                            if (proof.hasBitSlice(cur_b, ins.a) or proof.hasBitSlice(cur_b, ins.a + 1) or proof.hasBitSlice(cur_b, ins.a + 2)) return false;
                            proof.clearBitSlice(cur_b, ins.a + 3);
                            if (ins.op == .for_prep) proof.clearBitSlice(cur_b, ins.a);
                        },
                        .set_field => {
                            // Never store a borrowed child as a field value (`q.best = q[1]`)!
                            if (proof.hasBitSlice(cur_b, ins.c)) return false;
                            // Mutating a borrowed child is safe if value is non-table OR all target sites already own children.
                            if (proof.hasBitSlice(cur_b, ins.a)) {
                                if (ins.c >= nreg) return false;
                                if ((fp.readReg(&f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0) {
                                    const tf_a = fp.readReg(&f, pc, fstate, ins.a);
                                    if ((tf_a.tags & ~(proof.TAG_TABLE | proof.TAG_NIL)) != 0 or tf_a.sites_overflow or tf_a.sites == 0) return false;
                                    var sm_a = tf_a.sites;
                                    while (sm_a != 0) {
                                        const sa: usize = @ctz(sm_a);
                                        sm_a &= sm_a - 1;
                                        if (sa >= site_layouts.len or !site_layouts[sa].owns_children) return false;
                                    }
                                }
                            }
                        },
                        .set_index => {
                            if (proof.hasBitSlice(cur_b, ins.b) or proof.hasBitSlice(cur_b, ins.c)) return false;
                            if (proof.hasBitSlice(cur_b, ins.a)) {
                                if (ins.c >= nreg) return false;
                                if ((fp.readReg(&f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0) {
                                    const tf_a = fp.readReg(&f, pc, fstate, ins.a);
                                    if ((tf_a.tags & ~(proof.TAG_TABLE | proof.TAG_NIL)) != 0 or tf_a.sites_overflow or tf_a.sites == 0) return false;
                                    var sm_a = tf_a.sites;
                                    while (sm_a != 0) {
                                        const sa: usize = @ctz(sm_a);
                                        sm_a &= sm_a - 1;
                                        if (sa >= site_layouts.len or !site_layouts[sa].owns_children) return false;
                                    }
                                }
                            }
                        },
                        .set_index2 => {
                            if (proof.hasBitSlice(cur_b, ins.a) or proof.hasBitSlice(cur_b, ins.b) or proof.hasBitSlice(cur_b, ins.c)) return false;
                            if (ins.aux >= 0 and proof.hasBitSlice(cur_b, @intCast(ins.aux))) return false;
                        },
                        .set_list => {
                            if (proof.hasBitSlice(cur_b, ins.c)) return false;
                            if (ins.b == bc.all_results) {
                                var r: u16 = ins.a;
                                while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_b, r)) return false;
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                    if (proof.hasBitSlice(cur_b, ins.a + k)) return false;
                                }
                            }
                        },
                        .set_upval => {
                            if (proof.hasBitSlice(cur_b, ins.a)) return false;
                        },
                        .ret => {
                            if (ins.b == bc.all_results) {
                                var r: u16 = ins.a;
                                while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_b, r)) return false;
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                    if (proof.hasBitSlice(cur_b, ins.a + k)) return false;
                                }
                            }
                        },
                        .call => {
                            if (proof.hasBitSlice(cur_b, ins.a)) {
                                // Only a verified stack closure capturing a borrowed child may sit in callee position
                                const cf_cal = fp.readReg(&f, pc, fstate, ins.a);
                                if ((cf_cal.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0 or cf_cal.funcs_overflow or cf_cal.funcs == 0) return false;
                            }
                            var passed_b = false;
                            if (ins.b == bc.all_results) {
                                var r: u16 = ins.a + 1;
                                while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_b, r)) {
                                    passed_b = true;
                                };
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                                    if (proof.hasBitSlice(cur_b, ins.a + 1 + k)) passed_b = true;
                                }
                            }
                            if (passed_b) {
                                const cf = fp.readReg(&f, pc, fstate, ins.a);
                                if (cf.singleBuiltin()) |bi_opt| {
                                    switch (bi_opt) {
                                        .b_print, .b_type => {},
                                        else => return false,
                                    }
                                } else if (ins.b != bc.all_results and (cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                    var k2: u16 = 0;
                                    while (k2 < ins.b and ins.a + 1 + k2 < nreg) : (k2 += 1) {
                                        if (!proof.hasBitSlice(cur_b, ins.a + 1 + k2)) continue;
                                        var fm2 = cf.funcs;
                                        while (fm2 != 0) {
                                            const cfid2: usize = @ctz(fm2);
                                            fm2 &= fm2 - 1;
                                            if (cfid2 >= prog.funcs.len) return false;
                                            if (k2 < pr.funcs[cfid2].param_escapes.len and pr.funcs[cfid2].param_escapes[k2]) return false;
                                        }
                                    }
                                } else {
                                    return false;
                                }
                            }
                            if (ins.c == bc.all_results) {
                                var r: u16 = ins.a;
                                while (r < nreg) : (r += 1) proof.clearBitSlice(cur_b, r);
                            } else {
                                var rk: u16 = 0;
                                while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur_b, ins.a + rk);
                            }
                        },
                        .closure => {
                            const cfid = f.child_func_ids[ins.b];
                            const child_f = &prog.funcs[cfid];
                            var captures_borrowed = false;
                            for (child_f.upvals, 0..) |uv, ui| {
                                if (uv.in_stack and proof.hasBitSlice(cur_b, uv.index)) {
                                    captures_borrowed = true;
                                    if (pc >= cl_offs.len or cl_offs[pc] == null) return false;
                                    if (ui >= pr.funcs[cfid].upval_escapes.len or pr.funcs[cfid].upval_escapes[ui]) return false;
                                    for (child_f.proto.code) |ch_ins| {
                                        if (ch_ins.op == .set_upval and ch_ins.b == ui) return false;
                                    }
                                    if (cfid < func_mut_groups.len and (func_mut_groups[cfid] & g_bit) != 0) return false;
                                }
                            }
                            if (captures_borrowed) {
                                if (ins.a >= nreg or f.reg_captured[ins.a]) return false;
                                proof.setBitSlice(cur_b, ins.a);
                            } else {
                                proof.clearBitSlice(cur_b, ins.a);
                            }
                        },
                        .halt => {},
                        else => return false,
                    }
                    if (post_seeds[pc]) |seed_mask| {
                        for (0..words) |w| cur_b[w] |= seed_mask[w];
                        for (0..nreg) |rr| {
                            if (f.reg_captured[rr] and proof.hasBitSlice(seed_mask, @intCast(rr))) {
                                const ci_s = f.reg_cell_idx[rr] orelse return false;
                                if (ci_s >= cell_esc.len or cell_esc[ci_s] or cell_offs[ci_s] == null) return false;
                                borrowed_cells[ci_s] = true;
                            }
                        }
                    }
                }
                for (b.succs) |sb| {
                    for (0..words) |w| {
                        const edge_w = cur_b[w] & fp.live_in[sb * words + w];
                        const next = borrow_in[sb * words + w] | edge_w;
                        if (next != borrow_in[sb * words + w]) {
                            borrow_in[sb * words + w] = next;
                            b_changed = true;
                        }
                    }
                }
            }
        }
        if (b_changed) return false;

        // Verify EVERY closure in `f` capturing ANY borrowed cell (including closures created before the read!)
        // is a non-escaping, non-mutating stack closure that is completely DEAD across every mutation of `gid`!
        var any_bcell = false;
        for (borrowed_cells) |bc_on| if (bc_on) {
            any_bcell = true;
            break;
        };
        if (any_bcell) {
            const cl_in = try mem.alloc(u64, nblk * words);
            const cl_cur = try mem.alloc(u64, words);
            for (f.proto.code, 0..) |cins, cpc_u| {
                if (cins.op != .closure) continue;
                const child_fid = f.child_func_ids[cins.b];
                const child_f = &prog.funcs[child_fid];
                var captures_b = false;
                for (child_f.upvals, 0..) |uv, ui| {
                    if (uv.in_stack and uv.parent_cell_idx < borrowed_cells.len and borrowed_cells[uv.parent_cell_idx]) {
                        captures_b = true;
                        if (cpc_u >= cl_offs.len or cl_offs[cpc_u] == null) return false;
                        if (ui >= pr.funcs[child_fid].upval_escapes.len or pr.funcs[child_fid].upval_escapes[ui]) return false;
                        for (child_f.proto.code) |ch_ins| {
                            if (ch_ins.op == .set_upval and ch_ins.b == ui) return false;
                        }
                        if (child_fid < func_mut_groups.len and (func_mut_groups[child_fid] & g_bit) != 0) return false;
                    }
                }
                if (!captures_b) continue;
                @memset(cl_in, 0);
                var cl_chg = true;
                while (cl_chg) {
                    cl_chg = false;
                    for (f.blocks, 0..) |blk, bi| {
                        @memcpy(cl_cur, cl_in[bi * words .. (bi + 1) * words]);
                        var pc: u32 = blk.start_pc;
                        while (pc < blk.end_pc) : (pc += 1) {
                            if (mut_pcs[pc]) {
                                computeLiveAfterPc(&f, fp, @intCast(bi), pc, live_tmp);
                                for (0..words) |w| {
                                    if ((cl_cur[w] & live_tmp[w]) != 0) return false;
                                }
                            }
                            if (pc == cpc_u) {
                                proof.setBitSlice(cl_cur, cins.a);
                                continue;
                            }
                            const sub = f.proto.code[pc];
                            switch (sub.op) {
                                .move => {
                                    if (proof.hasBitSlice(cl_cur, sub.b)) proof.setBitSlice(cl_cur, sub.a) else proof.clearBitSlice(cl_cur, sub.a);
                                },
                                .call => {
                                    if (sub.c == bc.all_results) {
                                        var r: u16 = sub.a;
                                        while (r < nreg) : (r += 1) proof.clearBitSlice(cl_cur, r);
                                    } else {
                                        var rk: u16 = 0;
                                        while (rk < sub.c and sub.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cl_cur, sub.a + rk);
                                    }
                                },
                                .for_prep, .for_loop => {
                                    proof.clearBitSlice(cl_cur, sub.a + 3);
                                    if (sub.op == .for_prep) proof.clearBitSlice(cl_cur, sub.a);
                                },
                                else => if (cfg.writtenReg(sub)) |wr| proof.clearBitSlice(cl_cur, wr),
                            }
                        }
                        for (blk.succs) |sb| {
                            for (0..words) |w| {
                                const edge_w = cl_cur[w] & fp.live_in[sb * words + w];
                                const next = cl_in[sb * words + w] | edge_w;
                                if (next != cl_in[sb * words + w]) {
                                    cl_in[sb * words + w] = next;
                                    cl_chg = true;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    return saw_table_store;
}

/// Closed-allowlist verifier for a single fresh `.table` store `store_pc` into an `owns_children` candidate:
///   1. Producer of `val_reg` MUST be either a `.new_table` site `csid` in `f` OR a direct `.call`
///      to a `fresh_table_factory_site` callee producing `csid` (with `stack_off == null` and acyclic).
///   2. Forward alias tracking from `prod_pc` allows ONLY self-initialization + THIS single owning
///      store `store_pc` (at the same loop depth as `prod_pc`, never duplicated inside an inner loop!).
///   3. Immediately after `store_pc` (or same-block post-store self-init), EVERY alias register is dead!
fn recordPostSeed(mem: std.mem.Allocator, slot: *?[]u64, mask: []const u64) !void {
    var any = false;
    for (mask) |w| if (w != 0) {
        any = true;
        break;
    };
    if (!any) return;
    if (slot.*) |existing| {
        for (existing, 0..) |*dst, w| dst.* |= mask[w];
    } else {
        const copy = try mem.alloc(u64, mask.len);
        @memcpy(copy, mask);
        slot.* = copy;
    }
}

fn verifyFreshChildStore(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    site_layouts: []const SiteLayout,
    f: *const cfg.FuncCfg,
    fp: *const proof.FuncProof,
    store_pc: u32,
    val_reg: u16,
    vf: proof.Fact,
    parent_site_mask: u64,
    func_cl_offs: []const []?i32,
    func_cell_offs: []const []?i32,
    func_cell_esc: []const []bool,
    func_post_seeds: [][]?[]u64,
    depth: u8,
) !bool {
    if (val_reg >= f.num_regs) return false;
    const cl_offs = func_cl_offs[f.id];
    const cell_offs = func_cell_offs[f.id];
    const cell_esc = func_cell_esc[f.id];
    const used_cap_cells = try mem.alloc(bool, f.num_local_cells);
    @memset(used_cap_cells, false);
    if (f.reg_captured[val_reg]) {
        const ci = f.reg_cell_idx[val_reg] orelse return false;
        if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;
        used_cap_cells[ci] = true;
    }
    if ((vf.tags & ~(proof.TAG_TABLE | proof.TAG_NIL)) != 0 or (vf.tags & proof.TAG_TABLE) == 0 or vf.sites_overflow or vf.sites == 0) return false;
    {
        var sm_v = vf.sites;
        while (sm_v != 0) {
            const csid: usize = @ctz(sm_v);
            sm_v &= sm_v - 1;
            if (csid >= site_layouts.len) return false;
            if (site_layouts[csid].stack_off != null) return false;
            // Acyclicity: every child site must not transitively reach any site of parent group `parent_site_mask`
            if (pr.sites[csid].has_cycle or (pr.sites[csid].reach_sites & parent_site_mask) != 0) return false;
        }
    }

    const nreg = f.num_regs;
    const nblk = f.blocks.len;
    const words = fp.live_words;
    const store_bid = f.pc_to_block[store_pc];
    const store_lid = f.blocks[store_bid].loop_id;

    // Locate all reaching fresh producer PCs in `f` (either `.new_table` sites, multi-target
    // fresh-factory `.call`s, or—at depth 0 in a non-recursive loop-free helper—a forwarded param).
    const is_prod_pc = try mem.alloc(bool, f.proto.code.len);
    @memset(is_prod_pc, false);
    const prod_dsts = try mem.alloc(u16, f.proto.code.len);
    @memset(prod_dsts, 0);
    var prod_count: usize = 0;
    var param_origin: ?u16 = null;

    {
        const visited = try mem.alloc(bool, nblk);
        @memset(visited, false);
        const queue = try mem.alloc(u32, nblk);
        const fstate = try mem.alloc(proof.Fact, nreg);
        var qh: usize = 0;
        var qt: usize = 0;
        var trace_r: u16 = val_reg;
        visited[store_bid] = true;
        queue[qt] = store_bid;
        qt += 1;
        while (qh < qt) : (qh += 1) {
            const cbid = queue[qh];
            const cb = f.blocks[cbid];
            var found_def = false;
            var bp: u32 = if (cbid == store_bid) store_pc else cb.end_pc;
            while (bp > cb.start_pc) {
                bp -= 1;
                const bins = f.proto.code[bp];
                if (bins.op == .move and bins.a == trace_r) {
                    if (cbid != store_bid) return false;
                    if (bins.b >= nreg) return false;
                    if (f.reg_captured[bins.b]) {
                        const ci_m = f.reg_cell_idx[bins.b] orelse return false;
                        if (ci_m >= cell_esc.len or cell_esc[ci_m] or cell_offs[ci_m] == null) return false;
                        used_cap_cells[ci_m] = true;
                    }
                    trace_r = bins.b;
                    continue;
                }
                const writes_tr = if (bins.op == .call)
                    (bins.c == bc.all_results and trace_r >= bins.a) or
                        (bins.c != bc.all_results and trace_r >= bins.a and trace_r < bins.a + bins.c)
                else if (bins.op == .for_prep)
                    (trace_r == bins.a or trace_r == bins.a + 3)
                else if (bins.op == .for_loop)
                    (trace_r == bins.a + 3)
                else if (cfg.writtenReg(bins)) |wr| wr == trace_r else false;
                if (!writes_tr) continue;
                found_def = true;
                if (f.blocks[cbid].loop_id != store_lid) return false;
                if (bins.op == .new_table and bins.a == trace_r) {
                    const bsid = f.pc_site_id[bp] orelse return false;
                    if (bsid >= 64 or (vf.sites & (@as(u64, 1) << @intCast(bsid))) == 0) return false;
                    if (!is_prod_pc[bp]) {
                        is_prod_pc[bp] = true;
                        prod_dsts[bp] = trace_r;
                        prod_count += 1;
                    }
                } else if (bins.op == .call and bins.c != bc.all_results and bins.c >= 1) {
                    @memcpy(fstate, fp.block_in[@as(usize, cbid) * nreg .. (@as(usize, cbid) + 1) * nreg]);
                    var spc: u32 = cb.start_pc;
                    while (spc < bp) : (spc += 1) {
                        stepFstate(fstate, f.proto.code[spc], fp.pc_result[spc]);
                    }
                    const cf = fp.readReg(f, bp, fstate, bins.a);
                    if ((cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0 or cf.funcs_overflow or cf.funcs == 0) return false;
                    var fm = cf.funcs;
                    var slot_set = false;
                    var rslot: u8 = 0;
                    while (fm != 0) {
                        const cfid: usize = @ctz(fm);
                        fm &= fm - 1;
                        if (cfid >= prog.funcs.len or pr.funcs[cfid].is_recursive) return false;
                        const fmask = pr.funcs[cfid].fresh_table_factory_sites;
                        if (fmask == 0) return false;
                        if (!slot_set) {
                            rslot = pr.funcs[cfid].fresh_table_factory_ret_slot;
                            slot_set = true;
                        } else if (rslot != pr.funcs[cfid].fresh_table_factory_ret_slot) return false;
                        var sm_f = fmask;
                        while (sm_f != 0) {
                            const fsid: usize = @ctz(sm_f);
                            sm_f &= sm_f - 1;
                            if (fsid >= site_layouts.len or site_layouts[fsid].stack_off != null) return false;
                            if (pr.sites[fsid].has_cycle or (pr.sites[fsid].reach_sites & parent_site_mask) != 0) return false;
                        }
                    }
                    if (!slot_set or trace_r != bins.a + @as(u16, rslot)) return false;
                    if (!is_prod_pc[bp]) {
                        is_prod_pc[bp] = true;
                        prod_dsts[bp] = trace_r;
                        prod_count += 1;
                    }
                } else {
                    return false;
                }
                break;
            }
            if (!found_def) {
                if (cb.preds.len == 0) {
                    if (cbid == 0 and depth == 0 and f.id > 0 and !pr.funcs[f.id].is_recursive and
                        store_lid == null and trace_r < f.num_params and !f.reg_captured[trace_r])
                    {
                        if (param_origin != null and param_origin.? != trace_r) return false;
                        param_origin = trace_r;
                    } else {
                        return false;
                    }
                } else {
                    for (cb.preds) |pb| {
                        if (pb < nblk and !visited[pb]) {
                            visited[pb] = true;
                            queue[qt] = pb;
                            qt += 1;
                        }
                    }
                }
            }
        }
    }
    if (param_origin != null and prod_count > 0) return false;
    if (param_origin == null and prod_count == 0) return false;

    for (f.proto.code, 0..) |_, pc_u| {
        if (!is_prod_pc[pc_u]) continue;
        const pd = prod_dsts[pc_u];
        if (pd >= nreg) return false;
        if (f.reg_captured[pd]) {
            const ci = f.reg_cell_idx[pd] orelse return false;
            if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;
            used_cap_cells[ci] = true;
        }
    }

    const cap_live_pcs = try mem.alloc(bool, f.proto.code.len);
    @memset(cap_live_pcs, false);

    // Forward closed-allowlist alias tracker `T` starting at `prod_pcs` (or block 0 entry for `param_origin`).
    // At `store_pc`, `T` records `may_at_store` and clears `cur_t` — all post-store uses are audited
    // by Pass 2's unified borrow tracker `B` (seeded with `may_at_store` immediately after `store_pc`).
    const in_t = try mem.alloc(u64, nblk * words);
    @memset(in_t, 0);
    if (param_origin) |pi| proof.setBitSlice(in_t[0..words], pi);
    const cur_t = try mem.alloc(u64, words);
    const may_at_prod = try mem.alloc(u64, f.proto.code.len * words);
    @memset(may_at_prod, 0);
    const may_at_store = try mem.alloc(u64, words);
    @memset(may_at_store, 0);
    const vstate = try mem.alloc(proof.Fact, nreg);

    var changed = true;
    while (changed) {
        changed = false;
        for (f.blocks, 0..) |b, bi| {
            @memcpy(cur_t, in_t[bi * words .. (bi + 1) * words]);
            @memcpy(vstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
            var pc: u32 = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                defer stepFstate(vstate, f.proto.code[pc], fp.pc_result[pc]);
                if (is_prod_pc[pc]) {
                    const pbase = @as(usize, pc) * words;
                    for (0..words) |w| may_at_prod[pbase + w] |= cur_t[w];
                    @memset(cur_t, 0);
                    proof.setBitSlice(cur_t, prod_dsts[pc]);
                    if (f.reg_captured[prod_dsts[pc]]) cap_live_pcs[pc] = true;
                    continue;
                }
                for (0..nreg) |rr| {
                    if (f.reg_captured[rr] and proof.hasBitSlice(cur_t, @intCast(rr))) {
                        cap_live_pcs[pc] = true;
                        break;
                    }
                }
                const ins = f.proto.code[pc];
                if (pc == store_pc) {
                    for (0..words) |w| may_at_store[w] |= cur_t[w];
                    if (!proof.hasBitSlice(cur_t, val_reg)) return false;
                    if (ins.op == .call) {
                        // Helper-call ownership transfer (`depth > 0`): callee must not be in `cur_t`,
                        // and `val_reg` must be the ONLY argument slot holding `cur_t`.
                        if (proof.hasBitSlice(cur_t, ins.a) or ins.b == bc.all_results) return false;
                        var ka: u16 = 0;
                        while (ka < ins.b and ins.a + 1 + ka < nreg) : (ka += 1) {
                            const ar = ins.a + 1 + ka;
                            if (ar != val_reg and proof.hasBitSlice(cur_t, ar)) return false;
                        }
                        @memset(cur_t, 0);
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) proof.clearBitSlice(may_at_store, r);
                        } else {
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(may_at_store, ins.a + rk);
                        }
                    } else {
                        // Forbid self-cycle store `r[k] = r` or `r.f = r`
                        if ((ins.op == .set_index or ins.op == .set_field) and proof.hasBitSlice(cur_t, ins.a)) return false;
                        if (ins.op == .set_index and proof.hasBitSlice(cur_t, ins.b)) return false;
                        if (ins.op == .set_list and proof.hasBitSlice(cur_t, ins.c)) return false;
                        @memset(cur_t, 0);
                    }
                    continue;
                }
                switch (ins.op) {
                    .move => {
                        if (proof.hasBitSlice(cur_t, ins.b)) {
                            if (ins.a >= nreg) return false;
                            if (f.reg_captured[ins.a]) {
                                const ci_m = f.reg_cell_idx[ins.a] orelse return false;
                                if (ci_m >= cell_esc.len or cell_esc[ci_m] or cell_offs[ci_m] == null) return false;
                                used_cap_cells[ci_m] = true;
                                cap_live_pcs[pc] = true;
                            }
                            proof.setBitSlice(cur_t, ins.a);
                        } else {
                            proof.clearBitSlice(cur_t, ins.a);
                        }
                    },
                    .set_field => {
                        if (proof.hasBitSlice(cur_t, ins.c)) return false;
                    },
                    .set_index => {
                        if (proof.hasBitSlice(cur_t, ins.b) or proof.hasBitSlice(cur_t, ins.c)) return false;
                    },
                    .set_list => {
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_t, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur_t, ins.a + k)) return false;
                            }
                        }
                    },
                    .get_field, .get_index => {
                        if (ins.op == .get_index and proof.hasBitSlice(cur_t, ins.c)) return false;
                        if (proof.hasBitSlice(cur_t, ins.b) and (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0) return false;
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .get_index2 => {
                        if (proof.hasBitSlice(cur_t, ins.b) or proof.hasBitSlice(cur_t, ins.c)) return false;
                        if (ins.aux >= 0 and proof.hasBitSlice(cur_t, @intCast(ins.aux))) return false;
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .len, .not, .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .closure => {
                        const child_f = &prog.funcs[f.child_func_ids[ins.b]];
                        for (child_f.upvals) |uv| {
                            if (uv.in_stack and proof.hasBitSlice(cur_t, uv.index)) return false;
                        }
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                        if (proof.hasBitSlice(cur_t, ins.b) or proof.hasBitSlice(cur_t, ins.c)) return false;
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .set_global => {
                        if (proof.hasBitSlice(cur_t, ins.a)) return false;
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                        if (proof.hasBitSlice(cur_t, ins.b)) return false;
                        proof.clearBitSlice(cur_t, ins.a);
                    },
                    .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues => {},
                    .jlt, .jle, .jgt, .jge => {
                        if (proof.hasBitSlice(cur_t, ins.b) or proof.hasBitSlice(cur_t, ins.c)) return false;
                    },
                    .jlt_k, .jle_k, .jgt_k, .jge_k => {
                        if (proof.hasBitSlice(cur_t, ins.b)) return false;
                    },
                    .for_prep, .for_loop => {
                        if (proof.hasBitSlice(cur_t, ins.a) or proof.hasBitSlice(cur_t, ins.a + 1) or proof.hasBitSlice(cur_t, ins.a + 2)) return false;
                        proof.clearBitSlice(cur_t, ins.a + 3);
                        if (ins.op == .for_prep) proof.clearBitSlice(cur_t, ins.a);
                    },
                    .call => {
                        if (proof.hasBitSlice(cur_t, ins.a)) return false;
                        var passed_t = false;
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a + 1;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_t, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur_t, ins.a + 1 + k)) passed_t = true;
                            }
                        }
                        if (passed_t) {
                            const cf_v = fp.readReg(f, pc, vstate, ins.a);
                            if (cf_v.singleBuiltin()) |bi_v| {
                                if (bi_v != .b_print and bi_v != .b_type) return false;
                            } else if ((cf_v.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf_v.funcs_overflow and cf_v.funcs != 0) {
                                var k2: u16 = 0;
                                while (k2 < ins.b and ins.a + 1 + k2 < nreg) : (k2 += 1) {
                                    if (!proof.hasBitSlice(cur_t, ins.a + 1 + k2)) continue;
                                    var fm2 = cf_v.funcs;
                                    while (fm2 != 0) {
                                        const cfid2: usize = @ctz(fm2);
                                        fm2 &= fm2 - 1;
                                        if (cfid2 >= prog.funcs.len) return false;
                                        if (k2 < pr.funcs[cfid2].param_escapes.len and pr.funcs[cfid2].param_escapes[k2]) return false;
                                    }
                                }
                            } else {
                                return false;
                            }
                        }
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) proof.clearBitSlice(cur_t, r);
                        } else {
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur_t, ins.a + rk);
                        }
                    },
                    .set_upval => {
                        if (proof.hasBitSlice(cur_t, ins.a)) return false;
                    },
                    .ret => {
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur_t, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur_t, ins.a + k)) return false;
                            }
                        }
                    },
                    .halt => {},
                    else => return false,
                }
            }
            for (b.succs) |sb| {
                for (0..words) |w| {
                    const edge_w = cur_t[w] & fp.live_in[sb * words + w];
                    const next = in_t[sb * words + w] | edge_w;
                    if (next != in_t[sb * words + w]) {
                        in_t[sb * words + w] = next;
                        changed = true;
                    }
                }
            }
        }
    }
    if (changed) return false;

    // 1. Single-instance-live at every `prod_pc`: no older unstored instance may survive across `prod_pc`.
    const live_tmp = try mem.alloc(u64, words);
    for (f.proto.code, 0..) |_, pc_u| {
        if (!is_prod_pc[pc_u]) continue;
        const pbid = f.pc_to_block[pc_u];
        computeLiveAfterPc(f, fp, pbid, @intCast(pc_u), live_tmp);
        proof.clearBitSlice(live_tmp, prod_dsts[pc_u]);
        const pbase = pc_u * words;
        for (0..words) |w| {
            if ((may_at_prod[pbase + w] & live_tmp[w]) != 0) return false;
        }
    }

    // 2. If a temporary fresh-child register reused a captured local's register slot before `store_pc`,
    //    verify NO pre-existing closure capturing that stack cell is live while the unstored child sits in it.
    var any_used_cap = false;
    for (used_cap_cells) |uc| if (uc) {
        any_used_cap = true;
        break;
    };
    if (any_used_cap) {
        cap_live_pcs[store_pc] = true;
        const cl_in = try mem.alloc(u64, nblk * words);
        const cl_cur = try mem.alloc(u64, words);
        for (f.proto.code, 0..) |cins, cpc_u| {
            if (cins.op != .closure) continue;
            const child_fid = f.child_func_ids[cins.b];
            const child_f = &prog.funcs[child_fid];
            var captures_uc = false;
            for (child_f.upvals) |uv| {
                if (uv.in_stack and uv.parent_cell_idx < used_cap_cells.len and used_cap_cells[uv.parent_cell_idx]) {
                    captures_uc = true;
                    if (cpc_u >= cl_offs.len or cl_offs[cpc_u] == null) return false;
                }
            }
            if (!captures_uc) continue;
            @memset(cl_in, 0);
            var cl_chg = true;
            while (cl_chg) {
                cl_chg = false;
                for (f.blocks, 0..) |blk, bi| {
                    @memcpy(cl_cur, cl_in[bi * words .. (bi + 1) * words]);
                    var pc: u32 = blk.start_pc;
                    while (pc < blk.end_pc) : (pc += 1) {
                        if (cap_live_pcs[pc]) {
                            computeLiveAfterPc(f, fp, @intCast(bi), pc, live_tmp);
                            for (0..words) |w| {
                                if ((cl_cur[w] & live_tmp[w]) != 0) return false;
                            }
                        }
                        if (pc == cpc_u) {
                            proof.setBitSlice(cl_cur, cins.a);
                            continue;
                        }
                        const sub = f.proto.code[pc];
                        switch (sub.op) {
                            .move => {
                                if (proof.hasBitSlice(cl_cur, sub.b)) proof.setBitSlice(cl_cur, sub.a) else proof.clearBitSlice(cl_cur, sub.a);
                            },
                            .call => {
                                if (sub.c == bc.all_results) {
                                    var r: u16 = sub.a;
                                    while (r < nreg) : (r += 1) proof.clearBitSlice(cl_cur, r);
                                } else {
                                    var rk: u16 = 0;
                                    while (rk < sub.c and sub.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cl_cur, sub.a + rk);
                                }
                            },
                            .for_prep, .for_loop => {
                                proof.clearBitSlice(cl_cur, sub.a + 3);
                                if (sub.op == .for_prep) proof.clearBitSlice(cl_cur, sub.a);
                            },
                            else => if (cfg.writtenReg(sub)) |wr| proof.clearBitSlice(cl_cur, wr),
                        }
                    }
                    for (blk.succs) |sb| {
                        for (0..words) |w| {
                            const edge_w = cl_cur[w] & fp.live_in[sb * words + w];
                            const next = cl_in[sb * words + w] | edge_w;
                            if (next != cl_in[sb * words + w]) {
                                cl_in[sb * words + w] = next;
                                cl_chg = true;
                            }
                        }
                    }
                }
            }
        }
    }

    // 3. Seed Pass 2 borrow tracker with any aliases live immediately after `store_pc`.
    computeLiveAfterPc(f, fp, store_bid, store_pc, live_tmp);
    for (0..words) |w| may_at_store[w] &= live_tmp[w];
    try recordPostSeed(mem, &func_post_seeds[f.id][store_pc], may_at_store);

    // 4. If this store consumed a helper parameter `pi`, verify EVERY call site to `f` across
    //    all reachable functions passes a fresh single-store child in argument `pi`!
    if (param_origin) |pi| {
        if (f.id >= 64) return false;
        const fbit: u64 = @as(u64, 1) << @intCast(f.id);
        var saw_call_site = false;
        for (prog.funcs, 0..) |cf_fn, cf_fid| {
            const cfp = &pr.funcs[cf_fid];
            if (!cfp.reachable or cf_fn.num_regs == 0 or cfp.live_words == 0) continue;
            const cstate = try mem.alloc(proof.Fact, cf_fn.num_regs);
            for (cf_fn.blocks, 0..) |cb, cbi| {
                @memcpy(cstate, cfp.block_in[cbi * cf_fn.num_regs .. (cbi + 1) * cf_fn.num_regs]);
                var cpc: u32 = cb.start_pc;
                while (cpc < cb.end_pc) : (cpc += 1) {
                    const cins = cf_fn.proto.code[cpc];
                    defer stepFstate(cstate, cins, cfp.pc_result[cpc]);
                    if (cins.op != .call) continue;
                    const cal = cfp.readReg(&cf_fn, cpc, cstate, cins.a);
                    if (cal.singleBuiltin() != null) continue;
                    if (cal.funcs_overflow or (cal.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0) return false;
                    if ((cal.funcs & fbit) == 0) continue;
                    saw_call_site = true;
                    if (cins.b == bc.all_results) {
                        // Admit `put(pool, k, make(i))` where `cpc - 1` is a fresh-factory `all_results` call
                        // landing directly in argument slot `pi`.
                        if (cpc <= cb.start_pc) return false;
                        const prev = cf_fn.proto.code[cpc - 1];
                        if (prev.op != .call or prev.c != bc.all_results or prev.a <= cins.a) return false;
                        const prefix: usize = prev.a - cins.a - 1;
                        if (pi < prefix) return false;
                        const pstate = try mem.alloc(proof.Fact, cf_fn.num_regs);
                        @memcpy(pstate, cfp.block_in[cbi * cf_fn.num_regs .. (cbi + 1) * cf_fn.num_regs]);
                        var sp: u32 = cb.start_pc;
                        while (sp < cpc - 1) : (sp += 1) stepFstate(pstate, cf_fn.proto.code[sp], cfp.pc_result[sp]);
                        const pcal = cfp.readReg(&cf_fn, cpc - 1, pstate, prev.a);
                        if ((pcal.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0 or pcal.funcs_overflow or pcal.funcs == 0) return false;
                        var pfm = pcal.funcs;
                        while (pfm != 0) {
                            const pfid: usize = @ctz(pfm);
                            pfm &= pfm - 1;
                            if (pfid >= prog.funcs.len or pr.funcs[pfid].is_recursive) return false;
                            const pfmask = pr.funcs[pfid].fresh_table_factory_sites;
                            if (pfmask == 0) return false;
                            if (prefix + @as(usize, pr.funcs[pfid].fresh_table_factory_ret_slot) != pi) return false;
                            var sm_p = pfmask;
                            while (sm_p != 0) {
                                const psid: usize = @ctz(sm_p);
                                sm_p &= sm_p - 1;
                                if (psid >= site_layouts.len or site_layouts[psid].stack_off != null) return false;
                                if (pr.sites[psid].has_cycle or (pr.sites[psid].reach_sites & parent_site_mask) != 0) return false;
                            }
                        }
                        const live_after_call = try mem.alloc(u64, cfp.live_words);
                        computeLiveAfterPc(&cf_fn, cfp, @intCast(cbi), cpc, live_after_call);
                        if (proof.hasBitSlice(live_after_call, prev.a)) return false;
                    } else {
                        if (pi >= cins.b) continue; // nil passed -> non-table, safe!
                        const arg_reg: u16 = cins.a + 1 + pi;
                        if (arg_reg >= cf_fn.num_regs) return false;
                        const avf = cfp.readReg(&cf_fn, cpc, cstate, arg_reg);
                        if ((avf.tags & proof.TAG_TABLE) == 0) continue;
                        if (!try verifyFreshChildStore(mem, prog, pr, site_layouts, &cf_fn, cfp, cpc, arg_reg, avf, parent_site_mask, func_cl_offs, func_cell_offs, func_cell_esc, func_post_seeds, depth + 1)) {
                            return false;
                        }
                    }
                }
            }
        }
        if (!saw_call_site) return false;
    }

    return true;
}

/// Closed-allowlist verifier for a loop-local fresh-factory call `call_pc` (`local r = mk(i)`):
/// returns true iff the returned table never escapes `f` (closed allowlist on uses) and at most
/// one instance from `call_pc` is live across re-execution of `call_pc` (so a single stack drop
/// slot `[rbp + doff]` recycles every prior instance in O(1) on next call and on function exit!).
const DropSlotRes = struct {
    carry_reg: ?u16 = null,
};

const FactoryScratch = struct {
    may_in: []u64,
    cur: []u64,
    may_at_call: []u64,
    fstate: []proof.Fact,
    in_queue: []bool,
    touched: []bool,
    touched_list: std.ArrayList(u32),
    worklist: std.ArrayList(u32),
    live_at_call: []u64,
    live_tmp: []u64,

    fn init(mem: std.mem.Allocator, nblk: usize, words: usize, nreg: usize) !FactoryScratch {
        const may_in = try mem.alloc(u64, nblk * words);
        @memset(may_in, 0);
        const in_queue = try mem.alloc(bool, nblk);
        @memset(in_queue, false);
        const touched = try mem.alloc(bool, nblk);
        @memset(touched, false);
        return .{
            .may_in = may_in,
            .cur = try mem.alloc(u64, words),
            .may_at_call = try mem.alloc(u64, words),
            .fstate = try mem.alloc(proof.Fact, nreg),
            .in_queue = in_queue,
            .touched = touched,
            .touched_list = .empty,
            .worklist = .empty,
            .live_at_call = try mem.alloc(u64, words),
            .live_tmp = try mem.alloc(u64, words),
        };
    }

    fn reset(self: *FactoryScratch, words: usize) void {
        for (self.touched_list.items) |bi| {
            @memset(self.may_in[bi * words .. (bi + 1) * words], 0);
            self.touched[bi] = false;
            self.in_queue[bi] = false;
        }
        self.touched_list.clearRetainingCapacity();
        self.worklist.clearRetainingCapacity();
    }
};

fn analyzeLoopLocalFactoryCall(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    f: *const cfg.FuncCfg,
    fp: *const proof.FuncProof,
    call_pc: u32,
    ret_slot: u8,
    any_owns_children: bool,
    all_own_children: bool,
    cl_offs: []const ?i32,
    cell_offs: []const ?i32,
    cell_esc: []const bool,
    sc: *FactoryScratch,
) !?DropSlotRes {
    const cins = f.proto.code[call_pc];
    const nreg = f.num_regs;
    const nblk = f.blocks.len;
    const words = fp.live_words;
    if (cins.op == .call and ret_slot >= cins.c) {
        // Caller discards the returned factory table slot: immediate post-call drop, zero live aliases!
        return .{ .carry_reg = null };
    }
    const res_reg: u16 = cins.a + @as(u16, ret_slot);
    if (res_reg >= nreg) return null;
    var cap_reg_opt: ?u16 = if (f.reg_captured[res_reg]) res_reg else null;
    if (cap_reg_opt) |cr| {
        const ci0 = f.reg_cell_idx[cr] orelse return null;
        if (ci0 >= cell_esc.len or cell_esc[ci0] or cell_offs[ci0] == null) return null;
    }

    defer sc.reset(words);
    const may_in = sc.may_in;
    const cur = sc.cur;
    const may_at_call = sc.may_at_call;
    @memset(may_at_call, 0);
    const fstate = sc.fstate;
    var saw_nested_borrow = false;
    var saw_mut_cur = false;

    const call_blk = f.pc_to_block[call_pc];
    sc.touched[call_blk] = true;
    sc.in_queue[call_blk] = true;
    try sc.touched_list.append(mem, call_blk);
    try sc.worklist.append(mem, call_blk);

    while (sc.worklist.pop()) |bi_u32| {
        const bi: usize = bi_u32;
        sc.in_queue[bi] = false;
        const blk = f.blocks[bi];
        @memcpy(cur, may_in[bi * words .. (bi + 1) * words]);
        @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
        var pc: u32 = blk.start_pc;
        while (pc < blk.end_pc) : (pc += 1) {
            const ins = f.proto.code[pc];
            defer stepFstate(fstate, ins, fp.pc_result[pc]);
            if (pc == call_pc) {
                if (ins.op == .call) {
                    // Never call a table as callee; passing a live previous instance as an argument
                    // to its own factory (`cur = next_state(cur, r)`) IS safe because drop happens
                    // AFTER the call returns, provided every target has `!param_escapes[k]`.
                    if (proof.hasBitSlice(cur, ins.a)) return null;
                    if (ins.b == bc.all_results) {
                        var r: u16 = ins.a + 1;
                        while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return null;
                    } else {
                        const cf_self = fp.readReg(f, pc, fstate, ins.a);
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                            if (!proof.hasBitSlice(cur, ins.a + 1 + k)) continue;
                            if ((cf_self.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) != 0 or cf_self.funcs_overflow or cf_self.funcs == 0) return null;
                            var fm_s = cf_self.funcs;
                            while (fm_s != 0) {
                                const cfid_s: usize = @ctz(fm_s);
                                fm_s &= fm_s - 1;
                                if (cfid_s >= prog.funcs.len) return null;
                                if (k < pr.funcs[cfid_s].param_escapes.len and pr.funcs[cfid_s].param_escapes[k]) return null;
                            }
                        }
                    }
                    for (0..words) |w| may_at_call[w] |= cur[w];
                    var rk: u16 = 0;
                    while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur, ins.a + rk);
                    proof.setBitSlice(cur, res_reg);
                } else {
                    // `.new_table` producer
                    for (0..words) |w| may_at_call[w] |= cur[w];
                    proof.setBitSlice(cur, res_reg);
                }
                continue;
            }
            switch (ins.op) {
                .move => {
                    if (proof.hasBitSlice(cur, ins.b)) {
                        if (ins.a >= nreg) return null;
                        if (f.reg_captured[ins.a]) {
                            if (cap_reg_opt) |cr| {
                                if (ins.a != cr) return null;
                            } else {
                                const ci_m = f.reg_cell_idx[ins.a] orelse return null;
                                if (ci_m >= cell_esc.len or cell_esc[ci_m] or cell_offs[ci_m] == null) return null;
                                cap_reg_opt = ins.a;
                            }
                        }
                        proof.setBitSlice(cur, ins.a);
                    } else {
                        proof.clearBitSlice(cur, ins.a);
                    }
                },
                .get_field, .get_index => {
                    if (ins.op == .get_index and proof.hasBitSlice(cur, ins.c)) return null;
                    if (proof.hasBitSlice(cur, ins.b) and any_owns_children and (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0) {
                        if (!all_own_children or ins.a >= nreg or f.reg_captured[ins.a]) return null;
                        proof.setBitSlice(cur, ins.a);
                        saw_nested_borrow = true;
                        if (saw_mut_cur) return null;
                    } else {
                        proof.clearBitSlice(cur, ins.a);
                    }
                },
                .get_index2 => {
                    if (proof.hasBitSlice(cur, ins.c)) return null;
                    if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return null;
                    if (proof.hasBitSlice(cur, ins.b) and any_owns_children and (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0) {
                        if (!all_own_children or ins.a >= nreg or f.reg_captured[ins.a]) return null;
                        proof.setBitSlice(cur, ins.a);
                        saw_nested_borrow = true;
                        if (saw_mut_cur) return null;
                    } else {
                        proof.clearBitSlice(cur, ins.a);
                    }
                },
                .set_field => {
                    if (proof.hasBitSlice(cur, ins.c)) return null;
                    if (proof.hasBitSlice(cur, ins.a)) {
                        saw_mut_cur = true;
                        if (saw_nested_borrow) return null;
                        if (ins.c >= nreg) return null;
                        if (any_owns_children and (fp.readReg(f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0) return null;
                    }
                },
                .set_index => {
                    if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return null;
                    if (proof.hasBitSlice(cur, ins.a)) {
                        saw_mut_cur = true;
                        if (saw_nested_borrow) return null;
                        if (ins.c >= nreg) return null;
                        if (any_owns_children and (fp.readReg(f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0) return null;
                    }
                },
                .len, .not, .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                    proof.clearBitSlice(cur, ins.a);
                },
                .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
                    proof.clearBitSlice(cur, ins.a);
                },
                .closure => {
                    const cfid = f.child_func_ids[ins.b];
                    for (prog.funcs[cfid].upvals) |uv| {
                        if (uv.in_stack and (cap_reg_opt == null or uv.index != cap_reg_opt.?) and proof.hasBitSlice(cur, uv.index)) return null;
                    }
                    proof.clearBitSlice(cur, ins.a);
                },
                .set_global => {
                    if (proof.hasBitSlice(cur, ins.a)) return null;
                },
                .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                    proof.clearBitSlice(cur, ins.a);
                },
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                    proof.clearBitSlice(cur, ins.a);
                },
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues => {},
                .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => {},
                .for_prep, .for_loop => {
                    if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.a + 1) or proof.hasBitSlice(cur, ins.a + 2)) return null;
                    proof.clearBitSlice(cur, ins.a + 3);
                    if (ins.op == .for_prep) proof.clearBitSlice(cur, ins.a);
                },
                .call => {
                    if (proof.hasBitSlice(cur, ins.a)) return null;
                    var passed = false;
                    if (ins.b == bc.all_results) {
                        var r: u16 = ins.a + 1;
                        while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) {
                            passed = true;
                        };
                    } else {
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                            if (proof.hasBitSlice(cur, ins.a + 1 + k)) passed = true;
                        }
                    }
                    if (passed) {
                        const cf = fp.readReg(f, pc, fstate, ins.a);
                        if (cf.singleBuiltin()) |bi_opt| {
                            switch (bi_opt) {
                                .b_print, .b_type => {},
                                else => return null,
                            }
                        } else if (ins.b != bc.all_results and (cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                            var k2: u16 = 0;
                            while (k2 < ins.b and ins.a + 1 + k2 < nreg) : (k2 += 1) {
                                if (!proof.hasBitSlice(cur, ins.a + 1 + k2)) continue;
                                var fm2 = cf.funcs;
                                while (fm2 != 0) {
                                    const cfid2: usize = @ctz(fm2);
                                    fm2 &= fm2 - 1;
                                    if (cfid2 >= prog.funcs.len) return null;
                                    if (k2 < pr.funcs[cfid2].param_escapes.len and pr.funcs[cfid2].param_escapes[k2]) return null;
                                }
                            }
                        } else {
                            return null;
                        }
                    }
                    if (ins.c == bc.all_results) {
                        var r: u16 = ins.a;
                        while (r < nreg) : (r += 1) proof.clearBitSlice(cur, r);
                    } else {
                        var rk: u16 = 0;
                        while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur, ins.a + rk);
                    }
                },
                .set_list => {
                    if (proof.hasBitSlice(cur, ins.c)) {
                        saw_mut_cur = true;
                        if (saw_nested_borrow) return null;
                        if (ins.b == bc.all_results) return null;
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                            if (proof.hasBitSlice(cur, ins.a + k)) return null;
                            if (any_owns_children and (fp.readReg(f, pc, fstate, ins.a + k).tags & proof.TAG_TABLE) != 0) return null;
                        }
                    } else {
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return null;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + k)) return null;
                            }
                        }
                    }
                },
                .set_index2 => {
                    if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return null;
                    if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return null;
                    if (proof.hasBitSlice(cur, ins.a)) {
                        saw_mut_cur = true;
                        if (saw_nested_borrow) return null;
                        if (ins.aux < 0 or @as(usize, @intCast(ins.aux)) >= nreg) return null;
                        if ((fp.readReg(f, pc, fstate, @intCast(ins.aux)).tags & proof.TAG_TABLE) != 0) return null;
                    }
                },
                .set_upval => {
                    if (proof.hasBitSlice(cur, ins.a)) return null;
                },
                .ret => {
                    if (ins.b == bc.all_results) {
                        var r: u16 = ins.a;
                        while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return null;
                    } else {
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                            if (proof.hasBitSlice(cur, ins.a + k)) return null;
                        }
                    }
                },
                .halt => {},
                else => return null,
            }
        }
        for (blk.succs) |s| {
            var succ_changed = false;
            for (0..words) |w| {
                const edge_w = cur[w] & fp.live_in[s * words + w];
                const next = may_in[s * words + w] | edge_w;
                if (next != may_in[s * words + w]) {
                    may_in[s * words + w] = next;
                    succ_changed = true;
                }
            }
            if (succ_changed) {
                if (!sc.touched[s]) {
                    sc.touched[s] = true;
                    try sc.touched_list.append(mem, s);
                }
                if (!sc.in_queue[s]) {
                    sc.in_queue[s] = true;
                    try sc.worklist.append(mem, s);
                }
            }
        }
    }

    const bid = call_blk;
    const live_at_call = sc.live_at_call;
    computeLiveAfterPc(f, fp, bid, call_pc, live_at_call);
    const live_tmp = sc.live_tmp;
    @memcpy(live_tmp, live_at_call);
    proof.clearBitSlice(live_tmp, res_reg);
    var carry: ?u16 = null;
    for (0..words) |w| {
        var overlap = may_at_call[w] & live_tmp[w];
        while (overlap != 0) {
            const bit_i: u32 = @ctz(overlap);
            overlap &= overlap - 1;
            const reg_u: u16 = @intCast(w * 64 + bit_i);
            if (saw_nested_borrow or cap_reg_opt != null or reg_u >= nreg or f.reg_captured[reg_u]) return null;
            if (carry != null) return null;
            carry = reg_u;
        }
    }
    if (cap_reg_opt) |cap_reg| {
        if (carry != null) return null;
        const ci = f.reg_cell_idx[cap_reg] orelse return null;
        if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return null;
        const cl_in = try mem.alloc(u64, nblk * words);
        const cl_cur = try mem.alloc(u64, words);
        for (f.proto.code, 0..) |c2ins, cpc_u| {
            if (c2ins.op != .closure) continue;
            const child_fid = f.child_func_ids[c2ins.b];
            const child_f = &prog.funcs[child_fid];
            var captures_ci = false;
            for (child_f.upvals, 0..) |uv, ui| {
                if (uv.in_stack and uv.parent_cell_idx == ci) {
                    captures_ci = true;
                    if (cpc_u >= cl_offs.len or cl_offs[cpc_u] == null) return null;
                    if (ui >= pr.funcs[child_fid].upval_escapes.len or pr.funcs[child_fid].upval_escapes[ui]) return null;
                    for (child_f.proto.code) |ch_ins| {
                        if (ch_ins.op == .set_upval and ch_ins.b == ui) return null;
                    }
                }
            }
            if (!captures_ci) continue;
            @memset(cl_in, 0);
            var cl_chg = true;
            while (cl_chg) {
                cl_chg = false;
                for (f.blocks, 0..) |blk, bi| {
                    @memcpy(cl_cur, cl_in[bi * words .. (bi + 1) * words]);
                    var pc: u32 = blk.start_pc;
                    while (pc < blk.end_pc) : (pc += 1) {
                        if (pc == call_pc) {
                            for (0..words) |w| {
                                if ((cl_cur[w] & live_at_call[w]) != 0) return null;
                            }
                        }
                        if (pc == cpc_u) {
                            proof.setBitSlice(cl_cur, c2ins.a);
                            continue;
                        }
                        const sub = f.proto.code[pc];
                        switch (sub.op) {
                            .move => {
                                if (proof.hasBitSlice(cl_cur, sub.b)) proof.setBitSlice(cl_cur, sub.a) else proof.clearBitSlice(cl_cur, sub.a);
                            },
                            .call => {
                                if (sub.c == bc.all_results) {
                                    var r: u16 = sub.a;
                                    while (r < nreg) : (r += 1) proof.clearBitSlice(cl_cur, r);
                                } else {
                                    var rk: u16 = 0;
                                    while (rk < sub.c and sub.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cl_cur, sub.a + rk);
                                }
                            },
                            .for_prep, .for_loop => {
                                proof.clearBitSlice(cl_cur, sub.a + 3);
                                if (sub.op == .for_prep) proof.clearBitSlice(cl_cur, sub.a);
                            },
                            else => if (cfg.writtenReg(sub)) |wr| proof.clearBitSlice(cl_cur, wr),
                        }
                    }
                    for (blk.succs) |sb| {
                        for (0..words) |w| {
                            const edge_w = cl_cur[w] & fp.live_in[sb * words + w];
                            const next = cl_in[sb * words + w] | edge_w;
                            if (next != cl_in[sb * words + w]) {
                                cl_in[sb * words + w] = next;
                                cl_chg = true;
                            }
                        }
                    }
                }
            }
        }
    }
    return .{ .carry_reg = carry };
}

/// Marks every site whose allocations are 100% deterministically reclaimed via `owns_children`
/// parents or loop-local factory drop slots (`owned_by_parent = true`).
fn markOwnedByParent(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    site_layouts: []SiteLayout,
    func_drop_offs: []const []?i32,
) !void {
    var any_parent_overflow = false;
    for (pr.sites) |psp| {
        if (psp.stored_into_overflow) any_parent_overflow = true;
    }

    for (site_layouts, 0..) |*sl, sid| {
        if (sl.stack_off != null or sid >= 64 or any_parent_overflow) continue;
        const sp = &pr.sites[sid];
        if (sp.has_cycle) continue;
        // Case A: Site stored exclusively into `owns_children` parents (including when the parent
        // itself is returned from a fresh factory, since `u_plan.zig` verifies `everyPathStoresIntoOwner`
        // on every `.new_table` of `sid` and every call to the parent factory!).
        const sbit: u64 = @as(u64, 1) << @intCast(sid);
        var has_parent = false;
        var all_owned = true;
        for (pr.sites, 0..) |psp, psid| {
            if ((psp.stored_into_sites & sbit) != 0) {
                has_parent = true;
                if (psid >= site_layouts.len or !site_layouts[psid].owns_children) {
                    all_owned = false;
                    break;
                }
            }
        }
        if (has_parent and all_owned) {
            sl.owned_by_parent = true;
            continue;
        }
    }

    // Case B: Factory-returned sites (`pr.funcs[cfid].fresh_table_factory_sites`):
    // owned_by_parent iff EVERY call site invoking `cfid` is reclaimed (either `drop_slot_offs != null`
    // or stored solely into `owns_children` parents) AND `cfid` never escapes to unknown calls.
    for (prog.funcs, 0..) |_, cfid| {
        var fmask = pr.funcs[cfid].fresh_table_factory_sites;
        while (fmask != 0) {
            const csid: usize = @ctz(fmask);
            fmask &= fmask - 1;
            if (csid >= site_layouts.len or csid >= 64 or any_parent_overflow or site_layouts[csid].stack_off != null) continue;
            const sp = &pr.sites[csid];
            if (sp.has_cycle) continue;
            const sbit: u64 = @as(u64, 1) << @intCast(csid);
            var has_parent = false;
            var all_parents_own = true;
            for (pr.sites, 0..) |psp, psid| {
                if ((psp.stored_into_sites & sbit) != 0) {
                    has_parent = true;
                    if (psid >= site_layouts.len or !site_layouts[psid].owns_children) {
                        all_parents_own = false;
                        break;
                    }
                }
            }
            if (!all_parents_own) continue;

            const cbit: u64 = if (cfid < 64) (@as(u64, 1) << @intCast(cfid)) else 0;
            var all_calls_reclaimed = true;
            var saw_call = false;
            for (prog.funcs, 0..) |f, fid| {
                const fp = &pr.funcs[fid];
                if (!fp.reachable or f.num_regs == 0) continue;
                const fstate = try mem.alloc(proof.Fact, f.num_regs);
                for (f.blocks, 0..) |b, bi| {
                    @memcpy(fstate, fp.block_in[bi * f.num_regs .. (bi + 1) * f.num_regs]);
                    var pc: u32 = b.start_pc;
                    while (pc < b.end_pc) : (pc += 1) {
                        const ins = f.proto.code[pc];
                        defer stepFstate(fstate, ins, fp.pc_result[pc]);
                        if (ins.op != .call) continue;
                        const cf = fp.readReg(&f, pc, fstate, ins.a);
                        const may_call = (cfid >= 64) or cf.funcs_overflow or ((cf.funcs & cbit) != 0);
                        if (!may_call) continue;
                        saw_call = true;
                        if (func_drop_offs[fid][pc] != null) continue;
                        if (cf.singleFunc() != @as(u32, @intCast(cfid)) or !has_parent) {
                            all_calls_reclaimed = false;
                            break;
                        }
                    }
                    if (!all_calls_reclaimed) break;
                }
                if (!all_calls_reclaimed) break;
            }
            if (saw_call and all_calls_reclaimed) {
                site_layouts[csid].owned_by_parent = true;
            }
        }
    }
}

/// Closed-allowlist, dynamic-width stack-placement analyzer for `.closure` allocations (G1/H2.3).
fn analyzeStackClosure(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    f: *const cfg.FuncCfg,
    fp: *const proof.FuncProof,
    child_f: *const cfg.FuncCfg,
    cpc: u32,
    cell_esc: []bool,
) !bool {
    const cins = f.proto.code[cpc];
    const nreg = f.num_regs;
    const nblk = f.blocks.len;
    const words = fp.live_words;
    if (cins.a >= nreg or f.reg_captured[cins.a]) return false;

    const may_in = try mem.alloc(u64, nblk * words);
    @memset(may_in, 0);
    const cur = try mem.alloc(u64, words);
    const may_at_cpc = try mem.alloc(u64, words);
    @memset(may_at_cpc, 0);
    const fstate = try mem.alloc(proof.Fact, nreg);

    var changed = true;
    while (changed) {
        changed = false;
        for (f.blocks, 0..) |blk, bi| {
            @memcpy(cur, may_in[bi * words .. (bi + 1) * words]);
            @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
            var pc: u32 = blk.start_pc;
            while (pc < blk.end_pc) : (pc += 1) {
                const ins = f.proto.code[pc];
                defer stepFstate(fstate, ins, fp.pc_result[pc]);
                if (pc == cpc) {
                    for (0..words) |w| may_at_cpc[w] |= cur[w];
                    proof.setBitSlice(cur, cins.a);
                    continue;
                }
                // Strict CLOSED ALLOWLIST for every opcode touching a stack-allocated closure reg!
                switch (ins.op) {
                    .move => {
                        if (proof.hasBitSlice(cur, ins.b)) {
                            if (ins.a >= nreg or f.reg_captured[ins.a]) return false;
                            proof.setBitSlice(cur, ins.a);
                        } else {
                            proof.clearBitSlice(cur, ins.a);
                        }
                    },
                    .call => {
                        // Allowed as callee (`ins.a`) OR as call arg `k` when EVERY callee proves `!param_escapes[k]`!
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a + 1;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return false;
                        } else {
                            const cf = fp.readReg(f, pc, fstate, ins.a);
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                                if (!proof.hasBitSlice(cur, ins.a + 1 + k)) continue;
                                if (cf.singleBuiltin()) |bi_opt| {
                                    switch (bi_opt) {
                                        .b_print, .b_type => {},
                                        else => return false,
                                    }
                                } else if ((cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                    var fm = cf.funcs;
                                    while (fm != 0) {
                                        const cfid: usize = @ctz(fm);
                                        fm &= fm - 1;
                                        if (cfid >= prog.funcs.len) return false;
                                        if (k < pr.funcs[cfid].param_escapes.len and pr.funcs[cfid].param_escapes[k]) return false;
                                    }
                                } else {
                                    return false;
                                }
                            }
                        }
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) proof.clearBitSlice(cur, r);
                        } else {
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur, ins.a + rk);
                        }
                    },
                    .not, .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table, .closure => {
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .get_field, .get_index, .len => {
                        if (proof.hasBitSlice(cur, ins.b)) return false;
                        if (ins.op == .get_index and proof.hasBitSlice(cur, ins.c)) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .get_index2 => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .set_global => {
                        if (proof.hasBitSlice(cur, ins.a)) return false;
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                        if (proof.hasBitSlice(cur, ins.b)) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues => {},
                    .jlt, .jle, .jgt, .jge => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                    },
                    .jlt_k, .jle_k, .jgt_k, .jge_k => {
                        if (proof.hasBitSlice(cur, ins.b)) return false;
                    },
                    .for_prep, .for_loop => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.a + 1) or proof.hasBitSlice(cur, ins.a + 2)) return false;
                        proof.clearBitSlice(cur, ins.a + 3);
                        if (ins.op == .for_prep) proof.clearBitSlice(cur, ins.a);
                    },
                    .set_field => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.c)) return false;
                    },
                    .set_index => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                    },
                    .set_index2 => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return false;
                    },
                    .set_list => {
                        if (proof.hasBitSlice(cur, ins.c)) return false;
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + k)) return false;
                            }
                        }
                    },
                    .set_upval => {
                        if (proof.hasBitSlice(cur, ins.a)) return false;
                    },
                    .ret => {
                        if (f.id != 0) {
                            if (ins.b == bc.all_results) {
                                var r: u16 = ins.a;
                                while (r < nreg) : (r += 1) {
                                    if (proof.hasBitSlice(cur, r)) return false;
                                }
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                    if (proof.hasBitSlice(cur, ins.a + k)) return false;
                                }
                            }
                        }
                    },
                    .halt => {},
                    else => return false,
                }
            }
            for (blk.succs) |s| {
                for (0..words) |w| {
                    const edge_w = cur[w] & fp.live_in[s * words + w];
                    const next = may_in[s * words + w] | edge_w;
                    if (next != may_in[s * words + w]) {
                        may_in[s * words + w] = next;
                        changed = true;
                    }
                }
            }
        }
    }
    if (changed) return false;

    // Single-instance-live check at `cpc`
    const bid = f.pc_to_block[cpc];
    const live_tmp = try mem.alloc(u64, words);
    computeLiveAfterPc(f, fp, bid, cpc, live_tmp);
    proof.clearBitSlice(live_tmp, cins.a);
    for (0..words) |w| {
        if ((live_tmp[w] & may_at_cpc[w]) != 0) return false;
    }

    // Sibling-scope / `.close_upvalues` soundness check
    if (f.has_close_upvalues and child_f.upvals.len > 0) {
        for (f.blocks, 0..) |b, bi| {
            @memcpy(cur, may_in[bi * words .. (bi + 1) * words]);
            var pc: u32 = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                if (pc == cpc) {
                    proof.setBitSlice(cur, cins.a);
                    continue;
                }
                const ins = f.proto.code[pc];
                if (ins.op == .close_upvalues) {
                    computeLiveAfterPc(f, fp, @intCast(bi), pc, live_tmp);
                    var alive_across = false;
                    for (0..words) |w| {
                        if ((cur[w] & live_tmp[w]) != 0) {
                            alive_across = true;
                            break;
                        }
                    }
                    if (alive_across) {
                        for (child_f.upvals) |uv| {
                            if (uv.in_stack and uv.index >= ins.a and uv.parent_cell_idx < cell_esc.len) {
                                cell_esc[uv.parent_cell_idx] = true;
                            }
                        }
                    }
                    continue;
                }
                switch (ins.op) {
                    .move => {
                        if (proof.hasBitSlice(cur, ins.b)) {
                            proof.setBitSlice(cur, ins.a);
                        } else {
                            proof.clearBitSlice(cur, ins.a);
                        }
                    },
                    .call => {
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) proof.clearBitSlice(cur, r);
                        } else {
                            var k: u16 = 0;
                            while (k < ins.c and ins.a + k < nreg) : (k += 1) proof.clearBitSlice(cur, ins.a + k);
                        }
                    },
                    .for_prep, .for_loop => {
                        proof.clearBitSlice(cur, ins.a + 3);
                        if (ins.op == .for_prep) proof.clearBitSlice(cur, ins.a);
                    },
                    else => {
                        if (cfg.writtenReg(ins)) |wr| proof.clearBitSlice(cur, wr);
                    },
                }
            }
        }
    }
    return true;
}

/// Closed-allowlist analyzer for a `.new_table` site at `site_pc` whose destination register is captured
/// ONLY into a non-escaping stack capture cell (`!cell_esc[ci]`, `cell_offs[ci] != null`) and read ONLY
/// by non-escaping stack closures (`!upval_escapes`) that are dead before `site_pc` re-executes.
fn analyzeStackCapturedTable(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    pr: *const proof.ProofResult,
    f: *const cfg.FuncCfg,
    fp: *const proof.FuncProof,
    site_pc: u32,
    cl_offs: []const ?i32,
    cell_offs: []const ?i32,
    cell_esc: []const bool,
) !bool {
    const sins = f.proto.code[site_pc];
    if (sins.op != .new_table) return false;
    const dest_reg = sins.a;
    const nreg = f.num_regs;
    const nblk = f.blocks.len;
    const words = fp.live_words;
    if (dest_reg >= nreg or words == 0) return false;

    // Track the single captured register/cell this site flows into (either directly at `dest_reg`
    // or via `move cap_reg, tmp_reg` such as `if c then r = {...} else r = {...} end`!).
    var cap_reg_opt: ?u16 = if (f.reg_captured[dest_reg]) dest_reg else null;
    if (cap_reg_opt) |cr| {
        const ci0 = f.reg_cell_idx[cr] orelse return false;
        if (ci0 >= cell_esc.len or cell_esc[ci0] or cell_offs[ci0] == null) return false;
    }

    // 1. Closed-allowlist non-escape + single-instance-live check for `dest_reg` inside `f`.
    const live_at_site = try mem.alloc(u64, words);
    computeLiveAfterPc(f, fp, f.pc_to_block[site_pc], site_pc, live_at_site);
    const may_in = try mem.alloc(u64, nblk * words);
    @memset(may_in, 0);
    const cur = try mem.alloc(u64, words);
    const may_at_site = try mem.alloc(u64, words);
    @memset(may_at_site, 0);
    const fstate = try mem.alloc(proof.Fact, nreg);

    var changed = true;
    while (changed) {
        changed = false;
        for (f.blocks, 0..) |blk, bi| {
            @memcpy(cur, may_in[bi * words .. (bi + 1) * words]);
            @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
            var pc: u32 = blk.start_pc;
            while (pc < blk.end_pc) : (pc += 1) {
                const ins = f.proto.code[pc];
                defer stepFstate(fstate, ins, fp.pc_result[pc]);
                if (pc == site_pc) {
                    for (0..words) |w| may_at_site[w] |= cur[w];
                    proof.setBitSlice(cur, dest_reg);
                    continue;
                }
                switch (ins.op) {
                    .move => {
                        if (proof.hasBitSlice(cur, ins.b)) {
                            if (ins.a >= nreg) return false;
                            if (f.reg_captured[ins.a]) {
                                if (cap_reg_opt) |cr| {
                                    if (ins.a != cr) return false;
                                } else {
                                    const ci_m = f.reg_cell_idx[ins.a] orelse return false;
                                    if (ci_m >= cell_esc.len or cell_esc[ci_m] or cell_offs[ci_m] == null) return false;
                                    cap_reg_opt = ins.a;
                                }
                            }
                            proof.setBitSlice(cur, ins.a);
                        } else {
                            proof.clearBitSlice(cur, ins.a);
                        }
                    },
                    .get_field, .get_index => {
                        if (ins.op == .get_index and proof.hasBitSlice(cur, ins.c)) return false;
                        if (proof.hasBitSlice(cur, ins.b) and (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .get_index2 => {
                        if (proof.hasBitSlice(cur, ins.c)) return false;
                        if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return false;
                        if (proof.hasBitSlice(cur, ins.b) and (fp.pc_result[pc].tags & proof.TAG_TABLE) != 0) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .set_field => {
                        if (proof.hasBitSlice(cur, ins.c)) return false;
                        if (proof.hasBitSlice(cur, ins.a) and (ins.c >= nreg or (fp.readReg(f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0)) return false;
                    },
                    .set_index => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        if (proof.hasBitSlice(cur, ins.a) and (ins.c >= nreg or (fp.readReg(f, pc, fstate, ins.c).tags & proof.TAG_TABLE) != 0)) return false;
                    },
                    .set_list => {
                        if (proof.hasBitSlice(cur, ins.c)) {
                            if (ins.b == bc.all_results) return false;
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + k) or (fp.readReg(f, pc, fstate, ins.a + k).tags & proof.TAG_TABLE) != 0) return false;
                            }
                        } else if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + k)) return false;
                            }
                        }
                    },
                    .set_index2 => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        if (ins.aux >= 0 and proof.hasBitSlice(cur, @intCast(ins.aux))) return false;
                    },
                    .len, .not, .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .closure => {
                        // Capturing `cap_reg_opt` into a verified stack closure is allowed; capturing any other reg in `cur` is forbidden!
                        const cfid = f.child_func_ids[ins.b];
                        for (prog.funcs[cfid].upvals) |uv| {
                            if (uv.in_stack and (cap_reg_opt == null or uv.index != cap_reg_opt.?) and proof.hasBitSlice(cur, uv.index)) return false;
                        }
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .set_global => {
                        if (proof.hasBitSlice(cur, ins.a)) return false;
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                        if (proof.hasBitSlice(cur, ins.b)) return false;
                        proof.clearBitSlice(cur, ins.a);
                    },
                    .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues, .halt => {},
                    .jlt, .jle, .jgt, .jge => {
                        if (proof.hasBitSlice(cur, ins.b) or proof.hasBitSlice(cur, ins.c)) return false;
                    },
                    .jlt_k, .jle_k, .jgt_k, .jge_k => {
                        if (proof.hasBitSlice(cur, ins.b)) return false;
                    },
                    .for_prep, .for_loop => {
                        if (proof.hasBitSlice(cur, ins.a) or proof.hasBitSlice(cur, ins.a + 1) or proof.hasBitSlice(cur, ins.a + 2)) return false;
                        proof.clearBitSlice(cur, ins.a + 3);
                        if (ins.op == .for_prep) proof.clearBitSlice(cur, ins.a);
                    },
                    .call => {
                        if (proof.hasBitSlice(cur, ins.a)) return false;
                        var passed = false;
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a + 1;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) {
                                passed = true;
                            };
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + 1 + k)) passed = true;
                            }
                        }
                        if (passed) {
                            const cf = fp.readReg(f, pc, fstate, ins.a);
                            if (cf.singleBuiltin()) |bi_opt| {
                                switch (bi_opt) {
                                    .b_print, .b_type => {},
                                    else => return false,
                                }
                            } else if (ins.b != bc.all_results and (cf.tags & ~(proof.TAG_CLOSURE | proof.TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                var k2: u16 = 0;
                                while (k2 < ins.b and ins.a + 1 + k2 < nreg) : (k2 += 1) {
                                    if (!proof.hasBitSlice(cur, ins.a + 1 + k2)) continue;
                                    var fm2 = cf.funcs;
                                    while (fm2 != 0) {
                                        const cfid2: usize = @ctz(fm2);
                                        fm2 &= fm2 - 1;
                                        if (cfid2 >= prog.funcs.len) return false;
                                        if (k2 < pr.funcs[cfid2].param_escapes.len and pr.funcs[cfid2].param_escapes[k2]) return false;
                                    }
                                }
                            } else {
                                return false;
                            }
                        }
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) proof.clearBitSlice(cur, r);
                        } else {
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cur, ins.a + rk);
                        }
                    },
                    .set_upval => {
                        if (proof.hasBitSlice(cur, ins.a)) return false;
                    },
                    .ret => {
                        if (ins.b == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) if (proof.hasBitSlice(cur, r)) return false;
                        } else {
                            var k: u16 = 0;
                            while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                if (proof.hasBitSlice(cur, ins.a + k)) return false;
                            }
                        }
                    },
                    else => return false,
                }
            }
            for (blk.succs) |s| {
                for (0..words) |w| {
                    const edge_w = cur[w] & fp.live_in[s * words + w];
                    const next = may_in[s * words + w] | edge_w;
                    if (next != may_in[s * words + w]) {
                        may_in[s * words + w] = next;
                        changed = true;
                    }
                }
            }
        }
    }
    if (changed) return false;

    // Must actually capture into a valid non-escaping stack cell!
    const cap_reg = cap_reg_opt orelse return false;
    const ci = f.reg_cell_idx[cap_reg] orelse return false;
    if (ci >= cell_esc.len or cell_esc[ci] or cell_offs[ci] == null) return false;

    // Ensure no OTHER alias register (beside `dest_reg` itself) is live across `site_pc`!
    const live_no_dst = try mem.dupe(u64, live_at_site);
    proof.clearBitSlice(live_no_dst, dest_reg);
    for (0..words) |w| {
        if ((live_no_dst[w] & may_at_site[w]) != 0) return false;
    }

    // 2. Verify EVERY closure in `f` capturing cell `ci` is stack-allocated, does NOT escape upval `ui`,
    //    does NOT `set_upval` `ui`, and has ZERO live references across `site_pc`!
    const cl_in = try mem.alloc(u64, nblk * words);
    const cl_cur = try mem.alloc(u64, words);
    for (f.proto.code, 0..) |cins, cpc_u| {
        if (cins.op != .closure) continue;
        const child_fid = f.child_func_ids[cins.b];
        const child_f = &prog.funcs[child_fid];
        var captures_ci = false;
        for (child_f.upvals, 0..) |uv, ui| {
            if (uv.in_stack and uv.parent_cell_idx == ci) {
                captures_ci = true;
                if (ui >= pr.funcs[child_fid].upval_escapes.len or pr.funcs[child_fid].upval_escapes[ui]) return false;
                for (child_f.proto.code) |ch_ins| {
                    if (ch_ins.op == .set_upval and ch_ins.b == ui) return false;
                }
            }
        }
        if (!captures_ci) continue;
        if (cl_offs[cpc_u] == null) return false;

        // Track where closure `cpc_u` may live in `f` and reject if ANY alias is live across `site_pc`!
        @memset(cl_in, 0);
        var cl_chg = true;
        while (cl_chg) {
            cl_chg = false;
            for (f.blocks, 0..) |blk, bi| {
                @memcpy(cl_cur, cl_in[bi * words .. (bi + 1) * words]);
                var pc: u32 = blk.start_pc;
                while (pc < blk.end_pc) : (pc += 1) {
                    if (pc == site_pc) {
                        for (0..words) |w| {
                            if ((cl_cur[w] & live_at_site[w]) != 0) return false;
                        }
                    }
                    if (pc == cpc_u) {
                        proof.setBitSlice(cl_cur, cins.a);
                        continue;
                    }
                    const sub = f.proto.code[pc];
                    switch (sub.op) {
                        .move => {
                            if (proof.hasBitSlice(cl_cur, sub.b)) {
                                proof.setBitSlice(cl_cur, sub.a);
                            } else {
                                proof.clearBitSlice(cl_cur, sub.a);
                            }
                        },
                        .call => {
                            if (sub.c == bc.all_results) {
                                var r: u16 = sub.a;
                                while (r < nreg) : (r += 1) proof.clearBitSlice(cl_cur, r);
                            } else {
                                var rk: u16 = 0;
                                while (rk < sub.c and sub.a + rk < nreg) : (rk += 1) proof.clearBitSlice(cl_cur, sub.a + rk);
                            }
                        },
                        .for_prep, .for_loop => {
                            proof.clearBitSlice(cl_cur, sub.a + 3);
                            if (sub.op == .for_prep) proof.clearBitSlice(cl_cur, sub.a);
                        },
                        else => {
                            if (cfg.writtenReg(sub)) |wr| proof.clearBitSlice(cl_cur, wr);
                        },
                    }
                }
                for (blk.succs) |sb| {
                    for (0..words) |w| {
                        const edge_w = cl_cur[w] & fp.live_in[sb * words + w];
                        const next = cl_in[sb * words + w] | edge_w;
                        if (next != cl_in[sb * words + w]) {
                            cl_in[sb * words + w] = next;
                            cl_chg = true;
                        }
                    }
                }
            }
        }
    }
    return true;
}
