//! VM-local patched bytecode images and stable entry-patch slots.
//!
//! This is the physical owner of entry patch storage and mutation. Policy
//! (qualification, drain ordering, and lifecycle routing) remains in the trace
//! coordinator. The registry has no coordinator back-reference.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const trace_record = @import("trace_record.zig");
const trace_code = @import("trace_code.zig");

const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const OpCode = bytecode.OpCode;
const Trace = trace_record.TraceRecord;

pub const EntryPatch = struct {
    trace: *Trace,
    trace_id: u32,
    proto: *const Proto,
    patch_pc: u32,
    orig: Instr,
    /// The op written into the image (doc 44 codex round 1: a first-class
    /// field, never re-derived from `orig` — a head patch overwrites an
    /// ARBITRARY pc-0 instruction, so `patchedEntryOp(orig.op)` is null
    /// for it and only the loop kinds can re-derive).
    patched_op: OpCode,
    live: bool = true,
    pending_unpatch: bool = false,
    tombstone: bool = false,
    /// The owner was retired (doc 61 Phase Q batch): `trace` is poisoned and
    /// `trace_id` resolves to nothing, so the drain restores the slot without
    /// an owner lookup — a by-id miss falls back to a cache scan, which made
    /// a mass retirement's drain O(D·T) (codex Phase Q review).
    owner_retired: bool = false,
    strikes: u8 = 0,
    seed_count: u32,
    /// Doc 45 D6.1 (native safety net, one-shot flavor): the `cache_gen` at
    /// which a FULL, non-truncated `enterPatchedTrace` walk declined EVERY
    /// candidate at this anchor as native-unsupported (under
    /// `native_codegen`), with no steering fired. While it matches the live
    /// `cache_gen`, `opJFuncHead`/`opJCont` tail-dispatch the canonical
    /// tier-0 instruction without walking — the patch stays installed (an
    /// unpatch would churn: `maybeRepatchHead`/`maybeRepatchCont` reinstall
    /// without a native-support check), but per-call cost drops to one
    /// compare. Any commit/retirement bumps `cache_gen` and naturally
    /// invalidates the memo, so a later native-capable sibling re-enables
    /// the walk. 0 = no memo (`cache_gen` is never 0).
    native_decline_gen: u32 = 0,
};

pub const InstallResult = union(enum) {
    installed,
    no_patch_pc,
    incumbent: u16,
    capacity,
    oom,
};

/// `code_images` key: the proto plus a copy of its id. The hash reads only
/// the id, so bucket layout doesn't vary with ASLR from run to run (see
/// `AnchorKeyContext`) and a rehash never dereferences a stored proto.
/// Equality stays on the pointer.
const ImageKey = struct {
    proto: *const Proto,
    id: u32,

    fn of(proto: *const Proto) ImageKey {
        return .{ .proto = proto, .id = proto.id };
    }
};

const ImageKeyContext = struct {
    pub fn hash(_: ImageKeyContext, k: ImageKey) u64 {
        const h: u64 = @as(u64, k.id) *% 0x9E3779B97F4A7C15;
        return h ^ (h >> 32);
    }
    pub fn eql(_: ImageKeyContext, a: ImageKey, b: ImageKey) bool {
        return a.proto == b.proto;
    }
};

/// One set bit of an image's settled bitset (`EntryRegistry.settleResume`):
/// the byte that holds it and its mask, so clearing never looks the image
/// up again.
const SettledSite = struct {
    byte: *u8,
    mask: u8,
};

