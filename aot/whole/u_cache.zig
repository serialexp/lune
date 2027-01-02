//! Stratum 4: Opaque `CheckedAsm` Register-Cache / Control-Flow Barrier & Leaf Adapter.
//!
//! Sole owner of `../../src/x64.zig`, Phase 1 leaf adapters, and `elf.alignLeaf`.
//! `CheckedAsm` is a genuine Zig `opaque {}` type so callers outside `u_cache.zig`
//! literally cannot access the underlying assembler or bypass cache/edge invariants.
//!
//! Guarantees (doc 94 C3):
//!   * Unconditional dirty-slot spill on eviction/flush (zero `skip_spill` bypass).
//!   * Exact physical-state tracking across GPR cache (`rbx, r13, r14, r15`) and
//!     XMM cache (`xmm8..xmm11`) plus `eflags` validity.
//!   * Complete outgoing physical-state reconciliation on BOTH `jmp` and `jcc`
//!     (including clean-but-different-location diamonds/backedges where dirty == 0),
//!     without clobbering `EFLAGS` before the conditional branch.
//!   * Automatic cache invalidation on every physical-register-writing instruction,
//!     `call`, and `syscall`.

const std = @import("std");
const x64 = @import("../../src/x64.zig");
const cfg = @import("u_cfg.zig");
const layout = @import("u_layout.zig");
const elf = @import("elf.zig");
const cli_startup = @import("cli_startup.zig");
const cli_print_rt = @import("cli_print_rt.zig");
const cli_number_parse = @import("cli_number_parse.zig");
const cli_arith_mod = @import("cli_arith_mod.zig");
const dense_alloc = @import("dense_alloc.zig");

pub const Reg = x64.Reg;
pub const Cond = x64.Cond;
pub const Label = x64.Label;

pub const xmm0 = x64.xmm0;
pub const xmm1 = x64.xmm1;
pub const xmm2 = x64.xmm2;
pub const xmm3 = x64.xmm3;
pub const xmm4 = x64.xmm4;
pub const xmm5 = x64.xmm5;
pub const xmm6 = x64.xmm6;
pub const xmm7 = x64.xmm7;
pub const xmm8 = x64.xmm8;
pub const xmm9 = x64.xmm9;
pub const xmm10 = x64.xmm10;
pub const xmm11 = x64.xmm11;
pub const xmm12 = x64.xmm12;
pub const xmm13 = x64.xmm13;
pub const xmm14 = x64.xmm14;
pub const xmm15 = x64.xmm15;

pub const PrintLabels = cli_print_rt.Labels;
pub const PrintKinds = cli_print_rt.Kinds;
pub const DenseLabels = dense_alloc.Labels;

pub const PromotedLocalSlot = struct {
    vm_reg: u16 = 0,
    phys_idx: u8 = 0,
    is_xmm: bool = false,
    val_tag: cfg.ValTag = .int,
};

pub const CacheSlot = struct {
    active: bool = false,
    vm_reg: u16 = 0,
    stack_off: i32 = 0,
    dirty: bool = false,
    val_tag: cfg.ValTag = .int,
    is_float: bool = false,

    pub fn eqlLocation(a: CacheSlot, b: CacheSlot) bool {
        if (!a.active and !b.active) return true;
        if (a.active != b.active) return false;
        return a.vm_reg == b.vm_reg and
            a.stack_off == b.stack_off and
            a.val_tag == b.val_tag and
            a.is_float == b.is_float;
    }
};

pub const MAX_GPR_PINS: usize = 8;
pub const MAX_XMM_PINS: usize = 8;

pub const PhysState = struct {
    gpr: [MAX_GPR_PINS]CacheSlot = @splat(.{}),
    xmm: [MAX_XMM_PINS]CacheSlot = @splat(.{}),

    pub fn empty() PhysState {
        return .{};
    }

    pub inline fn anyActive(self: PhysState) bool {
        inline for (0..MAX_GPR_PINS) |i| {
            if (self.gpr[i].active or self.xmm[i].active) return true;
        }
        return false;
    }

    pub fn hasDirty(self: PhysState) bool {
        for (self.gpr) |s| {
            if (s.active and s.dirty) return true;
        }
        for (self.xmm) |s| {
            if (s.active and s.dirty) return true;
        }
        return false;
    }

    pub fn eqlExact(a: PhysState, b: PhysState) bool {
        for (0..MAX_GPR_PINS) |i| {
            if (!a.gpr[i].eqlLocation(b.gpr[i])) return false;
            if (a.gpr[i].active and a.gpr[i].dirty and !b.gpr[i].dirty) return false;
            if (!a.xmm[i].eqlLocation(b.xmm[i])) return false;
            if (a.xmm[i].active and a.xmm[i].dirty and !b.xmm[i].dirty) return false;
        }
        return true;
    }
};

pub fn physGpr(idx: u8) Reg {
    return switch (idx) {
        0 => .rbx,
        1 => .r13,
        2 => .r14,
        3 => .r15,
        4 => .r8,
        5 => .r9,
        6 => .rsi,
        else => .rdi,
    };
}

pub fn physXmm(idx: u8) Reg {
    return switch (idx) {
        0 => xmm8,
        1 => xmm9,
        2 => xmm10,
        3 => xmm11,
        4 => xmm4,
        5 => xmm5,
        6 => xmm6,
        else => xmm7,
    };
}

fn gprCacheIdx(r: Reg) ?u8 {
    return switch (r) {
        .rbx => 0,
        .r13 => 1,
        .r14 => 2,
        .r15 => 3,
        .r8 => 4,
        .r9 => 5,
        .rsi => 6,
        .rdi => 7,
        else => null,
    };
}

fn xmmCacheIdx(r: Reg) ?u8 {
    const n: u4 = @backingInt(r);
    if (n >= 8 and n <= 11) return @intCast(n - 8);
    if (n >= 4 and n <= 7) return @intCast(n);
    return null;
}

pub fn invertCond(cc: Cond) Cond {
    return @fromBackingInt(@intCast(@backingInt(cc) ^ 1));
}

const EphemeralXmm = struct {
    active: bool = false,
    dirty: bool = false,
    vm_reg: u16 = 0,
    stack_off: i32 = 0,
    tag_off: i32 = 0,
};

const EphemeralGpr = struct {
    active: bool = false,
    dirty: bool = false,
    vm_reg: u16 = 0,
    stack_off: i32 = 0,
    tag_off: i32 = 0,
    has_tag: bool = false,
    val_tag: cfg.ValTag = .nil,
};

fn isScratchEphGpr(r: Reg) bool {
    return r != .rsp and r != .rbp and r != .r12 and gprCacheIdx(r) == null;
}

fn ephemeralXmmReg(idx: u8) Reg {
    return switch (idx) {
        0 => xmm12,
        1 => xmm13,
        2 => xmm14,
        else => xmm15,
    };
}

const Impl = struct {
    gpa: std.mem.Allocator,
    a: x64.Assembler,
    state: PhysState = PhysState.empty(),
    /// Write-through intra-block read-forwarding cache in `xmm12..xmm15` for non-pinned
    /// float temporaries (eliminates store-to-load forwarding stalls with zero edge/spill cost).
    eph_xmm: [4]EphemeralXmm = @splat(.{}),
    eph_next: u8 = 0,
    /// Intra-block scratch-GPR cache keyed by `[rbp + stack_off]`.
    /// When `lazy_eph == true`, `storeRegTagged` defers stack writes until register eviction,
    /// `[rbp+disp]` access, or control-flow barrier, and drops dead temporaries with zero stores!
    eph_gpr: [16]EphemeralGpr = @splat(.{}),
    lazy_eph: bool = false,
    dying_mask: u64 = 0,
    dying_reads: [64]u8 = @splat(0),
    tag_slot_read: []const bool = &.{},
    promoted_locals: [4]PromotedLocalSlot = @splat(.{}),
    promoted_local_count: u8 = 0,
    contracts: std.AutoHashMapUnmanaged(u32, PhysState) = .empty,
    reachable: bool = true,
    eflags_valid: bool = false,

    fn tagSlotIsRead(self: *const Impl, vm_reg: u16) bool {
        if (vm_reg < self.tag_slot_read.len) return self.tag_slot_read[vm_reg];
        return true;
    }

    fn clearEphemeral(self: *Impl) void {
        self.eph_xmm = @splat(.{});
        self.eph_next = 0;
        self.eph_gpr = @splat(.{});
    }

    fn spillDirtyEphSlot(self: *Impl, idx: usize) !void {
        const e = &self.eph_gpr[idx];
        if (!e.active or !e.dirty) return;
        e.dirty = false;
        const r: Reg = @fromBackingInt(@as(u4, @intCast(idx)));
        // Pure `mov` spills: preserves EFLAGS and all GPRs!
        try self.a.movMemReg(.rbp, e.stack_off, r);
        if (self.tagSlotIsRead(e.vm_reg)) {
            try self.a.movMemImm32(.rbp, e.tag_off, @backingInt(e.val_tag));
        }
    }

    fn spillDirtyEphXmmSlot(self: *Impl, idx: usize) !void {
        const e = &self.eph_xmm[idx];
        if (!e.active or !e.dirty) return;
        e.dirty = false;
        const r = ephemeralXmmReg(@intCast(idx));
        // Pure `movsd` + `mov` spills: preserves EFLAGS and all GPRs/XMMs!
        try self.a.movsdMemReg(.rbp, e.stack_off, r);
        if (self.tagSlotIsRead(e.vm_reg)) {
            try self.a.movMemImm32(.rbp, e.tag_off, @backingInt(cfg.ValTag.float));
        }
    }

    fn spillAllDirtyEph(self: *Impl) !void {
        for (0..16) |i| {
            if (self.eph_gpr[i].active and self.eph_gpr[i].dirty) {
                try self.spillDirtyEphSlot(i);
            }
        }
        for (0..4) |i| {
            if (self.eph_xmm[i].active and self.eph_xmm[i].dirty) {
                try self.spillDirtyEphXmmSlot(i);
            }
        }
    }

    fn spillDirtyEphAt(self: *Impl, base: Reg, disp: i32) !void {
        if (base != .rbp) return;
        for (0..16) |i| {
            const e = self.eph_gpr[i];
            if (e.active and e.dirty and (e.stack_off == disp or e.tag_off == disp or e.stack_off + 8 == disp)) {
                try self.spillDirtyEphSlot(i);
            }
        }
        for (0..4) |i| {
            const e = self.eph_xmm[i];
            if (e.active and e.dirty and (e.stack_off == disp or e.tag_off == disp or e.stack_off + 8 == disp)) {
                try self.spillDirtyEphXmmSlot(i);
            }
        }
    }

    fn discardEphAt(self: *Impl, stack_off: i32) void {
        for (&self.eph_gpr) |*e| {
            if (e.active and e.stack_off == stack_off) {
                e.active = false;
                e.dirty = false;
            }
        }
        for (&self.eph_xmm) |*e| {
            if (e.active and e.stack_off == stack_off) {
                e.active = false;
                e.dirty = false;
            }
        }
    }

    fn consumeDyingRead(self: *Impl, vm_reg: u16) void {
        if (vm_reg >= 64) return;
        const bit: u64 = @as(u64, 1) << @intCast(vm_reg);
        if ((self.dying_mask & bit) == 0) return;
        if (self.dying_reads[vm_reg] == 0) return;
        self.dying_reads[vm_reg] -= 1;
        if (self.dying_reads[vm_reg] == 0) {
            for (&self.eph_gpr) |*e| {
                if (e.active and e.dirty and e.vm_reg == vm_reg) {
                    e.dirty = false;
                }
            }
            for (&self.eph_xmm) |*e| {
                if (e.active and e.dirty and e.vm_reg == vm_reg) {
                    e.dirty = false;
                }
            }
        }
    }

    fn invalidateEphemeralReg(self: *Impl, vm_reg: u16) void {
        for (&self.eph_xmm) |*e| {
            if (e.active and e.vm_reg == vm_reg) {
                e.active = false;
                e.dirty = false;
            }
        }
    }

    fn invalidateEphemeralStack(self: *Impl, base: Reg, disp: i32) !void {
        if (base != .rbp) return;
        for (0..16) |i| {
            const e = &self.eph_gpr[i];
            if (e.active and (e.stack_off == disp or e.tag_off == disp or e.stack_off + 8 == disp)) {
                if (e.dirty) try self.spillDirtyEphSlot(i);
                e.active = false;
            }
        }
        for (0..4) |i| {
            const e = &self.eph_xmm[i];
            if (e.active and (e.stack_off == disp or e.tag_off == disp or e.stack_off + 8 == disp)) {
                if (e.dirty) try self.spillDirtyEphXmmSlot(i);
                e.active = false;
            }
        }
    }

    fn findEphemeralGpr(self: *const Impl, stack_off: i32) ?u8 {
        for (self.eph_gpr, 0..) |e, i| {
            if (e.active and e.stack_off == stack_off) return @intCast(i);
        }
        return null;
    }

    fn recordEphemeralGpr(
        self: *Impl,
        reg: Reg,
        stack_off: i32,
        tag_off: i32,
        vm_reg: u16,
        has_tag: bool,
        val_tag: cfg.ValTag,
    ) void {
        if (!isScratchEphGpr(reg)) return;
        self.eph_gpr[@backingInt(reg)] = .{
            .active = true,
            .dirty = false,
            .vm_reg = vm_reg,
            .stack_off = stack_off,
            .tag_off = tag_off,
            .has_tag = has_tag,
            .val_tag = val_tag,
        };
    }

    fn findEphemeralXmmAt(self: *const Impl, stack_off: i32) ?u8 {
        for (self.eph_xmm, 0..) |e, i| {
            if (e.active and e.stack_off == stack_off) return @intCast(i);
        }
        return null;
    }

    fn deinit(self: *Impl) void {
        self.contracts.deinit(self.gpa);
        self.a.deinit();
    }

    fn spillGprSlot(self: *Impl, idx: u8) !void {
        const slot = &self.state.gpr[idx];
        if (!slot.active or !slot.dirty) return;
        self.discardEphAt(slot.stack_off);
        try self.a.movMemReg(.rbp, slot.stack_off, physGpr(idx));
        if (self.tagSlotIsRead(slot.vm_reg)) {
            try self.a.movMemImm32(.rbp, slot.stack_off + 8, @backingInt(slot.val_tag));
        }
        slot.dirty = false;
    }

    fn spillXmmSlot(self: *Impl, idx: u8) !void {
        const slot = &self.state.xmm[idx];
        if (!slot.active or !slot.dirty) return;
        self.discardEphAt(slot.stack_off);
        try self.a.movsdMemReg(.rbp, slot.stack_off, physXmm(idx));
        if (self.tagSlotIsRead(slot.vm_reg)) {
            try self.a.movMemImm32(.rbp, slot.stack_off + 8, @backingInt(cfg.ValTag.float));
        }
        slot.dirty = false;
    }

    fn onWriteGpr(self: *Impl, r: Reg) !void {
        const idx_r: usize = @backingInt(r);
        if (self.eph_gpr[idx_r].active and self.eph_gpr[idx_r].dirty) {
            try self.spillDirtyEphSlot(idx_r);
        }
        self.eph_gpr[idx_r].active = false;
        if (gprCacheIdx(r)) |idx| {
            // Direct register write outside pin API: spill any dirty pinned value before invalidating!
            try self.spillGprSlot(idx);
            self.state.gpr[idx] = .{};
        }
    }

    fn onWriteXmm(self: *Impl, r: Reg) !void {
        if (xmmCacheIdx(r)) |idx| {
            try self.spillXmmSlot(idx);
            self.state.xmm[idx] = .{};
        }
        const n: u4 = @backingInt(r);
        if (n >= 12) {
            const slot: usize = n - 12;
            if (self.eph_xmm[slot].active and self.eph_xmm[slot].dirty) {
                try self.spillDirtyEphXmmSlot(slot);
            }
            self.eph_xmm[slot].active = false;
            self.eph_xmm[slot].dirty = false;
        }
    }

    fn reconcileTo(self: *Impl, target: PhysState) !void {
        if (!self.state.anyActive() and !target.anyActive()) return;
        // Step 1: Spill ALL dirty slots first so stack slots are completely authoritative.
        // This guarantees any permutation / cycle / reload has zero data loss!
        for (0..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            if (self.state.gpr[i].active and self.state.gpr[i].dirty) {
                if (!self.state.gpr[i].eqlLocation(target.gpr[i]) or !target.gpr[i].dirty) {
                    try self.spillGprSlot(idx);
                }
            }
            if (self.state.xmm[i].active and self.state.xmm[i].dirty) {
                if (!self.state.xmm[i].eqlLocation(target.xmm[i]) or !target.xmm[i].dirty) {
                    try self.spillXmmSlot(idx);
                }
            }
        }

        // Step 2: Load/evict every GPR slot whose physical identity differs from target.
        for (0..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            if (target.gpr[i].active) {
                if (!self.state.gpr[i].eqlLocation(target.gpr[i])) {
                    try self.a.movRegMem(physGpr(idx), .rbp, target.gpr[i].stack_off);
                }
                self.state.gpr[i] = target.gpr[i];
            } else {
                self.state.gpr[i] = .{};
            }
        }

        // Step 3: Load/evict every XMM slot whose physical identity differs from target.
        for (0..MAX_XMM_PINS) |i| {
            const idx: u8 = @intCast(i);
            if (target.xmm[i].active) {
                if (!self.state.xmm[i].eqlLocation(target.xmm[i])) {
                    try self.a.movsdRegMem(physXmm(idx), .rbp, target.xmm[i].stack_off);
                }
                self.state.xmm[i] = target.xmm[i];
            } else {
                self.state.xmm[i] = .{};
            }
        }
    }

    fn emitRawByte(self: *Impl, b: u8) !void {
        try self.a.code.append(self.gpa, b);
    }

    fn emitRawSlice(self: *Impl, bytes: []const u8) !void {
        try self.a.code.appendSlice(self.gpa, bytes);
    }

    fn emitRawU32(self: *Impl, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try self.a.code.appendSlice(self.gpa, &buf);
    }

    fn emitRawU64(self: *Impl, v: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        try self.a.code.appendSlice(self.gpa, &buf);
    }
};