pub const EntryRegistry = struct {
    gpa: std.mem.Allocator,
    /// Each image is `proto.code.len` instructions with its settled bitset
    /// behind them in the same allocation (`imageAllocLen`, `settledBits`).
    /// Allocate and free only through `ensureImage` and `freeImage`.
    code_images: std.HashMapUnmanaged(ImageKey, []Instr, ImageKeyContext, std.hash_map.default_max_load_percentage) = .empty,
    image_gen: u64 = 0,
    /// Doc 84 §4.5: every settled bit that is set, in the order it was set.
    /// `clearSettled` clears exactly these, so its cost is the number of
    /// settled sites, never the size of the images.
    settled_sites: std.ArrayListUnmanaged(SettledSite) = .empty,
    entry_patches: std.ArrayListUnmanaged(*EntryPatch) = .empty,
    entry_patch_free: std.ArrayListUnmanaged(u16) = .empty,
    /// Owner-internal work counter; advance via `markEntryPatchPending` /
    /// `markInstallPending`, consume via `takeDirty` — never write directly.
    entry_patch_dirty: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) EntryRegistry {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *EntryRegistry) void {
        self.dropEntryPatchState();
        self.code_images.deinit(self.gpa);
        self.settled_sites.deinit(self.gpa);
        self.entry_patches.deinit(self.gpa);
        self.entry_patch_free.deinit(self.gpa);
    }

    /// Advance `image_gen`, never onto all-ones: that is the "no cached
    /// image" sentinel of the frame and closure memos (`CODE_CACHE_GEN_INVALID`,
    /// `Closure.code_memo_none`), so a memo whose generation matches the live
    /// one is always a real fill.
    fn bumpImageGen(self: *EntryRegistry) void {
        self.image_gen +%= 1;
        if (self.image_gen == std.math.maxInt(u64)) self.image_gen = 0;
    }

    pub inline fn codeFor(self: *const EntryRegistry, proto: *const Proto) []const Instr {
        if (self.code_images.count() == 0) return proto.code;
        return self.code_images.get(.of(proto)) orelse proto.code;
    }

    /// Bytes of settled bitset behind an image of `len` instructions: one
    /// bit per pc, and one for `pc == len` (a resume cursor one past the
    /// last call), which is never set.
    fn settledLen(len: usize) usize {
        return len / 8 + 1;
    }

    /// Instructions to allocate for an image of `len`: the code, then whole
    /// instructions' worth of storage for the bitset.
    fn imageAllocLen(len: usize) usize {
        return len + (settledLen(len) + @sizeOf(Instr) - 1) / @sizeOf(Instr);
    }

    /// The settled bitset of `img`, which must be an image this registry
    /// allocated (never canonical `proto.code`).
    inline fn settledBits(img: []const Instr) [*]u8 {
        return @ptrCast(@constCast(img.ptr + img.len));
    }

    fn freeImage(self: *EntryRegistry, img: []Instr) void {
        self.gpa.free(img.ptr[0..imageAllocLen(img.len)]);
    }

    pub fn ensureImage(self: *EntryRegistry, proto: *const Proto) ![]Instr {
        const gop = try self.code_images.getOrPut(self.gpa, .of(proto));
        if (!gop.found_existing) {
            const len = proto.code.len;
            const full = self.gpa.alloc(Instr, imageAllocLen(len)) catch |err| {
                self.code_images.removeByPtr(gop.key_ptr);
                return err;
            };
            @memcpy(full[0..len], proto.code);
            @memset(std.mem.sliceAsBytes(full[len..]), 0);
            gop.value_ptr.* = full[0..len];
            self.bumpImageGen();
        }
        return gop.value_ptr.*;
    }

    /// Doc 84 §4.5: is the return hook's refusal at `pc` settled? `img` is
    /// what `codeFor(proto)` answered: canonical code has no bitset and is
    /// never settled. One pointer compare and one bit test, for `opRet`.
    pub inline fn resumeSettled(proto: *const Proto, img: []const Instr, pc: u32) bool {
        if (img.ptr == proto.code.ptr) return false;
        std.debug.assert(pc <= img.len);
        return settledBits(img)[pc >> 3] & (@as(u8, 1) << @as(u3, @truncate(pc))) != 0;
    }

    /// Set `pc`'s settled bit, giving `proto` an image if it has none. The
    /// caller has proved the return hook refuses this pc until the next
    /// `clearSettled`. An allocation failure leaves the bit clear, which
    /// only costs the hook its long form.
    pub fn settleResume(self: *EntryRegistry, proto: *const Proto, pc: u32) void {
        std.debug.assert(pc < proto.code.len);
        self.settled_sites.ensureUnusedCapacity(self.gpa, 1) catch return;
        const img = self.ensureImage(proto) catch return;
        const byte = &settledBits(img)[pc >> 3];
        const mask = @as(u8, 1) << @as(u3, @truncate(pc));
        if (byte.* & mask != 0) return;
        byte.* |= mask;
        self.settled_sites.appendAssumeCapacity(.{ .byte = byte, .mask = mask });
    }

    /// Clear every settled bit. Called by whatever can change a settled
    /// answer: a gate mutation and a trace attach or detach. With nothing
    /// settled it is one load.
    pub inline fn clearSettled(self: *EntryRegistry) void {
        if (self.settled_sites.items.len == 0) return;
        self.clearSettledSites();
    }

    noinline fn clearSettledSites(self: *EntryRegistry) void {
        for (self.settled_sites.items) |s| s.byte.* &= ~s.mask;
        self.settled_sites.clearRetainingCapacity();
    }

    /// Doc 58 §4.2: only the three loop back-edges are patchable
    /// (`LOOP → JLOOP`, `ITERL → JITERL`, `FORL → JFORL` in LuaJIT). The loop
    /// closers (`while`'s backward `jmp`, `repeat`'s backward `jmp_if_false`)
    /// are never patched — they are not back-edges.
    pub fn patchedEntryOp(op: OpCode) ?OpCode {
        return switch (op) {
            .for_loop => .jfor_loop,
            .loop, .tfor_loop => .jloop,
            else => null,
        };
    }

    pub fn resolvePatchPc(proto: *const Proto, anchor_pc: u32) ?u32 {
        // Doc 44: a function-head anchor patches the callee's pc 0 (the
        // LuaJIT FUNCF→JFUNCF analogue) — no back-edge scan applies. A
        // continuation anchor (D12b) patches its resume pc directly.
        switch (trace_code.anchorKind(anchor_pc)) {
            .head => return 0,
            .cont => {
                const pc = trace_code.entryPc(anchor_pc);
                return if (pc < proto.code.len) pc else null;
            },
            // Doc 89 §6.19 E1: entered from its exit only.
            .framed => return null,
            .loop => {},
        }
        var found: ?u32 = null;
        for (proto.code, 0..) |ins, i| {
            if (patchedEntryOp(ins.op) == null) continue;
            // Doc 58: the loop header comes from the one shared definition.
            if (bytecode.loopHeaderOf(ins, i) == anchor_pc) {
                if (found != null) return null;
                found = @intCast(i);
            }
        }
        return found;
    }

    /// Fully initializes a stable slot before publishing its index in the image.
    pub fn installEntryPatch(self: *EntryRegistry, t: *Trace) InstallResult {
        std.debug.assert(t.entry_slot == null);
        if (!t.patch_pc_known) {
            t.patch_pc = resolvePatchPc(t.code.anchor.proto, t.code.anchor.pc);
            t.patch_pc_known = true;
        }
        const patch_pc = t.patch_pc orelse return .no_patch_pc;
        const img = self.ensureImage(t.code.anchor.proto) catch return .oom;
        const orig = t.code.anchor.proto.code[patch_pc];
        const patched_op: OpCode = switch (trace_code.anchorKind(t.code.anchor.pc)) {
            .head => .jfunc_head,
            .cont => .jcont,
            .loop => patchedEntryOp(orig.op) orelse unreachable,
            .framed => unreachable, // `resolvePatchPc` named no pc
        };
        if (img[patch_pc].op == .jfor_loop or img[patch_pc].op == .jloop or
            img[patch_pc].op == .jfunc_head or img[patch_pc].op == .jcont)
            return .{ .incumbent = img[patch_pc].b };

        const idx: u16 = if (self.entry_patch_free.pop()) |free_idx|
            free_idx
        else blk: {
            if (self.entry_patches.items.len > std.math.maxInt(u16)) return .capacity;
            const p = self.gpa.create(EntryPatch) catch return .oom;
            self.entry_patches.append(self.gpa, p) catch {
                self.gpa.destroy(p);
                return .oom;
            };
            break :blk @intCast(self.entry_patches.items.len - 1);
        };
        var seed_count: u32 = t.code.anchor.proto.num_registers;
        for (t.code.inputs) |seed| seed_count = @max(seed_count, @as(u32, seed.slot) + 1);
        const p = self.entry_patches.items[idx];
        p.* = .{
            .trace = t,
            .trace_id = t.id,
            .proto = t.code.anchor.proto,
            .patch_pc = patch_pc,
            .orig = orig,
            .patched_op = patched_op,
            .seed_count = seed_count,
        };
        t.entry_slot = idx;
        var patched = orig;
        patched.op = patched_op;
        patched.b = idx;
        img[patch_pc] = patched;
        if (patched_op == .jcont) self.clearSettled();
        self.bumpImageGen();
        return .installed;
    }

    pub fn markEntryPatchPending(self: *EntryRegistry, idx: u16) void {
        const p = self.entry_patches.items[idx];
        if (p.tombstone or p.pending_unpatch) return;
        p.live = false;
        p.pending_unpatch = true;
        self.entry_patch_dirty += 1;
    }

    /// Mark a qualified trace for install at the next safe-point drain: the
    /// record transition and the dirty bump are one owner operation, so no
    /// caller ever advances `entry_patch_dirty` by hand.
    pub fn markInstallPending(self: *EntryRegistry, t: *Trace) void {
        t.entry_patch = .pending;
        self.entry_patch_dirty += 1;
    }

    /// Consume the drain request: returns false on a quiet turn (one load),
    /// true after zeroing the counter — the caller then owns this drain.
    pub fn takeDirty(self: *EntryRegistry) bool {
        if (self.entry_patch_dirty == 0) return false;
        self.entry_patch_dirty = 0;
        return true;
    }

    /// Physical restore and retirement. `live_records` is explicit so this owner
    /// can resolve identity and wake waiters without depending on a coordinator.
    pub fn unpatchSlot(self: *EntryRegistry, idx: u16, live_records: []const *Trace) void {
        const owner_id = self.restoreSlot(idx);
        for (live_records) |t| {
            if (t.id == owner_id) {
                unbindOwner(t);
                break;
            }
        }
        for (live_records) |t| wakeWaiter(self, t);
    }

    /// The physical half of an unpatch: restore the canonical instruction in
    /// the image, tombstone the slot and return it to the free list. Returns
    /// the id of the trace the slot was bound to; the caller resolves it
    /// (`unbindOwner`) and wakes waiters (`wakeWaiter`). Split out so a drain
    /// that unpatches many slots wakes waiters in one pass over the cache
    /// (doc 61 §7.1 item 5 step 8).
    pub fn restoreSlot(self: *EntryRegistry, idx: u16) u32 {
        const p = self.entry_patches.items[idx];
        if (self.code_images.get(.of(p.proto))) |img| {
            std.debug.assert(img[p.patch_pc].op == p.patched_op and img[p.patch_pc].b == idx);
            std.debug.assert(std.meta.eql(p.orig, p.proto.code[p.patch_pc]));
            img[p.patch_pc] = p.orig;
        }
        p.live = false;
        p.pending_unpatch = false;
        p.tombstone = true;
        self.entry_patch_free.append(self.gpa, idx) catch {};
        return p.trace_id;
    }

    /// The surviving trace a restored slot was bound to goes back to
    /// `.eligible` (if it was `.bound`).
    pub fn unbindOwner(t: *Trace) void {
        t.entry_slot = null;
        if (t.entry_patch == .bound) t.entry_patch = .eligible;
    }

    /// Wake `t` if a restored slot was what suppressed it: any freed slot
    /// lifts capacity suppression, and an incumbent-suppressed trace wakes
    /// once its incumbent slot is a tombstone. A tombstone at wake time was
    /// restored since the suppression was recorded (suppression needs a live
    /// incumbent), so checking the flag after a batch of restores is the
    /// same as waking after each one.
    pub fn wakeWaiter(self: *const EntryRegistry, t: *Trace) void {
        switch (t.entry_patch) {
            .suppressed_capacity => t.entry_patch = .eligible,
            .suppressed_incumbent => if (self.entry_patches.items[t.entry_patch_incumbent].tombstone) {
                t.entry_patch = .eligible;
            },
            else => {},
        }
    }

    pub fn dropEntryPatchState(self: *EntryRegistry) void {
        // The sites point into the images: forget them first.
        self.settled_sites.clearRetainingCapacity();
        var it = self.code_images.valueIterator();
        while (it.next()) |img| self.freeImage(img.*);
        self.code_images.clearRetainingCapacity();
        for (self.entry_patches.items) |p| self.gpa.destroy(p);
        self.entry_patches.clearRetainingCapacity();
        self.entry_patch_free.clearRetainingCapacity();
        self.entry_patch_dirty = 0;
        self.bumpImageGen();
    }
};