pub const CheckedAsm = opaque {
    fn impl(self: *CheckedAsm) *Impl {
        return @ptrCast(@alignCast(self));
    }

    fn implConst(self: *const CheckedAsm) *const Impl {
        return @ptrCast(@alignCast(self));
    }

    pub fn create(gpa: std.mem.Allocator) !*CheckedAsm {
        const ptr = try gpa.create(Impl);
        ptr.* = .{
            .gpa = gpa,
            .a = x64.Assembler.init(gpa),
        };
        errdefer {
            ptr.deinit();
            gpa.destroy(ptr);
        }
        try ptr.a.code.ensureTotalCapacity(gpa, 32768);
        try ptr.a.labels.ensureTotalCapacity(gpa, 1024);
        try ptr.a.fixups.ensureTotalCapacity(gpa, 1024);
        return @ptrCast(ptr);
    }

    pub fn destroy(self: *CheckedAsm) void {
        const p = self.impl();
        const gpa = p.gpa;
        p.deinit();
        gpa.destroy(p);
    }

    pub fn finish(self: *CheckedAsm) ![]u8 {
        const p = self.impl();
        if (std.debug.runtime_safety) {
            for (p.a.fixups.items) |fx| {
                if (p.a.labels.items[fx.label] == null) {
                    var is_pool = false;
                    for (p.a.pool.items) |pe| {
                        if (pe.label.id == fx.label) is_pool = true;
                    }
                    if (!is_pool) {
                        std.debug.print("u_cache.finish: unbound label id={} at off=0x{x}\n", .{ fx.label, fx.at });
                    }
                }
            }
        }
        try p.a.resolve();
        return p.a.code.toOwnedSlice(p.gpa);
    }

    pub fn currentOffset(self: *const CheckedAsm) usize {
        return self.implConst().a.code.items.len;
    }

    pub fn labelOffset(self: *const CheckedAsm, l: Label) usize {
        return self.implConst().a.labelOffset(l);
    }

    pub fn label(self: *CheckedAsm) !Label {
        return self.impl().a.label();
    }

    /// Returns true if at least one emitted fixup (`call`/`jmp`/`jcc`/`lea`) references `lbl`.
    pub fn isLabelReferenced(self: *const CheckedAsm, lbl: Label) bool {
        for (self.implConst().a.fixups.items) |fx| {
            if (fx.label == lbl.id) return true;
        }
        return false;
    }

    pub fn constF64(self: *CheckedAsm, bits: u64) !Label {
        return self.impl().a.constF64(bits);
    }

    // -----------------------------------------------------------------------
    // Cache / Pinning & Control-Flow Reconciliation API
    // -----------------------------------------------------------------------

    pub fn snapshot(self: *const CheckedAsm) PhysState {
        return self.implConst().state;
    }

    pub fn findCachedGpr(self: *const CheckedAsm, vm_reg: u16) ?u8 {
        const s = self.implConst().state;
        for (0..MAX_GPR_PINS) |i| {
            if (s.gpr[i].active and s.gpr[i].vm_reg == vm_reg) return @intCast(i);
        }
        return null;
    }

    pub fn findCachedXmm(self: *const CheckedAsm, vm_reg: u16) ?u8 {
        const s = self.implConst().state;
        for (0..MAX_XMM_PINS) |i| {
            if (s.xmm[i].active and s.xmm[i].vm_reg == vm_reg) return @intCast(i);
        }
        return null;
    }

    pub fn pinGpr(self: *CheckedAsm, idx: u8, vm_reg: u16, stack_off: i32, val_tag: cfg.ValTag) !void {
        const p = self.impl();
        if (idx >= MAX_GPR_PINS) return error.InvalidCacheSlot;
        try p.spillGprSlot(idx);
        try p.a.movRegMem(physGpr(idx), .rbp, stack_off);
        p.state.gpr[idx] = .{
            .active = true,
            .vm_reg = vm_reg,
            .stack_off = stack_off,
            .dirty = false,
            .val_tag = val_tag,
            .is_float = false,
        };
    }

    pub fn pinXmm(self: *CheckedAsm, idx: u8, vm_reg: u16, stack_off: i32) !void {
        const p = self.impl();
        if (idx >= MAX_XMM_PINS) return error.InvalidCacheSlot;
        try p.spillXmmSlot(idx);
        try p.a.movsdRegMem(physXmm(idx), .rbp, stack_off);
        p.state.xmm[idx] = .{
            .active = true,
            .vm_reg = vm_reg,
            .stack_off = stack_off,
            .dirty = false,
            .val_tag = .float,
            .is_float = true,
        };
    }

    pub fn markGprDirty(self: *CheckedAsm, idx: u8, val_tag: cfg.ValTag) void {
        const p = self.impl();
        if (idx < MAX_GPR_PINS and p.state.gpr[idx].active) {
            p.state.gpr[idx].dirty = true;
            p.state.gpr[idx].val_tag = val_tag;
        }
    }

    pub fn markXmmDirty(self: *CheckedAsm, idx: u8) void {
        const p = self.impl();
        if (idx < MAX_XMM_PINS and p.state.xmm[idx].active) {
            p.state.xmm[idx].dirty = true;
        }
    }

    pub fn setLazyEph(self: *CheckedAsm, enabled: bool) void {
        const p = self.impl();
        p.lazy_eph = enabled;
        if (!enabled) {
            p.dying_mask = 0;
            p.dying_reads = @splat(0);
        }
    }

    pub fn setTagSlotRead(self: *CheckedAsm, slice: []const bool) []const bool {
        const p = self.impl();
        const prev = p.tag_slot_read;
        p.tag_slot_read = slice;
        return prev;
    }

    pub fn addPromotedLocal(self: *CheckedAsm, slot: PromotedLocalSlot) void {
        const p = self.impl();
        if (p.promoted_local_count < 4) {
            p.promoted_locals[p.promoted_local_count] = slot;
            p.promoted_local_count += 1;
        }
    }

    pub fn clearPromotedLocals(self: *CheckedAsm) void {
        const p = self.impl();
        p.promoted_local_count = 0;
    }

    pub fn promotedLocalMasks(self: *const CheckedAsm) struct { gpr: u8, xmm: u8 } {
        const p = self.implConst();
        var gpr: u8 = 0;
        var xmm: u8 = 0;
        for (p.promoted_locals[0..p.promoted_local_count]) |slot| {
            if (slot.phys_idx < 8) {
                if (slot.is_xmm) {
                    xmm |= (@as(u8, 1) << @intCast(slot.phys_idx));
                } else {
                    gpr |= (@as(u8, 1) << @intCast(slot.phys_idx));
                }
            }
        }
        return .{ .gpr = gpr, .xmm = xmm };
    }

    pub fn findPromotedLocal(self: *const CheckedAsm, vm_reg: u16) ?PromotedLocalSlot {
        const p = self.implConst();
        for (p.promoted_locals[0..p.promoted_local_count]) |slot| {
            if (slot.vm_reg == vm_reg) return slot;
        }
        return null;
    }

    pub fn tagSlotIsRead(self: *const CheckedAsm, vm_reg: u16) bool {
        return self.implConst().tagSlotIsRead(vm_reg);
    }

    pub fn flushLazyEph(self: *CheckedAsm) !void {
        try self.impl().spillAllDirtyEph();
    }

    /// Drops ephemeral scratch cache WITHOUT spilling (valid ONLY when all cached slots are dead,
    /// e.g. returning from an inlined leaf callee whose `inline_fl` stack frame is dead).
    pub fn discardEphemeral(self: *CheckedAsm) void {
        self.impl().clearEphemeral();
    }

    /// Drops ALL cached slots (ephemeral + pinned) WITHOUT spilling (valid ONLY right before
    /// tearing down the current frame at a function return, after return values are read).
    pub fn discardAllForReturn(self: *CheckedAsm) void {
        const p = self.impl();
        p.clearEphemeral();
        for (0..MAX_GPR_PINS) |i| {
            p.state.gpr[i] = .{};
            p.state.xmm[i] = .{};
        }
    }

    pub fn setDyingAfterPc(self: *CheckedAsm, mask: u64, reads: [64]u8) void {
        const p = self.impl();
        p.dying_mask = mask;
        p.dying_reads = reads;
    }

    pub fn clearDyingAfterPc(self: *CheckedAsm, dead_after: u64) void {
        const p = self.impl();
        if (dead_after != 0) {
            for (&p.eph_gpr) |*e| {
                if (e.active and e.dirty and e.vm_reg < 64) {
                    if ((dead_after & (@as(u64, 1) << @intCast(e.vm_reg))) != 0) {
                        e.dirty = false;
                    }
                }
            }
            for (&p.eph_xmm) |*e| {
                if (e.active and e.dirty and e.vm_reg < 64) {
                    if ((dead_after & (@as(u64, 1) << @intCast(e.vm_reg))) != 0) {
                        e.dirty = false;
                    }
                }
            }
        }
        p.dying_mask = 0;
        p.dying_reads = @splat(0);
    }

    pub fn consumeRead(self: *CheckedAsm, r: u16) void {
        self.impl().consumeDyingRead(r);
    }

    /// Unconditionally spills every dirty cached register to its stack slot and clears cache.
    pub fn flushAll(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        for (0..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillGprSlot(idx);
            try p.spillXmmSlot(idx);
            p.state.gpr[i] = .{};
            p.state.xmm[i] = .{};
        }
    }

    /// Spills every dirty cached register while keeping clean copies live.
    pub fn flushDirty(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        for (0..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillGprSlot(idx);
            try p.spillXmmSlot(idx);
        }
    }

    /// Spills all dirty caller-saved GPRs (4..7) and XMMs (0..7) before a `call`.
    pub fn evictCallerSaved(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        for (4..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillGprSlot(idx);
            p.state.gpr[i] = .{};
        }
        for (0..MAX_XMM_PINS) |i| {
            const idx: u8 = @intCast(i);
            // Callee-saved GPRs (rbx/r13/r14/r15) survive every runtime helper and AOT user call intact,
            // and captured variables are never pinned in GPRs — zero spills or reloads needed across calls!
            try p.spillXmmSlot(idx);
            p.state.xmm[i] = .{};
        }
        p.eflags_valid = false;
    }

    /// Spills caller-saved GPRs (4..7), ephemeral XMMs (xmm12..15), and XMM pins 4..7 (xmm4..7),
    /// keeping XMM pins 0..3 (xmm8..11) and callee-saved GPRs (rbx/r13..r15) live across helpers
    /// proven not to clobber xmm8..xmm11 (e.g. `pow_f64`, `fmod_f64`).
    pub fn evictCallerSavedKeepXmm8To11(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        for (4..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillGprSlot(idx);
            p.state.gpr[i] = .{};
        }
        for (4..MAX_XMM_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillXmmSlot(idx);
            p.state.xmm[i] = .{};
        }
        p.eflags_valid = false;
    }

    /// Binds a cold metadata/traceback address marker (never jumped to) without disturbing register pins.
    pub fn bindMarkerLabel(self: *CheckedAsm, l: Label) void {
        self.impl().a.bind(l);
    }

    pub fn clearContracts(self: *CheckedAsm) void {
        self.impl().contracts.clearRetainingCapacity();
    }

    pub const XmmClobber = enum(u8) {
        none,
        keep_xmm8_to_11,
        all,
    };

    /// Temporarily suspends caller register pins while emitting an inlined leaf callee.
    /// Always flushes caller-saved GPR pins (`r8/r9/rsi/rdi`).
    /// - `.none`: callee emits zero runtime calls; keeps all 8 XMM pins (`xmm8..11`, `xmm4..7`) live.
    /// - `.keep_xmm8_to_11`: every helper the callee can call preserves `xmm8..11`; spills `xmm4..7` (`4..8`) and keeps `xmm8..11` (`0..4`).
    /// - `.all`: spills all 8 XMM pins (`0..8`).
    pub fn suspendPins(self: *CheckedAsm, xmm_clobber: XmmClobber) !PhysState {
        const p = self.impl();
        try p.spillAllDirtyEph();
        for (4..MAX_GPR_PINS) |i| {
            const idx: u8 = @intCast(i);
            try p.spillGprSlot(idx);
            p.state.gpr[i] = .{};
        }
        switch (xmm_clobber) {
            .none => {},
            .keep_xmm8_to_11 => {
                for (4..MAX_XMM_PINS) |i| {
                    const idx: u8 = @intCast(i);
                    try p.spillXmmSlot(idx);
                    p.state.xmm[i] = .{};
                }
            },
            .all => {
                for (0..MAX_XMM_PINS) |i| {
                    const idx: u8 = @intCast(i);
                    try p.spillXmmSlot(idx);
                    p.state.xmm[i] = .{};
                }
            },
        }
        const saved = p.state;
        p.state = PhysState.empty();
        p.clearEphemeral();
        return saved;
    }

    /// Installs read-only aliased caller pins for an inlined leaf callee's parameters.
    pub fn installInlinedPins(self: *CheckedAsm, pins: PhysState) void {
        const p = self.impl();
        p.state = pins;
        p.clearEphemeral();
    }

    /// Returns whether scratch GPR `reg` currently holds the cached value for `[rbp + stack_off]`.
    pub fn hasEphemeralAt(self: *const CheckedAsm, reg: Reg, stack_off: i32) bool {
        const e = self.implConst().eph_gpr[@backingInt(reg)];
        return e.active and e.stack_off == stack_off;
    }

    /// Restores suspended caller register pins immediately after an inlined leaf callee.
    pub fn resumePins(self: *CheckedAsm, saved: PhysState) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.state = saved;
        p.clearEphemeral();
        p.eflags_valid = false;
    }

    /// `movups [base + disp], xmm` — 16-byte unaligned store (zeroes a full 16-byte slot in 1 insn).
    pub fn movupsMemXmm(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        const r_hi: u8 = if (@backingInt(src) >= 8) 4 else 0;
        const b_hi: u8 = if (@backingInt(base) >= 8) 1 else 0;
        if (r_hi != 0 or b_hi != 0) try p.emitRawByte(0x40 | r_hi | b_hi);
        try p.emitRawByte(0x0F);
        try p.emitRawByte(0x11);
        try p.a.modrmMem(@intCast(@backingInt(src) & 7), base, disp);
    }

    pub fn setLabelContract(self: *CheckedAsm, l: Label, contract: PhysState) !void {
        const p = self.impl();
        if (!contract.anyActive()) {
            _ = p.contracts.remove(l.id);
            return;
        }
        try p.contracts.put(p.gpa, l.id, contract);
    }

    /// Create an intra-instruction label whose contract matches the current physical cache state,
    /// so fast-path branches/merges incur zero spills, reloads, or trampolines.
    pub fn preserveLabel(self: *CheckedAsm) !Label {
        const p = self.impl();
        const l = try p.a.label();
        if (p.state.anyActive()) {
            try p.contracts.put(p.gpa, l.id, p.state);
        }
        return l;
    }

    pub fn bindLabel(self: *CheckedAsm, l: Label) !void {
        const p = self.impl();
        if (p.reachable) try p.spillAllDirtyEph();
        if (p.contracts.count() == 0 and !p.state.anyActive()) {
            p.clearEphemeral();
            p.a.bind(l);
            p.reachable = true;
            p.eflags_valid = false;
            return;
        }
        const target_contract = if (p.contracts.count() == 0)
            PhysState.empty()
        else
            (p.contracts.get(l.id) orelse PhysState.empty());
        if (p.reachable) {
            try p.reconcileTo(target_contract);
        } else {
            p.state = target_contract;
        }
        p.clearEphemeral();
        p.a.bind(l);
        p.reachable = true;
        p.eflags_valid = false;
    }

    /// Bind a label aligned to `alignment` bytes (NOP-padded AFTER contract sync, right before target).
    pub fn bindAlignedLabel(self: *CheckedAsm, l: Label, alignment: usize) !void {
        const p = self.impl();
        if (p.reachable) try p.spillAllDirtyEph();
        if (p.contracts.count() == 0 and !p.state.anyActive()) {
            p.clearEphemeral();
        } else {
            const target_contract = if (p.contracts.count() == 0)
                PhysState.empty()
            else
                (p.contracts.get(l.id) orelse PhysState.empty());
            if (p.reachable) {
                try p.reconcileTo(target_contract);
            } else {
                p.state = target_contract;
            }
            p.clearEphemeral();
        }
        if (alignment > 1) {
            const rem = p.a.code.items.len % alignment;
            if (rem != 0) {
                var pad = alignment - rem;
                while (pad > 0) : (pad -= 1) try p.emitRawByte(0x90);
            }
        }
        p.a.bind(l);
        p.reachable = true;
        p.eflags_valid = false;
    }

    /// Bind a helper / data / internal label assuming clean empty register cache.
    pub fn bindRawLabel(self: *CheckedAsm, l: Label) !void {
        const p = self.impl();
        if (p.reachable) try p.spillAllDirtyEph();
        p.clearEphemeral();
        if (p.state.anyActive()) {
            if (p.reachable) {
                try p.reconcileTo(PhysState.empty());
            } else {
                p.state = PhysState.empty();
            }
        }
        p.a.bind(l);
        p.reachable = true;
        p.eflags_valid = false;
    }

    pub fn jmp(self: *CheckedAsm, l: Label) !void {
        const p = self.impl();
        if (p.reachable) try p.spillAllDirtyEph();
        p.clearEphemeral();
        if (p.contracts.count() == 0 and !p.state.anyActive()) {
            try p.a.jmp(l);
            p.reachable = false;
            p.eflags_valid = false;
            return;
        }
        const target_contract = if (p.contracts.count() == 0)
            PhysState.empty()
        else
            (p.contracts.get(l.id) orelse PhysState.empty());
        try p.reconcileTo(target_contract);
        try p.a.jmp(l);
        p.reachable = false;
        p.eflags_valid = false;
    }

    /// Conditional jump preserving `EFLAGS` and reconciling the complete outgoing physical state
    /// on the taken edge whenever `state != target_contract` (even if dirty == 0!).
    pub fn jcc(self: *CheckedAsm, cc: Cond, l: Label) !void {
        const p = self.impl();
        std.debug.assert(p.eflags_valid);
        // Spilling dirty `eph_gpr` uses pure `mov` instructions (preserves EFLAGS 100%!).
        if (p.reachable) try p.spillAllDirtyEph();
        if (p.contracts.count() == 0 and !p.state.anyActive()) {
            try p.a.jcc(cc, l);
            return;
        }
        const target_contract = if (p.contracts.count() == 0)
            PhysState.empty()
        else
            (p.contracts.get(l.id) orelse PhysState.empty());
        if (p.state.eqlExact(target_contract)) {
            try p.a.jcc(cc, l);
            return;
        }
        // Outgoing physical state differs from target contract -> emit taken-edge trampoline
        // WITHOUT touching EFLAGS before the conditional branch!
        const saved_state = p.state;
        const saved_eflags = p.eflags_valid;
        const skip = try p.a.label();
        try p.a.jcc(invertCond(cc), skip);
        try p.reconcileTo(target_contract);
        try p.a.jmp(l);
        p.a.bind(skip);
        p.state = saved_state;
        p.eflags_valid = saved_eflags;
    }

    // -----------------------------------------------------------------------
    // Typed GPR Instructions (automatic cache invalidation + flag tracking)
    // -----------------------------------------------------------------------

    pub fn movRegImm32(self: *CheckedAsm, reg: Reg, v: u32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        try p.a.movRegImm32(reg, v);
    }

    pub fn movRegImm32Sx(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        try p.a.movRegImm32Sx(reg, v);
    }

    pub fn movRegImm64(self: *CheckedAsm, reg: Reg, v: i64) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        try p.a.movRegImm64(reg, v);
    }

    pub fn movRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        if (dst == src) return;
        try p.onWriteGpr(dst);
        try p.a.movRegReg(dst, src);
    }

    pub fn movRegReg32(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        try p.a.movRegReg32(dst, src);
    }

    pub fn movRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        try p.a.movRegMem(dst, base, disp);
    }

    pub fn movRegMem32(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        try p.a.movRegMem32(dst, base, disp);
    }

    pub fn movMemReg(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movMemReg(base, disp, src);
    }

    pub fn movMemReg32(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movMemReg32(base, disp, src);
    }

    pub fn movMemImm32(self: *CheckedAsm, base: Reg, disp: i32, v: i32) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movMemImm32(base, disp, v);
    }

    /// `mov dword [base + disp], imm32` — C7 /0 id (32-bit store, NO REX.W!).
    pub fn movDwordMemImm(self: *CheckedAsm, base: Reg, disp: i32, v: u32) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        if (@backingInt(base) >= 8) try p.emitRawByte(0x41);
        try p.emitRawByte(0xC7);
        try p.a.modrmMem(0, base, disp);
        try p.emitRawU32(v);
    }

    pub fn movByteMemImm(self: *CheckedAsm, base: Reg, disp: i32, v: u8) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movByteMemImm(base, disp, v);
    }

    pub fn movWordMemImm(self: *CheckedAsm, base: Reg, disp: i32, v: u16) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movWordMemImm(base, disp, v);
    }

    pub fn movzxRegMem8(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        try p.a.movzxRegMem8(dst, base, disp);
    }

    pub fn movzxRegMem16(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        try p.a.movzxRegMem16(dst, base, disp);
    }

    pub fn movByteMemReg(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movByteMemReg(base, disp, src);
    }

    pub fn movzxRegReg8(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        try p.a.movzxRegReg8(dst, src);
    }

    pub fn movsxdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        try p.a.movsxdRegReg(dst, src);
    }

    pub fn loadRegMemSib(self: *CheckedAsm, dst: Reg, base: Reg, index: Reg, lane_width: u8, signed: bool, disp: i32) !void {
        const p = self.impl();
        if (base == .rbp) try p.spillAllDirtyEph();
        try p.onWriteGpr(dst);
        try p.a.loadRegMemSib(dst, base, index, lane_width, signed, disp);
    }

    pub fn storeMemSibReg(self: *CheckedAsm, base: Reg, index: Reg, lane_width: u8, disp: i32, src: Reg) !void {
        const p = self.impl();
        if (base == .rbp) {
            try p.spillAllDirtyEph();
            p.clearEphemeral();
        }
        try p.a.storeMemSibReg(base, index, lane_width, disp, src);
    }

    fn emitLeaRegDispRaw(p: *Impl, dst: Reg, base: Reg, disp: i32) !void {
        // REX.W + 0x8D + modrmMem
        const rex: u8 = 0x48 | (if (@backingInt(dst) >= 8) @as(u8, 4) else 0) | (if (@backingInt(base) >= 8) @as(u8, 1) else 0);
        try p.emitRawByte(rex);
        try p.emitRawByte(0x8D);
        try p.a.modrmMem(@truncate(@backingInt(dst)), base, disp);
    }

    pub fn leaRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        if (base == .rbp) try p.spillAllDirtyEph();
        try p.onWriteGpr(dst);
        try emitLeaRegDispRaw(p, dst, base, disp);
    }

    pub fn leaRegMemSib(self: *CheckedAsm, dst: Reg, base: Reg, index: Reg, lane_width: u8, disp: i32) !void {
        const p = self.impl();
        if (base == .rbp) try p.spillAllDirtyEph();
        try p.onWriteGpr(dst);
        try p.a.leaRegMemSib(dst, base, index, lane_width, disp);
    }

    pub fn leaRip(self: *CheckedAsm, dst: Reg, target: Label) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        try cli_print_rt.address(&p.a, dst, target);
    }

    pub fn btMemReg(self: *CheckedAsm, base: Reg, disp: i32, idx: Reg) !void {
        const p = self.impl();
        if (base == .rbp) try p.spillAllDirtyEph();
        p.eflags_valid = true;
        try p.a.btMemReg(base, disp, idx);
    }

    pub fn btsMemReg(self: *CheckedAsm, base: Reg, disp: i32, idx: Reg) !void {
        const p = self.impl();
        if (base == .rbp) {
            try p.spillAllDirtyEph();
            p.clearEphemeral();
        }
        p.eflags_valid = true;
        try p.a.btsMemReg(base, disp, idx);
    }

    pub fn btrMemReg(self: *CheckedAsm, base: Reg, disp: i32, idx: Reg) !void {
        const p = self.impl();
        if (base == .rbp) {
            try p.spillAllDirtyEph();
            p.clearEphemeral();
        }
        p.eflags_valid = true;
        try p.a.btrMemReg(base, disp, idx);
    }

    pub fn btMemImm8(self: *CheckedAsm, base: Reg, disp: i32, bit: u6) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.btMemImm8(base, disp, bit);
    }

    pub fn btsMemImm8(self: *CheckedAsm, base: Reg, disp: i32, bit: u6) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        // REX.W + 0F BA /5 ib
        const rex: u8 = 0x48 | (if (@backingInt(base) >= 8) @as(u8, 1) else 0);
        try p.emitRawSlice(&.{ rex, 0x0F, 0xBA });
        try p.a.modrmMem(5, base, disp);
        try p.emitRawByte(bit);
    }

    pub fn btrMemImm8(self: *CheckedAsm, base: Reg, disp: i32, bit: u6) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        // REX.W + 0F BA /6 ib
        const rex: u8 = 0x48 | (if (@backingInt(base) >= 8) @as(u8, 1) else 0);
        try p.emitRawSlice(&.{ rex, 0x0F, 0xBA });
        try p.a.modrmMem(6, base, disp);
        try p.emitRawByte(bit);
    }

    pub fn addRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.addRegReg(dst, src);
    }

    pub fn subRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.subRegReg(dst, src);
    }

    pub fn andRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.andRegReg(dst, src);
    }

    pub fn orRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.orRegReg(dst, src);
    }

    pub fn xorRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.xorRegReg(dst, src);
    }

    pub fn cmpRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        p.eflags_valid = true;
        try p.a.cmpRegReg(dst, src);
    }

    pub fn testRegReg(self: *CheckedAsm, a_reg: Reg, b_reg: Reg) !void {
        const p = self.impl();
        p.eflags_valid = true;
        // REX.W + 0x85 /r (rm=a_reg, reg=b_reg)
        const rex: u8 = 0x48 | (if (@backingInt(b_reg) >= 8) @as(u8, 4) else 0) | (if (@backingInt(a_reg) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(b_reg)))) << 3) | @as(u3, @truncate(@backingInt(a_reg)));
        try p.emitRawSlice(&.{ rex, 0x85, modrm });
    }

    pub fn imulRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.imulRegReg(dst, src);
    }

    pub fn imulRegRegImm32(self: *CheckedAsm, dst: Reg, src: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.imulRegRegImm32(dst, src, v);
    }

    pub fn cmovccRegReg(self: *CheckedAsm, cc: Cond, dst: Reg, src: Reg) !void {
        const p = self.impl();
        std.debug.assert(p.eflags_valid);
        try p.onWriteGpr(dst);
        try p.a.cmovccRegReg(cc, dst, src);
    }

    pub fn addRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.addRegMem(dst, base, disp);
    }

    pub fn subRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        try p.a.subRegMem(dst, base, disp);
    }

    pub fn cmpRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.cmpRegMem(dst, base, disp);
    }

    pub fn addMemReg(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        try p.a.addMemReg(base, disp, src);
    }

    pub fn subMemReg(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        try p.a.subMemReg(base, disp, src);
    }

    pub fn negReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.negReg(reg);
    }

    pub fn notReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        try p.a.notReg(reg);
    }

    pub fn incReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.incReg(reg);
    }

    pub fn incMemQword(self: *CheckedAsm, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        try p.a.incMemQword(base, disp);
    }

    pub fn decMemQword(self: *CheckedAsm, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        p.eflags_valid = true;
        const rex: u8 = 0x48 | (if (@backingInt(base) >= 8) @as(u8, 1) else 0);
        try p.emitRawSlice(&.{ rex, 0xFF });
        try p.a.modrmMem(1, base, disp);
    }

    pub fn cqo(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.onWriteGpr(.rdx);
        try p.a.cqo();
    }

    pub fn idivReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(.rax);
        try p.onWriteGpr(.rdx);
        p.eflags_valid = false;
        try p.a.idivReg(reg);
    }

    pub fn divReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(.rax);
        try p.onWriteGpr(.rdx);
        p.eflags_valid = false;
        const rex: u8 = 0x48 | (if (@backingInt(reg) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xF0 | @as(u8, @as(u3, @truncate(@backingInt(reg))));
        try p.emitRawSlice(&.{ rex, 0xF7, modrm });
    }

    /// Unsigned 64x64->128 multiply: `rdx:rax = rax * reg`.
    pub fn mulReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(.rax);
        try p.onWriteGpr(.rdx);
        p.eflags_valid = false;
        const rex: u8 = 0x48 | (if (@backingInt(reg) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xE0 | @as(u8, @as(u3, @truncate(@backingInt(reg))));
        try p.emitRawSlice(&.{ rex, 0xF7, modrm });
    }

    /// `dst += src + CF` (64-bit).
    pub fn adcRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        std.debug.assert(p.eflags_valid);
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        const rex: u8 = 0x48 | (if (@backingInt(src) >= 8) @as(u8, 4) else 0) | (if (@backingInt(dst) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(src)))) << 3) | @as(u8, @as(u3, @truncate(@backingInt(dst))));
        try p.emitRawSlice(&.{ rex, 0x11, modrm });
    }

    /// `dst += sign_extend(imm8) + CF` (64-bit).
    pub fn adcRegImm8(self: *CheckedAsm, dst: Reg, imm: i8) !void {
        const p = self.impl();
        std.debug.assert(p.eflags_valid);
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        const rex: u8 = 0x48 | (if (@backingInt(dst) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xD0 | @as(u8, @as(u3, @truncate(@backingInt(dst))));
        try p.emitRawSlice(&.{ rex, 0x83, modrm, @bitCast(imm) });
    }

    pub fn shlRegCl(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.shlRegCl(reg);
    }

    pub fn shrRegCl(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.shrRegCl(reg);
    }

    pub fn sarRegCl(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.sarRegCl(reg);
    }

    pub fn shlRegImm8(self: *CheckedAsm, reg: Reg, imm: u8) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.shlRegImm8(reg, imm);
    }

    pub fn shrRegImm8(self: *CheckedAsm, reg: Reg, imm: u8) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.shrRegImm8(reg, imm);
    }

    pub fn sarRegImm8(self: *CheckedAsm, reg: Reg, imm: u8) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.sarRegImm8(reg, imm);
    }

    pub fn bsrRegReg32(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        const r_hi: u8 = if (@backingInt(dst) >= 8) 4 else 0;
        const b_hi: u8 = if (@backingInt(src) >= 8) 1 else 0;
        if (r_hi != 0 or b_hi != 0) try p.emitRawByte(0x40 | r_hi | b_hi);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(dst)))) << 3) | @as(u3, @truncate(@backingInt(src)));
        try p.emitRawSlice(&.{ 0x0F, 0xBD, modrm });
    }

    pub fn bsfRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        const rex: u8 = 0x48 | (if (@backingInt(dst) >= 8) @as(u8, 4) else 0) | (if (@backingInt(src) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(dst)))) << 3) | @as(u3, @truncate(@backingInt(src)));
        try p.emitRawSlice(&.{ rex, 0x0F, 0xBC, modrm });
    }

    pub fn bsrRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst);
        p.eflags_valid = true;
        const rex: u8 = 0x48 | (if (@backingInt(dst) >= 8) @as(u8, 4) else 0) | (if (@backingInt(src) >= 8) @as(u8, 1) else 0);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(dst)))) << 3) | @as(u3, @truncate(@backingInt(src)));
        try p.emitRawSlice(&.{ rex, 0x0F, 0xBD, modrm });
    }

    pub fn addRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.addRegImm32(reg, v);
    }

    pub fn subRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.subRegImm32(reg, v);
    }

    pub fn andRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.andRegImm32(reg, v);
    }

    pub fn testRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        p.eflags_valid = true;
        try p.a.testRegImm32(reg, v);
    }

    pub fn orRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.orRegImm32(reg, v);
    }

    pub fn xorRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        p.eflags_valid = true;
        try p.a.xorRegImm32(reg, v);
    }

    pub fn cmpRegImm32(self: *CheckedAsm, reg: Reg, v: i32) !void {
        const p = self.impl();
        p.eflags_valid = true;
        try p.a.cmpRegImm32(reg, v);
    }

    pub fn cmpByteMemImm(self: *CheckedAsm, base: Reg, disp: i32, v: u8) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.cmpByteMemImm(base, disp, v);
    }

    pub fn cmpQwordMemImm8(self: *CheckedAsm, base: Reg, disp: i32, v: i8) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.cmpQwordMemImm8(base, disp, v);
    }

    pub fn cmpQwordMemImm32(self: *CheckedAsm, base: Reg, disp: i32, v: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.cmpQwordMemImm32(base, disp, v);
    }

    pub fn cmpDwordMemImm(self: *CheckedAsm, base: Reg, disp: i32, v: u32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        p.eflags_valid = true;
        try p.a.cmpDwordMemImm(base, disp, v);
    }

    pub fn setcc(self: *CheckedAsm, cc: Cond, reg: Reg) !void {
        const p = self.impl();
        std.debug.assert(p.eflags_valid);
        try p.onWriteGpr(reg);
        try p.a.setcc(cc, reg);
    }

    // -----------------------------------------------------------------------
    // SSE / FP Instructions
    // -----------------------------------------------------------------------

    pub fn movsdRegRip(self: *CheckedAsm, dst: Reg, k: Label) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.movsdRegRip(dst, k);
    }

    pub fn addsdRegRip(self: *CheckedAsm, dst: Reg, k: Label) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.addsdRegRip(dst, k);
    }

    pub fn subsdRegRip(self: *CheckedAsm, dst: Reg, k: Label) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.subsdRegRip(dst, k);
    }

    pub fn mulsdRegRip(self: *CheckedAsm, dst: Reg, k: Label) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.mulsdRegRip(dst, k);
    }

    pub fn divsdRegRip(self: *CheckedAsm, dst: Reg, k: Label) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.divsdRegRip(dst, k);
    }

    pub fn movapsRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.movapsRegReg(dst, src);
    }

    pub fn movsdRegMem(self: *CheckedAsm, dst: Reg, base: Reg, disp: i32) !void {
        const p = self.impl();
        try p.spillDirtyEphAt(base, disp);
        try p.onWriteXmm(dst);
        try p.a.movsdRegMem(dst, base, disp);
    }

    pub fn movsdMemReg(self: *CheckedAsm, base: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        try p.invalidateEphemeralStack(base, disp);
        try p.a.movsdMemReg(base, disp, src);
    }

    pub fn movsdRegMemSib(self: *CheckedAsm, dst: Reg, base: Reg, index: Reg, disp: i32) !void {
        const p = self.impl();
        if (base == .rbp) try p.spillAllDirtyEph();
        try p.onWriteXmm(dst);
        try p.a.movsdRegMemSib(dst, base, index, disp);
    }

    pub fn movsdMemSibReg(self: *CheckedAsm, base: Reg, index: Reg, disp: i32, src: Reg) !void {
        const p = self.impl();
        if (base == .rbp) {
            try p.spillAllDirtyEph();
            p.clearEphemeral();
        }
        try p.a.movsdMemSibReg(base, index, disp, src);
    }

    pub fn opPinnedXmm(self: *CheckedAsm, idx: u8, op_id: u8, rhs: Reg) !void {
        const p = self.impl();
        const dst = physXmm(idx);
        switch (op_id) {
            0 => try p.a.addsdRegReg(dst, rhs),
            1 => try p.a.subsdRegReg(dst, rhs),
            2 => try p.a.mulsdRegReg(dst, rhs),
            3 => try p.a.divsdRegReg(dst, rhs),
            else => return error.OutOfMemory,
        }
        p.state.xmm[idx].dirty = true;
    }

    pub fn opPinnedGpr(self: *CheckedAsm, idx: u8, op_id: u8, rhs: Reg) !void {
        const p = self.impl();
        const dst = physGpr(idx);
        switch (op_id) {
            0 => try p.a.addRegReg(dst, rhs),
            1 => try p.a.subRegReg(dst, rhs),
            2 => try p.a.imulRegReg(dst, rhs),
            else => return error.OutOfMemory,
        }
        p.state.gpr[idx].dirty = true;
        p.state.gpr[idx].val_tag = .int;
        p.eflags_valid = false;
    }

    pub fn opPinnedGprImm32(self: *CheckedAsm, idx: u8, op_id: u8, imm: i32) !void {
        const p = self.impl();
        const dst = physGpr(idx);
        switch (op_id) {
            0 => if (imm == 1) try p.a.incReg(dst) else try p.a.addRegImm32(dst, imm),
            1 => try p.a.subRegImm32(dst, imm),
            else => return error.OutOfMemory,
        }
        p.state.gpr[idx].dirty = true;
        p.state.gpr[idx].val_tag = .int;
        p.eflags_valid = true;
    }

    pub fn addsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.addsdRegReg(dst, src);
    }

    pub fn subsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.subsdRegReg(dst, src);
    }

    pub fn mulsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.mulsdRegReg(dst, src);
    }

    pub fn divsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.divsdRegReg(dst, src);
    }

    pub fn sqrtsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.sqrtsdRegReg(dst, src);
    }

    pub fn minsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.minsdRegReg(dst, src);
    }

    pub fn maxsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.maxsdRegReg(dst, src);
    }

    pub fn ucomisdRegReg(self: *CheckedAsm, lhs: Reg, rhs: Reg) !void {
        const p = self.impl();
        p.eflags_valid = true;
        try p.a.ucomisdRegReg(lhs, rhs);
    }

    pub fn ucomisdRegRip(self: *CheckedAsm, lhs: Reg, k: Label) !void {
        const p = self.impl();
        p.eflags_valid = true;
        try p.a.ucomisdRegRip(lhs, k);
    }

    /// SSE4.1 `roundsd dst, src, imm8` (`9=floor, 10=ceil, 11=trunc, 8=nearest`).
    pub fn roundsdRegReg(self: *CheckedAsm, dst: Reg, src: Reg, mode: u8) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.emitRawByte(0x66);
        const r_hi: u8 = if (@backingInt(dst) >= 8) 4 else 0;
        const b_hi: u8 = if (@backingInt(src) >= 8) 1 else 0;
        if (r_hi != 0 or b_hi != 0) try p.emitRawByte(0x40 | r_hi | b_hi);
        const modrm: u8 = 0xC0 | (@as(u8, @as(u3, @truncate(@backingInt(dst)))) << 3) | @as(u3, @truncate(@backingInt(src)));
        try p.emitRawSlice(&.{ 0x0F, 0x3A, 0x0B, modrm, mode });
    }

    pub fn cvtsi2sdRegReg(self: *CheckedAsm, dst_xmm: Reg, src_gp: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst_xmm);
        try p.a.xorpdRegReg(dst_xmm, dst_xmm);
        try p.a.cvtsi2sdRegReg(dst_xmm, src_gp);
    }

    pub fn cvttsd2siRegReg(self: *CheckedAsm, dst_gp: Reg, src_xmm: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst_gp);
        try p.a.cvttsd2siRegReg(dst_gp, src_xmm);
    }

    pub fn movqXmmReg(self: *CheckedAsm, dst_xmm: Reg, src_gp: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst_xmm);
        try p.a.movqXmmReg(dst_xmm, src_gp);
    }

    pub fn movqRegXmm(self: *CheckedAsm, dst_gp: Reg, src_xmm: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(dst_gp);
        try p.a.movqRegXmm(dst_gp, src_xmm);
    }

    pub fn xorpdRegReg(self: *CheckedAsm, dst: Reg, src: Reg) !void {
        const p = self.impl();
        try p.onWriteXmm(dst);
        try p.a.xorpdRegReg(dst, src);
    }

    pub fn vzeroupper(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        try p.emitRawSlice(&.{ 0xC5, 0xF8, 0x77 });
    }

    // -----------------------------------------------------------------------
    // Stack / Calls / Syscalls / String Ops
    // -----------------------------------------------------------------------

    pub fn push(self: *CheckedAsm, reg: Reg) !void {
        try self.impl().a.push(reg);
    }

    pub fn pop(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try p.onWriteGpr(reg);
        try p.a.pop(reg);
    }

    pub fn callLabel(self: *CheckedAsm, target: Label) !void {
        const p = self.impl();
        try self.evictCallerSaved();
        try cli_print_rt.call(&p.a, target);
    }

    pub fn callLabelPreserveXmm8To11(self: *CheckedAsm, target: Label) !void {
        const p = self.impl();
        try self.evictCallerSavedKeepXmm8To11();
        try cli_print_rt.call(&p.a, target);
    }

    pub fn callReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try self.evictCallerSaved();
        try p.a.callReg(reg);
    }

    pub fn jmpReg(self: *CheckedAsm, reg: Reg) !void {
        const p = self.impl();
        try self.flushAll();
        try p.a.jmpReg(reg);
        p.reachable = false;
        p.eflags_valid = false;
    }

    pub fn ret(self: *CheckedAsm) !void {
        const p = self.impl();
        try self.flushAll();
        try p.a.ret();
        p.reachable = false;
        p.eflags_valid = false;
    }

    /// Traps with SIGILL: a state the proofs rule out.
    pub fn ud2(self: *CheckedAsm) !void {
        const p = self.impl();
        try self.flushAll();
        try p.emitRawSlice(&.{ 0x0F, 0x0B });
        p.reachable = false;
    }

    pub fn syscall(self: *CheckedAsm) !void {
        const p = self.impl();
        try self.flushDirty();
        p.clearEphemeral();
        p.eflags_valid = false;
        try p.emitRawSlice(&.{ 0x0F, 0x05 });
    }

    pub fn repStosq(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        try p.emitRawSlice(&.{ 0xF3, 0x48, 0xAB });
    }

    pub fn repMovsq(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        try p.emitRawSlice(&.{ 0xF3, 0x48, 0xA5 });
    }

    pub fn repMovsb(self: *CheckedAsm) !void {
        const p = self.impl();
        try p.spillAllDirtyEph();
        p.clearEphemeral();
        try p.emitRawSlice(&.{ 0xF3, 0xA4 });
    }

    // -----------------------------------------------------------------------
    // VEX / AVX2 Controlled Bridge (used ONLY by Stratum 5 `u_avx2.zig`)
    // -----------------------------------------------------------------------

    pub fn emitVexBytes(self: *CheckedAsm, bytes: []const u8, dst_xmm: ?Reg) !void {
        if (bytes.len < 3 or (bytes[0] != 0xC4 and bytes[0] != 0xC5)) return error.InvalidVexEncoding;
        const p = self.impl();
        if (dst_xmm) |r| try p.onWriteXmm(r);
        try p.emitRawSlice(bytes);
    }

    pub fn emitVexBytesWriteGpr(self: *CheckedAsm, bytes: []const u8, dst_gpr: Reg) !void {
        if (bytes.len < 3 or (bytes[0] != 0xC4 and bytes[0] != 0xC5)) return error.InvalidVexEncoding;
        const p = self.impl();
        try p.onWriteGpr(dst_gpr);
        try p.emitRawSlice(bytes);
    }

    /// `cmp dword ptr [base + index*1 + disp], imm32` (for 4-byte `.boxed9` tag checks).
    pub fn cmpDwordSib1Imm32(self: *CheckedAsm, base: Reg, index: Reg, disp: i32, imm: u32) !void {
        const b: u4 = @backingInt(base);
        const x: u4 = @backingInt(index);
        const b_lo: u3 = @truncate(b);
        const x_lo: u3 = @truncate(x);
        if (x == 4) return error.InvalidSibIndex;
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        const rex: u8 = 0x40 | (if (x >= 8) @as(u8, 0x02) else 0) | (if (b >= 8) @as(u8, 0x01) else 0);
        if (rex != 0x40) {
            buf[n] = rex;
            n += 1;
        }
        buf[n] = 0x81; // cmp r/m32, imm32 (/7)
        n += 1;
        const sib: u8 = (@as(u8, x_lo) << 3) | b_lo;
        const force_disp = (b_lo == 5);
        if (disp == 0 and !force_disp) {
            buf[n] = 0x3C; // mod=00, reg=7, rm=4(SIB)
            n += 1;
            buf[n] = sib;
            n += 1;
        } else if (disp >= -128 and disp <= 127) {
            buf[n] = 0x7C; // mod=01, reg=7, rm=4(SIB)
            n += 1;
            buf[n] = sib;
            n += 1;
            buf[n] = @bitCast(@as(i8, @intCast(disp)));
            n += 1;
        } else {
            buf[n] = 0xBC; // mod=10, reg=7, rm=4(SIB)
            n += 1;
            buf[n] = sib;
            n += 1;
            std.mem.writeInt(i32, buf[n..][0..4], disp, .little);
            n += 4;
        }
        std.mem.writeInt(u32, buf[n..][0..4], imm, .little);
        n += 4;
        const p = self.impl();
        p.eflags_valid = true;
        try p.emitRawSlice(buf[0..n]);
    }

    /// `mov dword ptr [base + index*1 + disp], imm32` (for 4-byte `.boxed9` tag stores).
    pub fn movDwordSib1Imm32(self: *CheckedAsm, base: Reg, index: Reg, disp: i32, imm: u32) !void {
        const b: u4 = @backingInt(base);
        const x: u4 = @backingInt(index);
        const b_lo: u3 = @truncate(b);
        const x_lo: u3 = @truncate(x);
        if (x == 4) return error.InvalidSibIndex;
        var buf: [16]u8 = undefined;
        var n: usize = 0;
        const rex: u8 = 0x40 | (if (x >= 8) @as(u8, 0x02) else 0) | (if (b >= 8) @as(u8, 0x01) else 0);
        if (rex != 0x40) {
            buf[n] = rex;
            n += 1;
        }
        buf[n] = 0xC7; // mov r/m32, imm32 (/0)
        n += 1;
        const sib: u8 = (@as(u8, x_lo) << 3) | b_lo;
        const force_disp = (b_lo == 5);
        if (disp == 0 and !force_disp) {
            buf[n] = 0x04;
            n += 1;
            buf[n] = sib;
            n += 1;
        } else if (disp >= -128 and disp <= 127) {
            buf[n] = 0x44;
            n += 1;
            buf[n] = sib;
            n += 1;
            buf[n] = @bitCast(@as(i8, @intCast(disp)));
            n += 1;
        } else {
            buf[n] = 0x84;
            n += 1;
            buf[n] = sib;
            n += 1;
            std.mem.writeInt(i32, buf[n..][0..4], disp, .little);
            n += 4;
        }
        std.mem.writeInt(u32, buf[n..][0..4], imm, .little);
        n += 4;
        try self.impl().emitRawSlice(buf[0..n]);
    }

    // -----------------------------------------------------------------------
    // Read-Only Data Pool Emission (`.rodata` tables, strings, schemas)
    // -----------------------------------------------------------------------

    pub fn emitAlign(self: *CheckedAsm, alignment: usize) !void {
        const p = self.impl();
        if (alignment <= 1) return;
        const rem = p.a.code.items.len % alignment;
        if (rem != 0) {
            const pad = alignment - rem;
            var k: usize = 0;
            while (k < pad) : (k += 1) try p.emitRawByte(0);
        }
    }

    pub fn emitDataU8(self: *CheckedAsm, v: u8) !void {
        try self.impl().emitRawByte(v);
    }

    pub fn emitDataU32(self: *CheckedAsm, v: u32) !void {
        try self.impl().emitRawU32(v);
    }

    pub fn emitDataU64(self: *CheckedAsm, v: u64) !void {
        try self.impl().emitRawU64(v);
    }

    pub fn emitDataBytes(self: *CheckedAsm, bytes: []const u8) !void {
        try self.impl().emitRawSlice(bytes);
    }

    // -----------------------------------------------------------------------
    // Closed Named Phase 1 Leaf Adapters (sole owner of `elf.alignLeaf` & leaves)
    // -----------------------------------------------------------------------

    pub fn alignLeaf64(self: *CheckedAsm) !void {
        try self.flushAll();
        try elf.alignLeaf(&self.impl().a);
    }

    pub fn initPrintLabels(self: *CheckedAsm) !PrintLabels {
        return cli_print_rt.Labels.init(&self.impl().a);
    }

    pub fn emitArgvUtf8Prelude(self: *CheckedAsm) !void {
        try self.flushAll();
        try cli_startup.emitArgvUtf8Prelude(&self.impl().a);
    }

    pub fn emitPrintStart(self: *CheckedAsm) !void {
        try self.flushAll();
        try cli_print_rt.start(&self.impl().a);
    }

    pub fn emitPrintRt(self: *CheckedAsm, labels: PrintLabels, kinds: PrintKinds) !void {
        try self.flushAll();
        const p = self.impl();
        // Bind `os_write` here; caller binds `labels.exit` to `HostError` fault handler.
        p.a.bind(labels.os_write);
        try p.a.movRegImm32(.rax, 1);
        try p.a.movRegImm32(.rdi, 1);
        try cli_print_rt.raw(&p.a, &.{ 0x0f, 0x05 });
        try p.a.ret();
        try cli_print_rt.renderers(&p.a, labels, kinds);
    }

    pub fn emitNumberParse(self: *CheckedAsm, plain: bool) !void {
        try self.flushAll();
        try cli_number_parse.emit(&self.impl().a, plain);
    }

    pub fn emitArithMod(self: *CheckedAsm) !void {
        try self.flushAll();
        try cli_arith_mod.emit(&self.impl().a);
    }

    pub fn initDenseLabels(self: *CheckedAsm) !DenseLabels {
        return dense_alloc.Labels.init(&self.impl().a);
    }

    pub fn emitDenseAlloc(self: *CheckedAsm, labels: DenseLabels) !void {
        try self.flushAll();
        try labels.emit(&self.impl().a);
    }
};