test "entry owner publishes metadata before dispatch and retires without dead record" {
    const testing = std.testing;
    var registry = EntryRegistry.init(testing.allocator);
    defer registry.deinit();
    var code = [_]Instr{ Instr.op0(.ret), .{ .op = .for_loop, .aux = -2 } };
    const proto = Proto{ .code = &code, .id = 1, .name = "owner", .num_registers = 4 };
    var record = Trace{ .id = 17, .code = undefined };
    record.code.anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    record.code.inputs = &.{};
    try testing.expectEqual(InstallResult.installed, registry.installEntryPatch(&record));
    const slot = record.entry_slot.?;
    const patch = registry.entry_patches.items[slot];
    try testing.expectEqual(@as(u32, 17), patch.trace_id);
    try testing.expectEqual(@as(u32, 4), patch.seed_count);
    try testing.expectEqual(OpCode.jfor_loop, registry.codeFor(&proto)[1].op);
    try testing.expectEqual(slot, registry.codeFor(&proto)[1].b);
    try testing.expectEqual(OpCode.for_loop, code[1].op);
    registry.markEntryPatchPending(slot);
    registry.markEntryPatchPending(slot);
    try testing.expectEqual(@as(u32, 1), registry.entry_patch_dirty);
    try testing.expect(!patch.live);
    // Retired record is absent: restore must not dereference the saved pointer.
    patch.trace = undefined;
    registry.unpatchSlot(slot, &.{});
    try testing.expect(patch.tombstone);
    try testing.expectEqual(OpCode.for_loop, registry.codeFor(&proto)[1].op);
    record.entry_slot = null;
    try testing.expectEqual(InstallResult.installed, registry.installEntryPatch(&record));
    try testing.expectEqual(patch, registry.entry_patches.items[record.entry_slot.?]);
}