// ---------------------------------------------------------------------------
// Shared Pure-Data Label & Traceback Tables (used across Stratum 6 with ZERO
// horizontal imports between Stratum 6 emitters!)
// ---------------------------------------------------------------------------

pub const CallSiteRecord = struct {
    ret_label: Label,
    line: u32,
    caller_func_id: u32,
    callee_name: ?[]const u8 = null,
};

pub const InlineRetChain = struct {
    labels: [8]Label = undefined,
    len: u8 = 0,

    pub fn eql(a: InlineRetChain, b: InlineRetChain) bool {
        if (a.len != b.len) return false;
        for (0..a.len) |i| {
            if (!std.meta.eql(a.labels[i], b.labels[i])) return false;
        }
        return true;
    }
};

pub const FaultStub = struct {
    label: Label,
    msg: []const u8,
    line: u32,
    func_id: u32,
    inline_ret: InlineRetChain = .{},
};

pub const DynTypeFaultStub = struct {
    label: Label,
    prefix: []const u8,
    suffix: []const u8,
    line: u32,
    func_id: u32,
    inline_ret: InlineRetChain = .{},
};

pub const BadArgFaultStub = struct {
    label: Label,
    fn_name: []const u8,
    expected: []const u8,
    line: u32,
    func_id: u32,
    is_method: bool = false,
    inline_ret: InlineRetChain = .{},
};

pub const CmpFaultStub = struct {
    label: Label,
    line: u32,
    func_id: u32,
    inline_ret: InlineRetChain = .{},
};

pub const RtLabels = struct {
    mem: std.mem.Allocator,
    print: PrintLabels,
    dense_alloc: DenseLabels,

    // Lifecycle & memory
    cleanup_all: Label,
    exit_ok: Label,
    arena_alloc: Label,
    dyn_mmap: Label,
    dyn_mremap: Label,
    dyn_munmap: Label,
    buf_alloc: Label,
    buf_free: Label,
    tbl_drop: Label,
    tbl_drop_children: Label,
    ensure_all_res: Label,
    prep_all_res_args: Label,

    // Containers
    tbl_new: Label,
    tbl_get: Label,
    tbl_set: Label,
    tbl_len: Label,
    tbl_promote_dyn: Label,
    dense_reserve: Label,
    bool_fill_1bit: Label,
    bool_fill_2bit: Label,
    bool_fill_1byte: Label,
    bool_stride_1bit: Label,
    bool_stride_2bit: Label,
    bool_zero_avx2: Label,
    arg_get: Label,

    // Numeric / math / ops
    pow_f64: Label,
    pow_f64_end: Label,
    fmod_f64: Label,
    c_fmod_f64: Label,
    floordiv_f64: Label,
    arith_mod_leaf: Label,
    num_parse_leaf: Label,
    poly_arith: Label,
    poly_cmp: Label,
    recip_init_rt: Label,
    fdiv_cached_rt: Label,
    recip_store_rt: Label,
    vec_fdiv_mod_rt: Label,
    ro_iota0123: Label,
    ro_f64_signbit: Label,

    // Strings / print / builtins
    str_eq: Label,
    str_cmp: Label,
    print_val: Label,
    print_flush: Label,
    print_tab: Label,
    print_nl: Label,
    builtin_print: Label,
    builtin_tonumber: Label,
    builtin_type: Label,

    // Faults & traceback
    fault_common: Label,
    fault_located: Label,
    fault_dyn_type: Label,
    fault_bad_arg: Label,
    fault_bad_cmp: Label,
    fault_stack_overflow: Label,
    path_label: Label,
    schema_table_label: Label,
    func_meta_table_label: Label,
    callsite_table_label: Label,

    // Static string objects for type names
    str_nil: Label,
    str_number: Label,
    str_boolean: Label,
    str_string: Label,
    str_table: Label,
    str_function: Label,
    str_true: Label,
    str_false: Label,

    // Per-program arrays
    func_labels: []Label,
    func_direct_labels: []Label,
    func_direct_abi: []const DirectAbiEntry = &.{},
    cur_needs_all_res: bool = true,
    cur_direct_ret_kind: u8 = 0,
    cur_direct_ret_tag: cfg.ValTag = .nil,
    cur_bounded_stack: bool = false,
    cur_saved_callee_mask: u4 = 0xF,
    str_labels: []Label,
    schema_labels: []Label,
    call_sites: std.ArrayList(CallSiteRecord) = .empty,
    syn_ret_tokens: std.ArrayList(Label) = .empty,
    fault_stubs: std.ArrayList(FaultStub) = .empty,
    inline_caller_chain: InlineRetChain = .{},
    dyn_type_fault_stubs: std.ArrayList(DynTypeFaultStub) = .empty,
    bad_arg_fault_stubs: std.ArrayList(BadArgFaultStub) = .empty,
    cmp_fault_stubs: std.ArrayList(CmpFaultStub) = .empty,

    // Active preheader-guarded fast hoisted loop state (cleared immediately after fast loop body)
    hoisted_fast_active: bool = false,
    hoisted_fast_no_ovf_latch_pc: ?u32 = null,
    hoisted_ptr_gpr: [16]?u8 = @splat(null),
    hoisted_carried_phys: [16]?u8 = @splat(null),

    // Active loop-invariant pinned f64 constants (read-only XMMs loaded in loop preheader)
    hoisted_f64_count: u8 = 0,
    hoisted_f64_consts: [4]HoistedF64Slot = @splat(.{}),

    // Active multi-object closed-record scalar field promotion (GPR + XMM) for the current innermost loop
    promoted_count: u8 = 0,
    promoted_fields: [8]PromotedFieldSlot = @splat(.{}),

    // Active mutable upvalue cell promotion (GPR + XMM) for the current innermost loop
    promoted_upval_count: u8 = 0,
    promoted_upvals: [4]PromotedUpvalSlot = @splat(.{}),

    // Cumulative physical pin masks held by enclosing callers across nested `emitInlinedLeafTarget` calls
    inlined_blocked_gpr: u8 = 0,
    inlined_blocked_xmm: u8 = 0,

    pub const HoistedF64Slot = struct {
        fbits: u64 = 0,
        phys_idx: u8 = 0,
    };

    pub fn findHoistedF64Const(self: *const RtLabels, fbits: u64) ?Reg {
        for (self.hoisted_f64_consts[0..self.hoisted_f64_count]) |hc| {
            if (hc.fbits == fbits) return physXmm(hc.phys_idx);
        }
        return null;
    }

    pub const DirectAbiEntry = struct {
        enabled: bool = false,
        has_std_adapter: bool = false,
        has_upvals: bool = false,
        preserves_xmm8_to_11: bool = false,
        /// 0=tagged (rax,rdx), 1=float1 (xmm0), 2=float2 (xmm0,xmm1), 3=single_tag_gpr (rax).
        ret_kind: u8 = 0,
        ret_tag: cfg.ValTag = .nil,
        param_count: u8 = 0,
        /// 0=dyn_gpr (2 GPRs), 1=unboxed_f64 (1 XMM), 2=single_tag_gpr (1 GPR).
        param_kind: [6]u8 = @splat(0),
    };

    pub const PromotedUpvalSlot = struct {
        uv_idx: u16 = 0,
        phys_idx: u8 = 0,
        is_xmm: bool = false,
        val_tag: cfg.ValTag = .int,
    };

    pub fn findPromotedUpval(self: *const RtLabels, uv_idx: u16) ?PromotedUpvalSlot {
        for (self.promoted_upvals[0..self.promoted_upval_count]) |pu| {
            if (pu.uv_idx == uv_idx) return pu;
        }
        return null;
    }

    pub const PromotedFieldSlot = struct {
        sites: u64 = 0,
        schema_id: u32 = 0,
        field_idx: u32 = 0,
        phys_idx: u8 = 0,
        is_xmm: bool = false,
        val_tag: cfg.ValTag = .int,
    };

    pub fn findPromotedField(
        self: *const RtLabels,
        lhs_sites: u64,
        lhs_pure_table: bool,
        lhs_sites_overflow: bool,
        schema_id: ?u32,
        field_idx: ?u32,
    ) ?PromotedFieldSlot {
        if (self.promoted_count == 0) return null;
        if (!lhs_pure_table or lhs_sites_overflow or lhs_sites == 0) return null;
        const sc_id = schema_id orelse return null;
        const fi = field_idx orelse return null;
        for (self.promoted_fields[0..self.promoted_count]) |pf| {
            if (pf.sites == lhs_sites and pf.schema_id == sc_id and pf.field_idx == fi) return pf;
        }
        return null;
    }

    pub fn init(
        mem: std.mem.Allocator,
        a: *CheckedAsm,
        num_funcs: usize,
        num_strings: usize,
        num_schemas: usize,
    ) !RtLabels {
        const func_labels = try mem.alloc(Label, num_funcs);
        for (func_labels) |*l| l.* = try a.label();
        const func_direct_labels = try mem.alloc(Label, num_funcs);
        for (func_direct_labels) |*l| l.* = try a.label();
        const str_labels = try mem.alloc(Label, num_strings);
        for (str_labels) |*l| l.* = try a.label();
        const schema_labels = try mem.alloc(Label, num_schemas);
        for (schema_labels) |*l| l.* = try a.label();

        return .{
            .mem = mem,
            .print = try a.initPrintLabels(),
            .dense_alloc = try a.initDenseLabels(),
            .cleanup_all = try a.label(),
            .exit_ok = try a.label(),
            .arena_alloc = try a.label(),
            .dyn_mmap = try a.label(),
            .dyn_mremap = try a.label(),
            .dyn_munmap = try a.label(),
            .buf_alloc = try a.label(),
            .buf_free = try a.label(),
            .tbl_drop = try a.label(),
            .tbl_drop_children = try a.label(),
            .ensure_all_res = try a.label(),
            .prep_all_res_args = try a.label(),
            .tbl_new = try a.label(),
            .tbl_get = try a.label(),
            .tbl_set = try a.label(),
            .tbl_len = try a.label(),
            .tbl_promote_dyn = try a.label(),
            .dense_reserve = try a.label(),
            .bool_fill_1bit = try a.label(),
            .bool_fill_2bit = try a.label(),
            .bool_fill_1byte = try a.label(),
            .bool_stride_1bit = try a.label(),
            .bool_stride_2bit = try a.label(),
            .bool_zero_avx2 = try a.label(),
            .arg_get = try a.label(),
            .pow_f64 = try a.label(),
            .pow_f64_end = try a.label(),
            .fmod_f64 = try a.label(),
            .c_fmod_f64 = try a.label(),
            .floordiv_f64 = try a.label(),
            .arith_mod_leaf = try a.label(),
            .num_parse_leaf = try a.label(),
            .poly_arith = try a.label(),
            .poly_cmp = try a.label(),
            .recip_init_rt = try a.label(),
            .fdiv_cached_rt = try a.label(),
            .recip_store_rt = try a.label(),
            .vec_fdiv_mod_rt = try a.label(),
            .ro_iota0123 = try a.label(),
            .ro_f64_signbit = try a.label(),
            .str_eq = try a.label(),
            .str_cmp = try a.label(),
            .print_val = try a.label(),
            .print_flush = try a.label(),
            .print_tab = try a.label(),
            .print_nl = try a.label(),
            .builtin_print = try a.label(),
            .builtin_tonumber = try a.label(),
            .builtin_type = try a.label(),
            .fault_common = try a.label(),
            .fault_located = try a.label(),
            .fault_dyn_type = try a.label(),
            .fault_bad_arg = try a.label(),
            .fault_bad_cmp = try a.label(),
            .fault_stack_overflow = try a.label(),
            .path_label = try a.label(),
            .schema_table_label = try a.label(),
            .func_meta_table_label = try a.label(),
            .callsite_table_label = try a.label(),
            .str_nil = try a.label(),
            .str_number = try a.label(),
            .str_boolean = try a.label(),
            .str_string = try a.label(),
            .str_table = try a.label(),
            .str_function = try a.label(),
            .str_true = try a.label(),
            .str_false = try a.label(),
            .func_labels = func_labels,
            .func_direct_labels = func_direct_labels,
            .str_labels = str_labels,
            .schema_labels = schema_labels,
        };
    }

    pub fn addFaultStub(self: *RtLabels, a: *CheckedAsm, msg: []const u8, line: u32, func_id: u32) !Label {
        const irc = self.inline_caller_chain;
        for (self.fault_stubs.items) |it| {
            if (it.line == line and it.func_id == func_id and it.inline_ret.eql(irc) and std.mem.eql(u8, it.msg, msg)) {
                return it.label;
            }
        }
        const lbl = try a.label();
        try self.fault_stubs.append(self.mem, .{
            .label = lbl,
            .msg = msg,
            .line = line,
            .func_id = func_id,
            .inline_ret = irc,
        });
        return lbl;
    }

    pub fn addDynTypeFaultStub(
        self: *RtLabels,
        a: *CheckedAsm,
        prefix: []const u8,
        suffix: []const u8,
        line: u32,
        func_id: u32,
    ) !Label {
        const irc = self.inline_caller_chain;
        for (self.dyn_type_fault_stubs.items) |it| {
            if (it.line == line and it.func_id == func_id and it.inline_ret.eql(irc) and
                std.mem.eql(u8, it.prefix, prefix) and std.mem.eql(u8, it.suffix, suffix))
            {
                return it.label;
            }
        }
        const lbl = try a.label();
        try self.dyn_type_fault_stubs.append(self.mem, .{
            .label = lbl,
            .prefix = prefix,
            .suffix = suffix,
            .line = line,
            .func_id = func_id,
            .inline_ret = irc,
        });
        return lbl;
    }

    pub fn addBadArgFaultStub(
        self: *RtLabels,
        a: *CheckedAsm,
        fn_name: []const u8,
        expected: []const u8,
        line: u32,
        func_id: u32,
    ) !Label {
        return self.addBadArgFaultStubEx(a, fn_name, expected, line, func_id, false);
    }

    pub fn addBadArgFaultStubEx(
        self: *RtLabels,
        a: *CheckedAsm,
        fn_name: []const u8,
        expected: []const u8,
        line: u32,
        func_id: u32,
        is_method: bool,
    ) !Label {
        const irc = self.inline_caller_chain;
        for (self.bad_arg_fault_stubs.items) |it| {
            if (it.line == line and it.func_id == func_id and it.is_method == is_method and
                it.inline_ret.eql(irc) and
                std.mem.eql(u8, it.fn_name, fn_name) and std.mem.eql(u8, it.expected, expected))
            {
                return it.label;
            }
        }
        const lbl = try a.label();
        try self.bad_arg_fault_stubs.append(self.mem, .{
            .label = lbl,
            .fn_name = fn_name,
            .expected = expected,
            .line = line,
            .func_id = func_id,
            .is_method = is_method,
            .inline_ret = irc,
        });
        return lbl;
    }

    pub fn addCmpFaultStub(self: *RtLabels, a: *CheckedAsm, line: u32, func_id: u32) !Label {
        const irc = self.inline_caller_chain;
        for (self.cmp_fault_stubs.items) |it| {
            if (it.line == line and it.func_id == func_id and it.inline_ret.eql(irc)) return it.label;
        }
        const lbl = try a.label();
        try self.cmp_fault_stubs.append(self.mem, .{
            .label = lbl,
            .line = line,
            .func_id = func_id,
            .inline_ret = irc,
        });
        return lbl;
    }

    pub fn recordCallSite(self: *RtLabels, ret_label: Label, line: u32, caller_func_id: u32, callee_name: ?[]const u8) !void {
        try self.call_sites.append(self.mem, .{
            .ret_label = ret_label,
            .line = line,
            .caller_func_id = caller_func_id,
            .callee_name = callee_name,
        });
    }
};