test "entry owner allocation refusal leaves canonical dispatch and no binding" {
    const testing = std.testing;
    var storage: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&storage);
    var registry = EntryRegistry.init(allocator.allocator());
    defer registry.deinit();
    var code = [_]Instr{ Instr.op0(.ret), .{ .op = .for_loop, .aux = -2 } };
    const proto = Proto{ .code = &code, .id = 1, .name = "oom", .num_registers = 4 };
    var record = Trace{ .code = undefined };
    record.code.anchor = .{ .proto = &proto, .pc = 0, .proto_id = proto.id };
    record.code.inputs = &.{};
    try testing.expectEqual(InstallResult.oom, registry.installEntryPatch(&record));
    try testing.expectEqual(@as(?u16, null), record.entry_slot);
    try testing.expectEqual(@as(usize, 0), registry.entry_patches.items.len);
    try testing.expectEqual(proto.code.ptr, registry.codeFor(&proto).ptr);
}

test "cont entry patch (doc 44 D12b): install writes .jcont at the resume pc, unpatch restores, cross-kind incumbents exclude" {
    const testing = std.testing;
    var registry = EntryRegistry.init(testing.allocator);
    defer registry.deinit();
    var code = [_]Instr{ Instr.op0(.ret), .{ .op = .add, .a = 1 }, Instr.op0(.ret) };
    const proto = Proto{ .code = &code, .id = 1, .name = "cont", .num_registers = 4 };
    var record = Trace{ .id = 21, .code = undefined };
    record.code.anchor = .{ .proto = &proto, .pc = trace_code.contAnchorPc(1), .proto_id = proto.id };
    record.code.inputs = &.{};
    try testing.expectEqual(InstallResult.installed, registry.installEntryPatch(&record));
    const slot = record.entry_slot.?;
    const patch = registry.entry_patches.items[slot];
    try testing.expectEqual(@as(u32, 1), patch.patch_pc);
    try testing.expectEqual(OpCode.jcont, patch.patched_op);
    try testing.expectEqual(OpCode.jcont, registry.codeFor(&proto)[1].op);
    try testing.expectEqual(slot, registry.codeFor(&proto)[1].b);
    // Canonical code untouched (copy-on-patch image only).
    try testing.expectEqual(OpCode.add, code[1].op);
    // One patch per physical pc: a second cont trace at the SAME resume pc is
    // an incumbent, not a second install.
    var record2 = Trace{ .id = 22, .code = undefined };
    record2.code.anchor = .{ .proto = &proto, .pc = trace_code.contAnchorPc(1), .proto_id = proto.id };
    record2.code.inputs = &.{};
    try testing.expectEqual(InstallResult{ .incumbent = slot }, registry.installEntryPatch(&record2));
    // Unpatch restores the canonical instruction in the image.
    registry.markEntryPatchPending(slot);
    registry.unpatchSlot(slot, &.{});
    try testing.expectEqual(OpCode.add, registry.codeFor(&proto)[1].op);
    // An out-of-bounds cont resume pc refuses cleanly.
    var record3 = Trace{ .id = 23, .code = undefined };
    record3.code.anchor = .{ .proto = &proto, .pc = trace_code.contAnchorPc(99), .proto_id = proto.id };
    record3.code.inputs = &.{};
    try testing.expectEqual(InstallResult.no_patch_pc, registry.installEntryPatch(&record3));
}