// ---------------------------------------------------------------------------
// Unified VM Register Load / Store Helpers (Handles Captured Cells + Pinned
// GPR/XMM Cache + Stack Slots in ONE Place Across All Stratum 6 Emitters!)
// ---------------------------------------------------------------------------

pub fn loadReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    dst_val: Reg,
    dst_tag: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            try a.movqRegXmm(dst_val, physXmm(ploc.phys_idx));
        } else {
            try a.movRegReg(dst_val, physGpr(ploc.phys_idx));
        }
        try a.movRegImm32(dst_tag, @backingInt(ploc.val_tag));
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        // Use dst_tag as temp for cell ptr (dst_val and dst_tag must be distinct!)
        try a.movRegMem(dst_tag, .rbp, fl.cellPtrOff(cidx));
        try a.movRegMem(dst_val, dst_tag, 0);
        try a.movRegMem(dst_tag, dst_tag, 8);
        return;
    }
    if (a.findCachedGpr(r)) |idx| {
        const st = a.snapshot().gpr[idx];
        try a.movRegReg(dst_val, physGpr(idx));
        try a.movRegImm32(dst_tag, @backingInt(st.val_tag));
        return;
    }
    if (a.findCachedXmm(r)) |idx| {
        try a.movqRegXmm(dst_val, physXmm(idx));
        try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.float));
        return;
    }
    const off = fl.regPayloadOff(r);
    const toff = fl.regTagOff(r);
    if (a.implConst().findEphemeralXmmAt(off)) |eidx| {
        try a.movqRegXmm(dst_val, ephemeralXmmReg(eidx));
        try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.float));
        a.impl().consumeDyingRead(r);
        return;
    }
    if (a.implConst().findEphemeralGpr(off)) |k| {
        const entry = a.implConst().eph_gpr[k];
        const src_r: Reg = @fromBackingInt(@as(u4, @intCast(k)));
        if (dst_val != src_r) try a.movRegReg(dst_val, src_r);
        if (entry.has_tag) {
            try a.movRegImm32(dst_tag, @backingInt(entry.val_tag));
        } else {
            if (!a.tagSlotIsRead(r)) return error.PlanInvariantViolation;
            try a.movRegMem(dst_tag, .rbp, toff);
        }
        a.impl().consumeDyingRead(r);
        if (dst_val != src_r) {
            a.impl().recordEphemeralGpr(dst_val, off, toff, r, entry.has_tag, entry.val_tag);
        }
        return;
    }
    if (!a.tagSlotIsRead(r)) return error.PlanInvariantViolation;
    try a.movRegMem(dst_val, .rbp, off);
    try a.movRegMem(dst_tag, .rbp, toff);
    a.impl().consumeDyingRead(r);
    a.impl().recordEphemeralGpr(dst_val, off, toff, r, false, .nil);
}

pub fn loadRegTyped(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    tag_opt: ?cfg.ValTag,
    dst_val: Reg,
    dst_tag: Reg,
) !void {
    if (tag_opt) |t| {
        try loadRegVal(a, f, fl, r, dst_val);
        try a.movRegImm32(dst_tag, @backingInt(t));
        return;
    }
    try loadReg(a, f, fl, r, dst_val, dst_tag);
}

pub fn loadRegVal(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    dst_val: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            try a.movqRegXmm(dst_val, physXmm(ploc.phys_idx));
        } else {
            try a.movRegReg(dst_val, physGpr(ploc.phys_idx));
        }
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        try a.movRegMem(dst_val, .rbp, fl.cellPtrOff(cidx));
        try a.movRegMem(dst_val, dst_val, 0);
        return;
    }
    if (a.findCachedGpr(r)) |idx| {
        try a.movRegReg(dst_val, physGpr(idx));
        return;
    }
    if (a.findCachedXmm(r)) |idx| {
        try a.movqRegXmm(dst_val, physXmm(idx));
        return;
    }
    const off = fl.regPayloadOff(r);
    const toff = fl.regTagOff(r);
    if (a.implConst().findEphemeralXmmAt(off)) |eidx| {
        try a.movqRegXmm(dst_val, ephemeralXmmReg(eidx));
        a.impl().consumeDyingRead(r);
        return;
    }
    const dst_e = a.implConst().eph_gpr[@backingInt(dst_val)];
    if (dst_e.active and dst_e.stack_off == off) {
        a.impl().consumeDyingRead(r);
        return;
    }
    if (a.implConst().findEphemeralGpr(off)) |k| {
        const entry = a.implConst().eph_gpr[k];
        const src_r: Reg = @fromBackingInt(@as(u4, @intCast(k)));
        if (dst_val != src_r) try a.movRegReg(dst_val, src_r);
        a.impl().consumeDyingRead(r);
        if (dst_val != src_r) {
            a.impl().recordEphemeralGpr(dst_val, off, toff, r, entry.has_tag, entry.val_tag);
        }
        return;
    }
    try a.movRegMem(dst_val, .rbp, off);
    a.impl().consumeDyingRead(r);
    a.impl().recordEphemeralGpr(dst_val, off, toff, r, false, .nil);
}

pub fn loadRegF64(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    dst_xmm: Reg,
    scratch: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            if (dst_xmm != physXmm(ploc.phys_idx)) try a.movapsRegReg(dst_xmm, physXmm(ploc.phys_idx));
        } else {
            try a.movqXmmReg(dst_xmm, physGpr(ploc.phys_idx));
        }
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        try a.movRegMem(scratch, .rbp, fl.cellPtrOff(cidx));
        try a.movsdRegMem(dst_xmm, scratch, 0);
        return;
    }
    if (a.findCachedXmm(r)) |idx| {
        if (dst_xmm != physXmm(idx)) try a.movapsRegReg(dst_xmm, physXmm(idx));
        return;
    }
    if (a.findCachedGpr(r)) |idx| {
        try a.movqXmmReg(dst_xmm, physGpr(idx));
        return;
    }
    const off = fl.regPayloadOff(r);
    if (a.implConst().findEphemeralXmmAt(off)) |eidx| {
        const ereg = ephemeralXmmReg(eidx);
        if (dst_xmm != ereg) try a.movapsRegReg(dst_xmm, ereg);
        a.impl().consumeDyingRead(r);
        return;
    }
    if (a.implConst().findEphemeralGpr(off)) |k| {
        const src_r: Reg = @fromBackingInt(@as(u4, @intCast(k)));
        try a.movqXmmReg(dst_xmm, src_r);
        a.impl().consumeDyingRead(r);
        return;
    }
    try a.movsdRegMem(dst_xmm, .rbp, off);
    a.impl().consumeDyingRead(r);
}

pub fn storeReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    src_val: Reg,
    src_tag: Reg,
    scratch: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            try a.movqXmmReg(physXmm(ploc.phys_idx), src_val);
        } else {
            if (physGpr(ploc.phys_idx) != src_val) try a.movRegReg(physGpr(ploc.phys_idx), src_val);
        }
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        try a.movRegMem(scratch, .rbp, fl.cellPtrOff(cidx));
        try a.movMemReg(scratch, 0, src_val);
        try a.movMemReg(scratch, 8, src_tag);
        return;
    }
    const p = a.impl();
    const off = fl.regPayloadOff(r);
    const toff = fl.regTagOff(r);
    p.invalidateEphemeralReg(r);
    p.discardEphAt(off);
    if (a.findCachedGpr(r)) |idx| {
        try p.a.movRegReg(physGpr(idx), src_val);
        p.state.gpr[idx].dirty = false; // also write to stack since tag is dynamic
        try a.movMemReg(.rbp, off, src_val);
        if (p.tagSlotIsRead(r)) try a.movMemReg(.rbp, toff, src_tag);
        return;
    }
    if (a.findCachedXmm(r)) |idx| {
        try p.a.movqXmmReg(physXmm(idx), src_val);
        p.state.xmm[idx].dirty = false;
        try a.movMemReg(.rbp, off, src_val);
        if (p.tagSlotIsRead(r)) try a.movMemReg(.rbp, toff, src_tag);
        return;
    }
    try a.movMemReg(.rbp, off, src_val);
    if (p.tagSlotIsRead(r)) try a.movMemReg(.rbp, toff, src_tag);
    // Only record clean alias if `src_val` is not already holding another dirty register.
    if (!p.eph_gpr[@backingInt(src_val)].active or !p.eph_gpr[@backingInt(src_val)].dirty) {
        p.recordEphemeralGpr(src_val, off, toff, r, false, .nil);
    }
}