test "settled bits (doc 84 §4.5): behind the image, cleared as a set, gone with the images" {
    const testing = std.testing;
    var registry = EntryRegistry.init(testing.allocator);
    defer registry.deinit();
    // 17 instructions: pcs 0..16 and the one-past cursor 17 span three
    // bitset bytes, so the last byte is exercised.
    var code: [17]Instr = undefined;
    for (&code) |*c| c.* = Instr.op0(.ret);
    const proto = Proto{ .code = &code, .id = 3, .name = "s", .num_registers = 4 };

    // Canonical code is never settled, at any pc.
    try testing.expect(!EntryRegistry.resumeSettled(&proto, registry.codeFor(&proto), 16));

    const gen0 = registry.image_gen;
    registry.settleResume(&proto, 16);
    registry.settleResume(&proto, 0);
    registry.settleResume(&proto, 16); // already set: no second site
    try testing.expect(registry.image_gen != gen0); // the proto got an image
    const img = registry.codeFor(&proto);
    try testing.expect(img.ptr != proto.code.ptr);
    try testing.expectEqual(@as(usize, 2), registry.settled_sites.items.len);
    for (0..18) |pc| {
        try testing.expectEqual(pc == 0 or pc == 16, EntryRegistry.resumeSettled(&proto, img, @intCast(pc)));
    }
    // The image's instructions are the canonical ones.
    for (img, code) |a, b| try testing.expectEqual(b.op, a.op);
    // The canonical slice still answers "not settled".
    try testing.expect(!EntryRegistry.resumeSettled(&proto, proto.code, 16));

    registry.clearSettled();
    try testing.expectEqual(@as(usize, 0), registry.settled_sites.items.len);
    for (0..18) |pc| try testing.expect(!EntryRegistry.resumeSettled(&proto, img, @intCast(pc)));

    // Dropping the images forgets the sites that pointed into them.
    registry.settleResume(&proto, 5);
    registry.dropEntryPatchState();
    try testing.expectEqual(@as(usize, 0), registry.settled_sites.items.len);
    registry.clearSettled();
    try testing.expectEqual(proto.code.ptr, registry.codeFor(&proto).ptr);
}

test "settled bits (doc 84 §4.5): an allocation refusal leaves the pc unsettled" {
    const testing = std.testing;
    var storage: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&storage);
    var registry = EntryRegistry.init(allocator.allocator());
    defer registry.deinit();
    var code = [_]Instr{ Instr.op0(.ret), Instr.op0(.ret) };
    const proto = Proto{ .code = &code, .id = 1, .name = "oom", .num_registers = 4 };
    registry.settleResume(&proto, 1);
    try testing.expectEqual(proto.code.ptr, registry.codeFor(&proto).ptr);
    try testing.expect(!EntryRegistry.resumeSettled(&proto, registry.codeFor(&proto), 1));
}