pub fn storeRegTagged(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    src_val: Reg,
    tag: cfg.ValTag,
    scratch: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            try a.movqXmmReg(physXmm(ploc.phys_idx), src_val);
        } else {
            if (physGpr(ploc.phys_idx) != src_val) try a.movRegReg(physGpr(ploc.phys_idx), src_val);
        }
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        try a.movRegMem(scratch, .rbp, fl.cellPtrOff(cidx));
        try a.movMemReg(scratch, 0, src_val);
        try a.movMemImm32(scratch, 8, @backingInt(tag));
        return;
    }
    const p = a.impl();
    const off = fl.regPayloadOff(r);
    const toff = fl.regTagOff(r);
    p.invalidateEphemeralReg(r);
    if (a.findCachedGpr(r)) |idx| {
        p.discardEphAt(off);
        if (physGpr(idx) != src_val) try p.a.movRegReg(physGpr(idx), src_val);
        p.state.gpr[idx].dirty = true;
        p.state.gpr[idx].val_tag = tag;
        return;
    }
    if (a.findCachedXmm(r)) |idx| {
        p.discardEphAt(off);
        if (tag == .float) {
            try p.a.movqXmmReg(physXmm(idx), src_val);
            p.state.xmm[idx].dirty = true;
            return;
        }
        p.state.xmm[idx] = .{};
    }
    if (p.lazy_eph and isScratchEphGpr(src_val)) {
        const src_idx: usize = @backingInt(src_val);
        if (p.eph_gpr[src_idx].active and p.eph_gpr[src_idx].dirty and p.eph_gpr[src_idx].stack_off != off) {
            try p.spillDirtyEphSlot(src_idx);
        }
        p.discardEphAt(off);
        p.eph_gpr[src_idx] = .{
            .active = true,
            .dirty = true,
            .vm_reg = r,
            .stack_off = off,
            .tag_off = toff,
            .has_tag = true,
            .val_tag = tag,
        };
        return;
    }
    p.discardEphAt(off);
    try a.movMemReg(.rbp, off, src_val);
    if (p.tagSlotIsRead(r)) try a.movMemImm32(.rbp, toff, @backingInt(tag));
    if (!p.eph_gpr[@backingInt(src_val)].active or !p.eph_gpr[@backingInt(src_val)].dirty) {
        p.recordEphemeralGpr(src_val, off, toff, r, true, tag);
    }
}

pub fn moveRegTagged(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst: u16,
    src: u16,
    tag: cfg.ValTag,
    scratch: Reg,
) !void {
    if (dst == src) return;
    if (!f.reg_captured[dst] and !f.reg_captured[src]) {
        if (a.findCachedGpr(dst)) |dst_idx| {
            const p = a.impl();
            const dst_phys = physGpr(dst_idx);
            const dst_off = fl.regPayloadOff(dst);
            if (a.findCachedGpr(src)) |src_idx| {
                const src_phys = physGpr(src_idx);
                p.invalidateEphemeralReg(dst);
                p.discardEphAt(dst_off);
                if (dst_phys != src_phys) try p.a.movRegReg(dst_phys, src_phys);
                p.state.gpr[dst_idx].dirty = true;
                p.state.gpr[dst_idx].val_tag = tag;
                return;
            }
            if (p.findEphemeralGpr(fl.regPayloadOff(src))) |ei| {
                const src_phys: Reg = @fromBackingInt(@intCast(ei));
                p.invalidateEphemeralReg(dst);
                p.discardEphAt(dst_off);
                if (dst_phys != src_phys) try p.a.movRegReg(dst_phys, src_phys);
                p.state.gpr[dst_idx].dirty = true;
                p.state.gpr[dst_idx].val_tag = tag;
                return;
            }
        }
    }
    try loadRegVal(a, f, fl, src, .rax);
    try storeRegTagged(a, f, fl, dst, .rax, tag, scratch);
}

pub fn storeRegF64(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
    src_xmm: Reg,
    scratch: Reg,
) !void {
    if (a.findPromotedLocal(r)) |ploc| {
        if (ploc.is_xmm) {
            if (physXmm(ploc.phys_idx) != src_xmm) try a.movapsRegReg(physXmm(ploc.phys_idx), src_xmm);
        } else {
            try a.movqRegXmm(physGpr(ploc.phys_idx), src_xmm);
        }
        return;
    }
    if (f.reg_captured[r]) {
        const cidx = f.reg_cell_idx[r].?;
        try a.movRegMem(scratch, .rbp, fl.cellPtrOff(cidx));
        try a.movsdMemReg(scratch, 0, src_xmm);
        try a.movMemImm32(scratch, 8, @backingInt(cfg.ValTag.float));
        return;
    }
    const off = fl.regPayloadOff(r);
    a.impl().discardEphAt(off);
    if (a.findCachedGpr(r)) |gidx| {
        a.impl().state.gpr[gidx] = .{};
    }
    if (a.findCachedXmm(r)) |idx| {
        const p = a.impl();
        if (physXmm(idx) != src_xmm) try p.a.movapsRegReg(physXmm(idx), src_xmm);
        p.state.xmm[idx].dirty = true;
        return;
    }
    const p = a.impl();
    const toff = fl.regTagOff(r);
    const slot: u8 = p.findEphemeralXmmAt(off) orelse blk: {
        for (p.eph_xmm, 0..) |e, i| {
            if (!e.active) break :blk @intCast(i);
        }
        for (p.eph_xmm, 0..) |e, i| {
            if (!e.dirty) break :blk @intCast(i);
        }
        const s = p.eph_next & 3;
        p.eph_next +%= 1;
        if (p.eph_xmm[s].active and p.eph_xmm[s].dirty) {
            try p.spillDirtyEphXmmSlot(s);
        }
        break :blk s;
    };
    const ereg = ephemeralXmmReg(slot);
    if (ereg != src_xmm) try p.a.movapsRegReg(ereg, src_xmm);
    if (p.lazy_eph) {
        p.eph_xmm[slot] = .{ .active = true, .dirty = true, .vm_reg = r, .stack_off = off, .tag_off = toff };
    } else {
        try a.movsdMemReg(.rbp, off, src_xmm);
        if (p.tagSlotIsRead(r)) try a.movMemImm32(.rbp, toff, @backingInt(cfg.ValTag.float));
        p.eph_xmm[slot] = .{ .active = true, .dirty = false, .vm_reg = r, .stack_off = off, .tag_off = toff };
    }
}

pub fn findRegXmm(
    a: *const CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
) ?Reg {
    if (a.findPromotedLocal(r)) |ploc| {
        return if (ploc.is_xmm) physXmm(ploc.phys_idx) else null;
    }
    if (f.reg_captured[r]) return null;
    if (a.findCachedXmm(r)) |idx| return physXmm(idx);
    if (a.implConst().findEphemeralXmmAt(fl.regPayloadOff(r))) |eidx| return ephemeralXmmReg(eidx);
    return null;
}

pub fn findRegGpr(
    a: *const CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
) ?Reg {
    if (a.findPromotedLocal(r)) |ploc| {
        return if (!ploc.is_xmm) physGpr(ploc.phys_idx) else null;
    }
    if (f.reg_captured[r]) return null;
    if (a.findCachedGpr(r)) |idx| return physGpr(idx);
    if (a.implConst().findEphemeralGpr(fl.regPayloadOff(r))) |k| return @fromBackingInt(@as(u4, @intCast(k)));
    return null;
}

pub fn canReadF64DirectMem(
    a: *const CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    r: u16,
) bool {
    if (f.reg_captured[r]) return false;
    if (a.findCachedXmm(r) != null) return false;
    if (a.findCachedGpr(r) != null) return false;
    const off = fl.regPayloadOff(r);
    if (a.implConst().findEphemeralXmmAt(off) != null) return false;
    if (a.implConst().findEphemeralGpr(off) != null) return false;
    return true;
}

pub const FloatOperand = union(enum) {
    reg: Reg,
    rip: Label,
    mem_rbp: i32,
};

fn isDyingEphXmm(p: *const Impl, op: FloatOperand, vm_opt: ?u16, other_vm: ?u16) ?u8 {
    const r = switch (op) {
        .reg => |rg| rg,
        .rip, .mem_rbp => return null,
    };
    const rn: u4 = @backingInt(r);
    if (rn < 12) return null;
    const slot: u8 = @intCast(rn - 12);
    const vm = vm_opt orelse return null;
    if (vm >= 64) return null;
    if ((p.dying_mask & (@as(u64, 1) << @intCast(vm))) == 0) return null;
    const need: u8 = if (other_vm != null and other_vm.? == vm) 2 else 1;
    if (p.dying_reads[vm] != need) return null;
    if (!p.eph_xmm[slot].active or p.eph_xmm[slot].vm_reg != vm) return null;
    return slot;
}

fn operandIsReg(op: FloatOperand, r: Reg) bool {
    return switch (op) {
        .reg => |rg| rg == r,
        .rip, .mem_rbp => false,
    };
}

/// Emits a pure-float binary op (`op_id`: 0=add, 1=sub, 2=mul, 3=div) directly into `dst_r`'s
/// pinned or lazy-ephemeral XMM register without unnecessary `xmm0`/`xmm1` `movaps` shuffling.
pub fn emitFloatOpToReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    op_id: u8,
    lhs_in: FloatOperand,
    rhs_in: FloatOperand,
    lhs_vm: ?u16,
    rhs_vm: ?u16,
    allow_comm: bool,
) !void {
    const p = a.impl();
    const comm = allow_comm and (op_id == 0 or op_id == 2);
    const dst_off = fl.regPayloadOff(dst_r);
    const dst_toff = fl.regTagOff(dst_r);

    const DstKind = enum { promoted, pinned, eph, scratch };
    var dst_kind: DstKind = .scratch;
    var dst_slot: u8 = 0;
    var dst_reg: Reg = xmm0;

    if (a.findPromotedLocal(dst_r)) |ploc| {
        if (ploc.is_xmm) {
            const preg = physXmm(ploc.phys_idx);
            if (comm or !operandIsReg(rhs_in, preg) or operandIsReg(lhs_in, preg)) {
                dst_kind = .promoted;
                dst_reg = preg;
            }
        }
    } else if (!f.reg_captured[dst_r]) {
        if (a.findCachedXmm(dst_r)) |pidx| {
            const preg = physXmm(pidx);
            // Safe unless non-commutative and `rhs == preg` while `lhs != preg`.
            if (comm or !operandIsReg(rhs_in, preg) or operandIsReg(lhs_in, preg)) {
                dst_kind = .pinned;
                dst_slot = pidx;
                dst_reg = preg;
            }
        } else if (p.lazy_eph) {
            var chosen: ?u8 = null;
            // Prefer 1: reuse dying lhs ephemeral XMM in place (0 movaps!).
            if (isDyingEphXmm(p, lhs_in, lhs_vm, rhs_vm)) |ls| {
                const lr = ephemeralXmmReg(ls);
                if (!operandIsReg(rhs_in, lr) or operandIsReg(lhs_in, lr)) {
                    chosen = ls;
                }
            }
            // Prefer 2: commutative reuse of dying rhs ephemeral XMM in place (0 movaps!).
            if (chosen == null and comm) {
                if (isDyingEphXmm(p, rhs_in, rhs_vm, lhs_vm)) |rs| {
                    chosen = rs;
                }
            }
            // Prefer 3: reuse dst_r's existing ephemeral slot if safe.
            if (chosen == null) {
                if (p.findEphemeralXmmAt(dst_off)) |es| {
                    const er = ephemeralXmmReg(es);
                    if (comm or !operandIsReg(rhs_in, er) or operandIsReg(lhs_in, er)) {
                        chosen = es;
                    }
                }
            }
            // Prefer 4: any inactive ephemeral slot not colliding with lhs/rhs.
            if (chosen == null) {
                for (p.eph_xmm, 0..) |e, i| {
                    const er = ephemeralXmmReg(@intCast(i));
                    if (!e.active and !operandIsReg(lhs_in, er) and !operandIsReg(rhs_in, er)) {
                        chosen = @intCast(i);
                        break;
                    }
                }
            }
            // Prefer 5: any clean ephemeral slot not colliding with lhs/rhs.
            if (chosen == null) {
                for (p.eph_xmm, 0..) |e, i| {
                    const er = ephemeralXmmReg(@intCast(i));
                    if (!e.dirty and !operandIsReg(lhs_in, er) and !operandIsReg(rhs_in, er)) {
                        chosen = @intCast(i);
                        break;
                    }
                }
            }
            // Prefer 6: evict a round-robin slot not colliding with lhs/rhs.
            if (chosen == null) {
                var tries: u8 = 0;
                while (tries < 4) : (tries += 1) {
                    const s = p.eph_next & 3;
                    p.eph_next +%= 1;
                    const er = ephemeralXmmReg(s);
                    if (!operandIsReg(lhs_in, er) and !operandIsReg(rhs_in, er)) {
                        if (p.eph_xmm[s].active and p.eph_xmm[s].dirty and p.eph_xmm[s].stack_off != dst_off) {
                            try p.spillDirtyEphXmmSlot(s);
                        }
                        chosen = s;
                        break;
                    }
                }
            }
            if (chosen) |es| {
                dst_kind = .eph;
                dst_slot = es;
                dst_reg = ephemeralXmmReg(es);
            }
        }
    }

    var lhs = lhs_in;
    var rhs = rhs_in;
    if (comm) {
        if (operandIsReg(rhs, dst_reg)) {
            const tmp = lhs;
            lhs = rhs;
            rhs = tmp;
        } else if (!operandIsReg(lhs, dst_reg) and lhs != .reg and rhs == .reg) {
            const tmp = lhs;
            lhs = rhs;
            rhs = tmp;
        }
    }

    // If writing scratch `xmm0` while `rhs` happens to live in `xmm0`, copy `rhs` to `xmm1` first.
    if (dst_kind == .scratch and operandIsReg(rhs, xmm0) and !operandIsReg(lhs, xmm0)) {
        try p.a.movapsRegReg(xmm1, xmm0);
        rhs = .{ .reg = xmm1 };
    }

    switch (lhs) {
        .reg => |lr| if (lr != dst_reg) try p.a.movapsRegReg(dst_reg, lr),
        .rip => |kl| try p.a.movsdRegRip(dst_reg, kl),
        .mem_rbp => |off| try p.a.movsdRegMem(dst_reg, .rbp, off),
    }

    switch (rhs) {
        .reg => |rr| switch (op_id) {
            0 => try p.a.addsdRegReg(dst_reg, rr),
            1 => try p.a.subsdRegReg(dst_reg, rr),
            2 => try p.a.mulsdRegReg(dst_reg, rr),
            3 => try p.a.divsdRegReg(dst_reg, rr),
            else => return error.OutOfMemory,
        },
        .rip => |kr| switch (op_id) {
            0 => try p.a.addsdRegRip(dst_reg, kr),
            1 => try p.a.subsdRegRip(dst_reg, kr),
            2 => try p.a.mulsdRegRip(dst_reg, kr),
            3 => try p.a.divsdRegRip(dst_reg, kr),
            else => return error.OutOfMemory,
        },
        .mem_rbp => |off| switch (op_id) {
            0 => try p.a.addsdRegMem(dst_reg, .rbp, off),
            1 => try p.a.subsdRegMem(dst_reg, .rbp, off),
            2 => try p.a.mulsdRegMem(dst_reg, .rbp, off),
            3 => try p.a.divsdRegMem(dst_reg, .rbp, off),
            else => return error.OutOfMemory,
        },
    }

    if (lhs_vm) |lv| p.consumeDyingRead(lv);
    if (rhs_vm) |rv| p.consumeDyingRead(rv);

    switch (dst_kind) {
        .promoted => {},
        .pinned => {
            p.discardEphAt(dst_off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            p.state.xmm[dst_slot].dirty = true;
        },
        .eph => {
            p.discardEphAt(dst_off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            p.eph_xmm[dst_slot] = .{
                .active = true,
                .dirty = true,
                .vm_reg = dst_r,
                .stack_off = dst_off,
                .tag_off = dst_toff,
            };
        },
        .scratch => {
            try storeRegF64(a, f, fl, dst_r, xmm0, .r11);
        },
    }
}

/// Loads `f64` from `[base + index*8 + disp]` directly into `dst_r`'s pinned or lazy-ephemeral XMM register.
pub fn storeConstF64(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    bits: u64,
    tmp_gpr: Reg,
) !void {
    const kl = try a.constF64(bits);
    const p = a.impl();
    if (a.findPromotedLocal(dst_r)) |ploc| {
        if (ploc.is_xmm) {
            try p.a.movsdRegRip(physXmm(ploc.phys_idx), kl);
            return;
        }
    }
    if (!f.reg_captured[dst_r]) {
        const off = fl.regPayloadOff(dst_r);
        const toff = fl.regTagOff(dst_r);
        if (a.findCachedXmm(dst_r)) |pidx| {
            p.discardEphAt(off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            try p.a.movsdRegRip(physXmm(pidx), kl);
            p.state.xmm[pidx].dirty = true;
            return;
        }
        if (p.lazy_eph) {
            const slot: u8 = p.findEphemeralXmmAt(off) orelse blk: {
                for (p.eph_xmm, 0..) |e, i| {
                    if (!e.active) break :blk @intCast(i);
                }
                for (p.eph_xmm, 0..) |e, i| {
                    if (!e.dirty) break :blk @intCast(i);
                }
                const s = p.eph_next & 3;
                p.eph_next +%= 1;
                if (p.eph_xmm[s].active and p.eph_xmm[s].dirty) {
                    try p.spillDirtyEphXmmSlot(s);
                }
                break :blk s;
            };
            p.discardEphAt(off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            try p.a.movsdRegRip(ephemeralXmmReg(slot), kl);
            p.eph_xmm[slot] = .{ .active = true, .dirty = true, .vm_reg = dst_r, .stack_off = off, .tag_off = toff };
            return;
        }
    }
    try a.movsdRegRip(xmm0, kl);
    try storeRegF64(a, f, fl, dst_r, xmm0, tmp_gpr);
}

pub fn loadSibF64ToReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    base: Reg,
    index: Reg,
    disp: i32,
) !void {
    const p = a.impl();
    if (base == .rbp) try p.spillAllDirtyEph();
    if (a.findPromotedLocal(dst_r)) |ploc| {
        if (ploc.is_xmm) {
            try p.a.movsdRegMemSib(physXmm(ploc.phys_idx), base, index, disp);
            return;
        }
    }
    if (!f.reg_captured[dst_r]) {
        const off = fl.regPayloadOff(dst_r);
        const toff = fl.regTagOff(dst_r);
        if (a.findCachedXmm(dst_r)) |pidx| {
            p.discardEphAt(off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            try p.a.movsdRegMemSib(physXmm(pidx), base, index, disp);
            p.state.xmm[pidx].dirty = true;
            return;
        }
        if (p.lazy_eph) {
            const slot: u8 = p.findEphemeralXmmAt(off) orelse blk: {
                for (p.eph_xmm, 0..) |e, i| {
                    if (!e.active) break :blk @intCast(i);
                }
                for (p.eph_xmm, 0..) |e, i| {
                    if (!e.dirty) break :blk @intCast(i);
                }
                const s = p.eph_next & 3;
                p.eph_next +%= 1;
                if (p.eph_xmm[s].active and p.eph_xmm[s].dirty) {
                    try p.spillDirtyEphXmmSlot(s);
                }
                break :blk s;
            };
            p.discardEphAt(off);
            if (a.findCachedGpr(dst_r)) |gidx| p.state.gpr[gidx] = .{};
            try p.a.movsdRegMemSib(ephemeralXmmReg(slot), base, index, disp);
            p.eph_xmm[slot] = .{ .active = true, .dirty = true, .vm_reg = dst_r, .stack_off = off, .tag_off = toff };
            return;
        }
    }
    try a.movsdRegMemSib(xmm0, base, index, disp);
    try storeRegF64(a, f, fl, dst_r, xmm0, .r11);
}

/// Loads `i64` from `[base + index*8 + disp]` directly into `dst_r`'s pinned GPR when available.
pub fn loadSibI64ToReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    base: Reg,
    index: Reg,
    disp: i32,
) !void {
    const p = a.impl();
    if (base == .rbp) try p.spillAllDirtyEph();
    if (a.findPromotedLocal(dst_r)) |ploc| {
        if (!ploc.is_xmm) {
            try p.a.loadRegMemSib(physGpr(ploc.phys_idx), base, index, 8, false, disp);
            return;
        }
    }
    if (!f.reg_captured[dst_r]) {
        if (a.findCachedGpr(dst_r)) |pidx| {
            const off = fl.regPayloadOff(dst_r);
            p.invalidateEphemeralReg(dst_r);
            p.discardEphAt(off);
            if (a.findCachedXmm(dst_r)) |xidx| p.state.xmm[xidx] = .{};
            try p.a.loadRegMemSib(physGpr(pidx), base, index, 8, false, disp);
            p.state.gpr[pidx].dirty = true;
            p.state.gpr[pidx].val_tag = .int;
            return;
        }
    }
    try a.loadRegMemSib(.rax, base, index, 8, false, disp);
    try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
}

/// Emits a pure-int reg-reg binary op (`op_id`: 0=add, 1=sub, 2=imul, 3=and, 4=or, 5=xor)
/// directly into `dst_r`'s pinned GPR (or `.rax` without copying `rhs` into `.rcx`).
pub fn emitIntOpToReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    op_id: u8,
    lhs_in: Reg,
    rhs_in: Reg,
    lhs_vm: ?u16,
    rhs_vm: ?u16,
) !void {
    const p = a.impl();
    const comm = (op_id != 1);
    const applyOp = struct {
        fn emit(asm_p: *x64.Assembler, oid: u8, d: Reg, s: Reg) !void {
            switch (oid) {
                0 => try asm_p.addRegReg(d, s),
                1 => try asm_p.subRegReg(d, s),
                2 => try asm_p.imulRegReg(d, s),
                3 => try asm_p.andRegReg(d, s),
                4 => try asm_p.orRegReg(d, s),
                5 => try asm_p.xorRegReg(d, s),
                else => return error.OutOfMemory,
            }
        }
    }.emit;

    const direct_dphys: ?Reg = if (a.findPromotedLocal(dst_r)) |ploc|
        (if (!ploc.is_xmm) physGpr(ploc.phys_idx) else null)
    else if (!f.reg_captured[dst_r])
        (if (a.findCachedGpr(dst_r)) |pidx| physGpr(pidx) else null)
    else
        null;
    const direct_pidx: ?u8 = if (a.findPromotedLocal(dst_r) == null and !f.reg_captured[dst_r]) a.findCachedGpr(dst_r) else null;
    if (direct_dphys) |dphys| {
        if (true) {
            if (dphys == lhs_in) {
                try applyOp(&p.a, op_id, dphys, rhs_in);
                if (lhs_vm) |lv| p.consumeDyingRead(lv);
                if (rhs_vm) |rv| p.consumeDyingRead(rv);
                if (direct_pidx) |pidx| {
                    p.invalidateEphemeralReg(dst_r);
                    p.discardEphAt(fl.regPayloadOff(dst_r));
                    p.state.gpr[pidx].dirty = true;
                    p.state.gpr[pidx].val_tag = .int;
                }
                p.eflags_valid = false;
                return;
            }
            if (comm and dphys == rhs_in) {
                try applyOp(&p.a, op_id, dphys, lhs_in);
                if (lhs_vm) |lv| p.consumeDyingRead(lv);
                if (rhs_vm) |rv| p.consumeDyingRead(rv);
                if (direct_pidx) |pidx| {
                    p.invalidateEphemeralReg(dst_r);
                    p.discardEphAt(fl.regPayloadOff(dst_r));
                    p.state.gpr[pidx].dirty = true;
                    p.state.gpr[pidx].val_tag = .int;
                }
                p.eflags_valid = false;
                return;
            }
            if (dphys != rhs_in) {
                if (op_id == 0 and rhs_in != .rsp) {
                    try p.a.leaRegMemSib(dphys, lhs_in, rhs_in, 1, 0);
                } else {
                    try p.a.movRegReg(dphys, lhs_in);
                    try applyOp(&p.a, op_id, dphys, rhs_in);
                }
                if (lhs_vm) |lv| p.consumeDyingRead(lv);
                if (rhs_vm) |rv| p.consumeDyingRead(rv);
                if (direct_pidx) |pidx| {
                    p.invalidateEphemeralReg(dst_r);
                    p.discardEphAt(fl.regPayloadOff(dst_r));
                    p.state.gpr[pidx].dirty = true;
                    p.state.gpr[pidx].val_tag = .int;
                }
                p.eflags_valid = false;
                return;
            }
        }
    }

    // Compute in `.rax` without unnecessary `mov rhs, rcx`.
    if (lhs_vm) |lv| p.consumeDyingRead(lv);
    if (rhs_vm) |rv| p.consumeDyingRead(rv);
    if (lhs_in == .rax) {
        try p.onWriteGpr(.rax);
        try applyOp(&p.a, op_id, .rax, rhs_in);
        p.eflags_valid = false;
    } else if (comm and rhs_in == .rax) {
        try p.onWriteGpr(.rax);
        try applyOp(&p.a, op_id, .rax, lhs_in);
        p.eflags_valid = false;
    } else if (op_id == 0 and rhs_in != .rsp and rhs_in != .rax) {
        try p.onWriteGpr(.rax);
        try p.a.leaRegMemSib(.rax, lhs_in, rhs_in, 1, 0);
        p.eflags_valid = false;
    } else if (rhs_in != .rax) {
        try a.movRegReg(.rax, lhs_in);
        try p.onWriteGpr(.rax);
        try applyOp(&p.a, op_id, .rax, rhs_in);
        p.eflags_valid = false;
    } else {
        // Non-commutative `sub` where `rhs_in == .rax` and `lhs_in != .rax`.
        const tmp_r: Reg = if (lhs_in == .rcx) .r10 else .rcx;
        try a.movRegReg(tmp_r, .rax);
        try a.movRegReg(.rax, lhs_in);
        try p.onWriteGpr(.rax);
        try applyOp(&p.a, op_id, .rax, tmp_r);
        p.eflags_valid = false;
    }
    try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
}

/// Emits a pure-int reg-imm32 op directly into `dst_r`'s pinned GPR (1 insn via `lea`/`imul`/in-place `and`/`xor`/`shl`/`shr`!)
/// or falls back to `.rax` + `storeRegTagged`.
/// `op_id`: 0=add, 1=sub, 2=imul, 3=and, 4=xor, 5=shl_imm8, 6=shr_imm8.
pub fn emitIntImmOpToReg(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    dst_r: u16,
    op_id: u8,
    src_r: u16,
    imm: i32,
) !void {
    const p = a.impl();
    const imm_dphys: ?Reg = if (a.findPromotedLocal(dst_r)) |ploc|
        (if (!ploc.is_xmm) physGpr(ploc.phys_idx) else null)
    else if (!f.reg_captured[dst_r])
        (if (a.findCachedGpr(dst_r)) |pidx| physGpr(pidx) else null)
    else
        null;
    const imm_pidx: ?u8 = if (a.findPromotedLocal(dst_r) == null and !f.reg_captured[dst_r]) a.findCachedGpr(dst_r) else null;
    if (imm_dphys) |dphys| {
        if (true) {
            const s_opt = findRegGpr(a, f, fl, src_r);
            if (s_opt) |sphys| {
                const ok_direct = blk: {
                    switch (op_id) {
                        0 => {
                            if (dphys != sphys) {
                                try CheckedAsm.emitLeaRegDispRaw(p, dphys, sphys, imm);
                            } else if (imm == 1) {
                                try p.a.incReg(dphys);
                            } else {
                                try p.a.addRegImm32(dphys, imm);
                            }
                            break :blk true;
                        },
                        1 => {
                            if (dphys != sphys and imm != std.math.minInt(i32)) {
                                try CheckedAsm.emitLeaRegDispRaw(p, dphys, sphys, -imm);
                            } else {
                                if (dphys != sphys) try p.a.movRegReg(dphys, sphys);
                                try p.a.subRegImm32(dphys, imm);
                            }
                            break :blk true;
                        },
                        2 => {
                            try p.a.imulRegRegImm32(dphys, sphys, imm);
                            break :blk true;
                        },
                        3 => {
                            if (dphys != sphys) try p.a.movRegReg(dphys, sphys);
                            try p.a.andRegImm32(dphys, imm);
                            break :blk true;
                        },
                        4 => {
                            if (dphys != sphys) try p.a.movRegReg(dphys, sphys);
                            try p.a.xorRegImm32(dphys, imm);
                            break :blk true;
                        },
                        5 => {
                            if (dphys != sphys) try p.a.movRegReg(dphys, sphys);
                            try p.a.shlRegImm8(dphys, @intCast(imm));
                            break :blk true;
                        },
                        6 => {
                            if (dphys != sphys) try p.a.movRegReg(dphys, sphys);
                            try p.a.shrRegImm8(dphys, @intCast(imm));
                            break :blk true;
                        },
                        else => break :blk false,
                    }
                };
                if (ok_direct) {
                    p.consumeDyingRead(src_r);
                    if (imm_pidx) |pidx| {
                        p.invalidateEphemeralReg(dst_r);
                        p.discardEphAt(fl.regPayloadOff(dst_r));
                        p.state.gpr[pidx].dirty = true;
                        p.state.gpr[pidx].val_tag = .int;
                    }
                    p.eflags_valid = false;
                    return;
                }
            }
        }
    }
    if (findRegGpr(a, f, fl, src_r)) |sphys| {
        if (op_id == 0 and sphys != .rax) {
            try a.leaRegMem(.rax, sphys, imm);
            p.consumeDyingRead(src_r);
            try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
            return;
        } else if (op_id == 1 and sphys != .rax and imm != std.math.minInt(i32)) {
            try a.leaRegMem(.rax, sphys, -imm);
            p.consumeDyingRead(src_r);
            try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
            return;
        } else if (op_id == 2) {
            try a.imulRegRegImm32(.rax, sphys, imm);
            p.consumeDyingRead(src_r);
            try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
            return;
        }
    }
    try loadRegVal(a, f, fl, src_r, .rax);
    switch (op_id) {
        0 => try a.addRegImm32(.rax, imm),
        1 => try a.subRegImm32(.rax, imm),
        2 => try a.imulRegRegImm32(.rax, .rax, imm),
        3 => try a.andRegImm32(.rax, imm),
        4 => try a.xorRegImm32(.rax, imm),
        5 => try a.shlRegImm8(.rax, @intCast(imm)),
        6 => try a.shrRegImm8(.rax, @intCast(imm)),
        else => return error.OutOfMemory,
    }
    try storeRegTagged(a, f, fl, dst_r, .rax, .int, .r11);
}
