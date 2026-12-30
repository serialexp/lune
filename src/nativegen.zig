//! Tier-1b native codegen — the IR-lowering half (the encoder is `x64.zig`).
//!
//! This module turns a hot integer trace into real x86-64 machine code, writes it
//! to an executable page, and hands back a callable function pointer. Commit 2 (this
//! file's first slice) is just the **executable-memory** plumbing + a smoke test;
//! the trace compiler (`compile`) lands in the next commit.
//!
//! ## Target-gating
//!
//! Native codegen is **x86-64 / Linux only** — it emits raw machine code and flips a
//! page to executable, neither of which exists in the `wasm32-freestanding` build
//! that also imports `root.zig`. Every OS-specific reference (`std.posix.mmap`,
//! `std.os.linux.mprotect`) lives inside a function guarded by
//! `if (comptime !is_x64_linux) return error.UnsupportedTarget;`, so on any other
//! target those branches are comptime-pruned and never analyzed. The `x64` encoder
//! itself is target-independent (a pure byte buffer) and compiles everywhere.

const std = @import("std");
const builtin = @import("builtin");
const x64 = @import("x64.zig");
const trace_ir = @import("trace_ir.zig");
const trace_code = @import("trace_code.zig");
const trace = trace_ir;
const trace_exec = @import("trace_exec.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const arr = @import("array.zig");
const fmath = @import("fmath.zig");
const gc = @import("gc.zig");
const table_runtime = @import("table_runtime.zig");
const stralloc = @import("stralloc.zig");
const string_mod = @import("string.zig");
const Value = value.Value;
const regwindow = @import("regwindow.zig");
const RegWindow = regwindow.RegWindow;
const Trace = trace_code.TraceCode;
const NativeSeedCtx = trace_code.NativeSeedCtx;

// ---------------------------------------------------------------------------
// Executable-memory plumbing lives in `nativegen_mcode.zig` (file-split
// pass). Re-exported here so every existing `nativegen.X` spelling keeps
// resolving and the move stays behaviour-free.
// ---------------------------------------------------------------------------

const mcode = @import("nativegen_mcode.zig");
pub const is_x64_linux = mcode.is_x64_linux;
pub const MapError = mcode.MapError;
pub const ExecPage = mcode.ExecPage;
pub const mapExecutable = mcode.mapExecutable;
pub const SPILL_MAX = mcode.SPILL_MAX;
pub const McodeArena = mcode.McodeArena;

// ---------------------------------------------------------------------------
// The integer-trace compiler
// ---------------------------------------------------------------------------

const Reg = x64.Reg;
const object = @import("object.zig");
const function = @import("function.zig");
const trace_finalize = @import("trace_finalize.zig");
const bytecode = @import("bytecode.zig");
// ---------------------------------------------------------------------------
// Frozen-layout constants + lane helpers live in `nativegen_layout.zig`
// (file-split pass). Aliased here so every existing spelling keeps
// resolving and the move stays behaviour-free.
// ---------------------------------------------------------------------------

const layout = @import("nativegen_layout.zig");
const ArrLayout = layout.ArrLayout;
/// Doc 77: a `.loop` back-edge reads the host's interrupt byte once per this
/// many trips (a power of two, so the pacing test is one `test rbx, mask`).
const INTERRUPT_POLL_LAPS: i32 = 16;

const TAG_NIL = layout.TAG_NIL;
const TAG_INT = layout.TAG_INT;
const TAG_BOOL = layout.TAG_BOOL;
const TAG_FLOAT = layout.TAG_FLOAT;
const TAG_HEAP = layout.TAG_HEAP;
const VALUE_TAG_OFF = layout.VALUE_TAG_OFF;
const VALUE_PAYLOAD_OFF = layout.VALUE_PAYLOAD_OFF;
const TABLE_TYPE = layout.TABLE_TYPE;
const HEADER_TYPE_OFF = layout.HEADER_TYPE_OFF;
const HEADER_READONLY_BIT = layout.HEADER_READONLY_BIT;
const METATABLE_OFF = layout.METATABLE_OFF;
const NO_GRID_OFF = layout.NO_GRID_OFF;
const FUNCTION_TYPE = layout.FUNCTION_TYPE;
const CLOSURE_PROTO_OFF = layout.CLOSURE_PROTO_OFF;
const PROTO_ID_OFF = layout.PROTO_ID_OFF;
const NATIVE_TYPE = layout.NATIVE_TYPE;
const STRING_TYPE = layout.STRING_TYPE;
const NATIVE_RECORDED_OFF = layout.NATIVE_RECORDED_OFF;
const BOOL_LANE = layout.BOOL_LANE;
const I8_LANE = layout.I8_LANE;
const I16_LANE = layout.I16_LANE;
const I32_LANE = layout.I32_LANE;
const I64_LANE = layout.I64_LANE;
const U8_LANE = layout.U8_LANE;
const F64_LANE = layout.F64_LANE;
const GRID_LANE = layout.GRID_LANE;
pub const VALUE_LANE = layout.VALUE_LANE;
const HASH_SIZE_FROM_HEADER = layout.HASH_SIZE_FROM_HEADER;
const resolveHashCell = layout.resolveHashCell;
const laneKind = layout.laneKind;
const intLaneWidth = layout.intLaneWidth;
const konstFitsLane = layout.konstFitsLane;

// ---------------------------------------------------------------------------
// Compiled-artifact types live in `nativegen_artifact.zig` (file-split
// pass). Re-exported here so every existing `nativegen.X` spelling keeps
// resolving and the move stays behaviour-free.
// ---------------------------------------------------------------------------

const artifact = @import("nativegen_artifact.zig");
pub const Kind = artifact.Kind;
pub const NativeResult = artifact.NativeResult;
pub const SilentStaging = artifact.SilentStaging;
pub const NativeResultLedgerLayout = artifact.NativeResultLedgerLayout;
pub const SilentSummaryCell = artifact.SilentSummaryCell;
pub const SilentExitMetadata = artifact.SilentExitMetadata;
pub const SilentSiteKind = artifact.SilentSiteKind;
pub const RET_CONT_SLOTS = artifact.RET_CONT_SLOTS;
pub const NATIVE_TRANSITION_SLOTS = artifact.NATIVE_TRANSITION_SLOTS;
pub const SilentSite = artifact.SilentSite;
pub const SeedPlan = artifact.SeedPlan;
pub const CompiledTrace = artifact.CompiledTrace;
pub const InPlace = artifact.InPlace;
pub const InPlaceCensus = artifact.InPlaceCensus;
pub const NativeState = artifact.NativeState;
pub const LinkHitCounter = artifact.LinkHitCounter;
pub const LinkHitKind = artifact.LinkHitKind;
pub const ExitLoc = artifact.ExitLoc;
pub const ExitLocMap = artifact.ExitLocMap;
pub const CarriedHome = artifact.CarriedHome;
/// Doc 56 §4.2 (Phase 1): the exit location map builder.
pub const exitloc = @import("nativegen_exitloc.zig");
pub const adapter = @import("nativegen_adapter.zig");

/// Try to compile `t` to native code. Returns `null` to **bail** — for any reason:
/// an off-target build, a value/op outside the proven-int/bool subset, malformed
/// IR, or an assembly/mapping failure. A `null` is never fatal: the caller falls
/// back to the tier-1a IR-interpreter. Success transfers ownership of an executable
/// page to the returned `CompiledTrace` (free it with `deinit`).
pub fn compile(gpa: std.mem.Allocator, t: *const Trace, trace_id: u32) ?CompiledTrace {
    return compileImpl(gpa, t, trace_id, null, null, null, .{});
}

/// Compile options. The defaults reproduce the historical code exactly.
pub const CompileOpts = struct {
    /// Doc 56 Phase 4: emit the exit-side stub at every attachable exit
    /// (with its `exit_side_cells`) and keep what each such exit's adapter
    /// reads live to it. Frameless (arena) pages only; off, the machine code
    /// is byte-identical to a build without the feature.
    exit_side: bool = false,
    /// Largest trace, in IR instructions, the compiler accepts (refs are
    /// `u16`). `Config.native_max_instrs` feeds it.
    max_instrs: u32 = 0xFFFF,
};

/// Test entry point for ALLOCATING traces (doc 24): like `compile` but with the
/// heap whose counters/`gc_stress` the `guard_gc` lowering and the `tostr_*`
/// callouts bake as absolute addresses. Without one, an allocating trace bails
/// (fail closed) — see `compileImpl`.
pub fn compileWithHeap(gpa: std.mem.Allocator, t: *const Trace, trace_id: u32, heap: *gc.Heap) ?CompiledTrace {
    return compileImpl(gpa, t, trace_id, null, null, heap, .{});
}

/// Test entry point for SEEDED traces (doc 22 §B.2): like `compile` but with a
/// seeding ctx to bake into the entry prologue. A trace whose seed plan is
/// non-empty cannot compile without one (fail closed, §B.4).
pub fn compileSeeded(gpa: std.mem.Allocator, t: *const Trace, trace_id: u32, seed_ctx: *const NativeSeedCtx) ?CompiledTrace {
    return compileImpl(gpa, t, trace_id, null, seed_ctx, null, .{});
}

/// Production entry point: compile `t` and co-locate its code in the shared `arena`
/// (P-D). Same bail semantics as `compile`; the only difference is where the mcode
/// lives (an arena slot vs a standalone `mmap`). `seed_ctx` is the per-VM seeding
/// context (doc 22 §B.1) a seeded trace's entry prologue bakes; nullable because
/// hand-built test TraceStates carry none — a seeded trace then bails to tier-1a.
pub fn compileInto(gpa: std.mem.Allocator, arena: *McodeArena, t: *const Trace, trace_id: u32, seed_ctx: ?*const NativeSeedCtx, heap: ?*gc.Heap) ?CompiledTrace {
    return compileImpl(gpa, t, trace_id, arena, seed_ctx, heap, .{});
}

/// `compileInto` with explicit `CompileOpts`.
pub fn compileIntoWith(gpa: std.mem.Allocator, arena: *McodeArena, t: *const Trace, trace_id: u32, seed_ctx: ?*const NativeSeedCtx, heap: ?*gc.Heap, opts: CompileOpts) ?CompiledTrace {
    return compileImpl(gpa, t, trace_id, arena, seed_ctx, heap, opts);
}

/// Shared compile body. `arena == null` maps a standalone owned page (test path);
/// non-null co-locates the code as an arena slot (production path).
fn compileImpl(gpa: std.mem.Allocator, t: *const Trace, trace_id: u32, arena: ?*McodeArena, seed_ctx: ?*const NativeSeedCtx, heap: ?*gc.Heap, opts: CompileOpts) ?CompiledTrace {
    if (comptime !is_x64_linux) return null;

    const n = t.instrs.len;
    // Doc 24 D5 fail-closed: an allocating body (`guard_gc` / `tostr_*`) bakes
    // the heap's counter and `gc_stress` addresses (and hands the heap to the
    // interning callouts) — without a heap it cannot be lowered soundly, so it
    // bails to tier-1a rather than compile a body that could never re-check
    // the budget. (Hand-built test TraceStates pass none unless they mean to.)
    if (heap == null) {
        for (t.instrs) |ins| {
            switch (ins.op) {
                .guard_gc, .tostr_int, .tostr_num, .ssub, .srev, .schar1, .srep2, .supper, .slower, .sencode, .sdecode, .sjpart, .sjoin, .sconcat, .tbounds, .tconcat, .sgsub, .sfmt_arg, .sfmt, .tnext => return null,
                // Doc 45 D6: tnew calls `Heap.newTable` — heap mandatory. (Its
                // body carries a guard_gc too, so this row is belt on top of
                // that suspender.)
                .tnew, .tset, .tset_run, .tclone, .tinsert, .tremove, .tmove, .tsort => return null,
                // Doc 30: the match/scratch class bakes `heap.match_scratch`
                // addresses (scap_int) or passes the heap to the shims
                // (smatch/sgmatch/scap_str). sfindp, str2num_* and sgm_setpos
                // are heap-free by design and deliberately absent.
                .smatch, .sgmatch, .scap_int, .scap_str => return null,
                // Doc 63 §5.6: the epoch and budget checks bake heap addresses.
                .guard_native, .call_host, .guard_host_epoch, .host_result => return null,
                else => {},
            }
        }
    }
    // A well-formed native-able trace is non-empty and ends in a terminal `loop`,
    // `link`, or `terminal` (doc 44 head close). Re-checked here because
    // `assertWellFormed` is gone in release builds (never trust the IR).
    if (t.isGlue() and (arena == null or seed_ctx == null or seed_ctx.?.frame_abi == null)) return null;
    // Doc 89 §6.12: `guard_room` reads the VM depth and the episode base
    // through the seeding ctx and its frame ABI.
    if (seed_ctx == null or seed_ctx.?.frame_abi == null) {
        for (t.instrs) |ins| if (ins.op == .guard_room) return null;
    }
    if (n == 0 or n > @min(opts.max_instrs, 0xFFFF)) return null;
    const terminal = t.instrs[n - 1].op;
    if (terminal != .loop and terminal != .link and terminal != .terminal) return null;
    // A terminal that resumes tier-0 at a dynamic-window `ret`/call (`b != 0`,
    // doc 44 D4) publishes `reg_top` from the emitted exit, which needs the
    // episode ctx and the Vm field offsets; without them the IR interpreter
    // (whose consumer publishes) runs the trace instead.
    if (terminal == .terminal and t.instrs[n - 1].b != 0 and
        (seed_ctx == null or seed_ctx.?.frame_abi == null)) return null;

    // Doc 45 D6 acceptance checklist for PRECISE traces (codex point 1), all
    // fail-closed — never trust the IR (`assertWellFormed` is compiled out in
    // release): loop-anchor bodies only (final op exactly `.loop` — head/link
    // closes are recorder-refused on precise and carry frame motion / patch
    // machinery a precise exit must not), un-peeled (a precise recording
    // never peels), and a valid in-range one-based record on every op that
    // can take a precise exit. `tset` is reserved (finalize traps it);
    // proveKinds rejects it below via its `else` arm.
    // Doc 89 §6.2: a trace whose exits restore their records does so
    // through the arena's shared restore trampoline, so only a frameless
    // page can carry them.
    if (t.restoresRecords() and arena == null) return null;
    // Doc 89 §6.17 P2: inline effects exist only on a committed trace
    // (finalize's rule); no restore descriptor is built for any other mode.
    if (t.inline_effects and t.deopt_mode != .committed) return null;
    if (t.inline_effects) {
        if (terminal != .loop and
            !(terminal == .terminal and trace_code.isOneShotAnchor(t.anchor.pc)))
            return null;
        if (t.peeled) return null;
        // Doc 63 §5.8: host calls reach the shim through the baked context,
        // and their runs must keep finalize's placement rule (§5.2), which
        // the epoch proof the lowering relies on rests on (§5.7).
        if (t.host_sites.len != 0) {
            const ctx = seed_ctx orelse return null;
            if (ctx.host_call_fn == null) return null;
            if (!trace_finalize.hostPlacementValid(t.instrs, t.exit_snapshots, t.host_sites)) return null;
        }
        // Doc 89 §6.17 P3: and the guard-first rule finalize enforces
        // beside it, so no allocation or call runs before the GC check.
        if (!trace_finalize.gcGuardFirst(t.instrs)) return null;
        // And the own-effect rule finalize aborts an inline-effects
        // recording on: an exit resuming at its bytecode's boundary after
        // an effect of that bytecode would run the effect twice.
        if (exit_attach.firstOwnEffectBreach(t.instrs, t.exit_snapshots) != null) return null;
        for (t.instrs, 0..) |ins, idx| {
            switch (ins.op) {
                .guard_native, .call_host, .guard_host_epoch, .host_result => if (t.host_sites.len == 0) return null,
                else => {},
            }
            if (ins.snap != 0) {
                if (ins.snap > t.exit_snapshots.len) return null;
                const rec = t.exit_snapshots[ins.snap - 1];
                // Doc 89 §6.18: a precise recording never inlines a call, so
                // no record of it has a frame to push.
                if (rec.hasMotion()) return null;
                // Bounded for a coherent record too: its empty vector is
                // sliced like any other.
                if (@as(usize, rec.slots_begin) + rec.slots_len > t.exit_snapshot_slots.len) return null;
                // Doc 63 §5.2: a coherent record has no vector and belongs to
                // a host op only.
                if (rec.coherent) {
                    if (!trace_ir.isHostCoherentOp(ins.op) or rec.slots_len != 0) return null;
                    continue;
                }
                for (t.exit_snapshot_slots[rec.slots_begin..][0..rec.slots_len]) |ss| {
                    if (ss.ref >= idx) return null; // refs strictly precede the exit
                }
            } else if (trace_ir.isExitSiteOp(ins.op) and !exit_attach.isMergedInlineExit(t, idx)) {
                // Every exit site in such a body (a side-exit guard, a
                // fallible effect, the lazy `guard_gc`) carries a record
                // (finalize's rule; a slot_load is not an exit site), but a
                // one-shot's exit merged to its entry
                // (doc 89 §6.17 P2: a branch guard no effect precedes).
                return null;
            }
        }
    }

    const kinds = gpa.alloc(Kind, n) catch return null;
    defer gpa.free(kinds);
    const slot_of = gpa.alloc(i32, n) catch return null;
    defer gpa.free(slot_of);

    if (!proveKinds(gpa, t, kinds, slot_of)) return null;

    // cut-2: the register allocator + single-snapshot deopt. A `null` is a bail (the
    // trace runs on tier-1a) — e.g. a type-unstable carried slot the hoisted guard
    // can't catch.
    // Doc 56 Phase 4: the exit-side stub needs the frameless ABI (the
    // adapter ends in a jump, like every frameless exit) and an attachable
    // exit to serve; precise and peeled bodies have none by construction.
    const exit_side = opts.exit_side and arena != null and blk: {
        for (0..n) |i| {
            if (t.exitAttachable(i)) break :blk true;
        }
        break :blk false;
    };
    var alloc = ngalloc.analyzeWith(gpa, t, kinds, slot_of, .{ .exit_side = exit_side }) orelse return null;
    defer alloc.deinit(gpa);
    // What exit code sees (doc 63, register pressure item 3): the lowering's
    // stubs, the exit location map and the page facts all read it.
    var exit_view = alloc.exitView(gpa) catch return null;
    defer if (exit_view) |v| gpa.free(v.loc);
    const xalloc: *const Alloc = if (exit_view) |*v| v else &alloc;
    // Doc 89 §6.2: the restore descriptor of a page whose exits restore
    // their records, resolved from the finished allocation before `lower`
    // bakes its address. A state the descriptor cannot name sends the trace
    // to tier-1a, which restores the same records from its own values.
    const restore_desc: ?*artifact.ExitRestoreDesc = if (t.restoresRecords())
        (ngrestore.build(gpa, t, kinds, xalloc) catch return null)
    else
        null;
    var keep_restore = false;
    defer if (!keep_restore) if (restore_desc) |d| d.destroy(gpa);
    var restore_tail: ?RestoreTail = null;

    // Doc 22 §A.1b/§B.4: the page-owned seed plan. Needs the slot classes
    // (carried-heap discrimination), so it runs after `analyze`. `null` ⇒ more
    // inputs than the plan can name ⇒ bail (fail closed).
    const seed_plan = computeSeedPlan(t, kinds, alloc.slots, alloc.slot_id_of_ref) orelse return null;
    // Doc 22 §B.2/§B.4 fail-closed: an active plan needs a seeding ctx to bake into
    // the entry prologue. No ctx (hand-built test TraceState) ⇒ the seeded trace
    // cannot self-seed ⇒ bail to tier-1a. This is also what makes the §B.4 invariant
    // definitional: `lower` emits the prologue iff `seed_plan.nonEmpty()`, and this
    // bail guarantees the ctx it bakes exists.
    if (seed_plan.nonEmpty() and seed_ctx == null) return null;
    // B-v (doc 22 §A.1b + §B.6 redundant-seed row): the inactive-slot contract.
    // The seeding helper skips a plan-inactive seed, so its slab slot stays
    // UNWRITTEN at entry — the emitted body must never read it.
    //
    // This was a release `@panic` scanning every instr for an `href` OR a
    // `slot_load` naming the slot. The `href` half was unsatisfiable: it is the
    // exact negation of `computeSeedPlan`'s activation clause (same pure
    // predicate, same `kinds`/`slots`/`slot_id_of_ref`/`t.instrs`, nothing
    // mutated in between), evaluated inside `if (isActive) continue` — a literal
    // contradiction. It could never fire.
    //
    // The `slot_load` half rests on a real and separate fact, so it is kept as a
    // debug assert: `.hash_cell` is the only deactivatable kind, and a hash
    // cell's slot is consumed solely through `href.aux` — `recInputGet` is the
    // only site that emits a seed `slot_load` (and the only one that appends to
    // `entry_slots`), while `seedHashCell` stamps aux and emits none. Checking
    // `entry_slots` instead of every instr also makes it O(inputs x entry_slots).
    if (std.debug.runtime_safety) {
        for (t.inputs, 0..) |seed, i| {
            if (seed_plan.isActive(i)) continue;
            std.debug.assert(seed.kind == .hash_cell);
            for (t.entry_slots) |es| std.debug.assert(es != seed.slot);
        }
    }

    // Frameless production path (arena present): reserve the shared trampoline and
    // emit a body that `jmp`s to its shared_exit. Test path (arena == null) keeps the
    // self-framed ABI so the standalone-page unit tests are untouched — and gives a
    // built-in A/B of the two ABIs over the same lowered trace.
    var shared_exit: ?usize = null;
    var tramp_entry: ?usize = null;
    // Link-slot table (doc 17 Increment 2.3), exactly one usize per IR instr index.
    // Allocated only on the frameless production path (the self-framed test page has no
    // shared trampoline to default to and never chains). Every entry defaults to
    // `shared_exit`, so an unarmed exit behaves exactly like 2.1's direct jump — the
    // table is inert until `driveChain` arms a slot. Its address must be stable *before*
    // `lower` bakes `&slots[i]` as an imm64, so it is allocated here and handed in.
    // No reserved trailing cell: the loop-done ORDINARY deopt reaches `shared_exit`
    // through the memory-staged `NativeResult.exit_target` (it must bypass its own
    // `slot[ei]`, which is the EXCLUSIVE linked-materialized exit — P-C option (b)),
    // so `slots.len == n` and every index is a real IR exit slot that `armNativeLink`
    // may legitimately arm.
    // Doc 56 Phase 4: one exit-side cell per instruction (zero = ordinary
    // exit), heap-stable before `lower` bakes `&cells[i]`.
    // Doc 56 Phase 6: the adapters' silent data cells come with them (zero =
    // not promoted); an adapter bakes `&exit_side_metadata_cells[ei]`.
    var exit_side_cells: []usize = &.{};
    var exit_side_metadata_cells: []usize = &.{};
    var keep_exit_side_cells = false;
    defer if (!keep_exit_side_cells) {
        if (exit_side_cells.len > 0) gpa.free(exit_side_cells);
        if (exit_side_metadata_cells.len > 0) gpa.free(exit_side_metadata_cells);
    };
    if (exit_side) {
        exit_side_cells = gpa.alloc(usize, n) catch return null;
        @memset(exit_side_cells, 0);
        exit_side_metadata_cells = gpa.alloc(usize, n) catch return null;
        @memset(exit_side_metadata_cells, 0);
    }
    var slots: []usize = &.{};
    var ret_cont_keys: []u32 = &.{};
    var link_hit_counters: []artifact.LinkHitCounter = &.{};
    var slot_rowless_ok: []u8 = &.{};
    var metadata_cells: []usize = &.{};
    var silent_emissions: []?SilentSiteEmission = &.{};
    if (arena) |ar| {
        // Boxed phi tags use one lowering-only spill each so every source tag is
        // snapshotted before parallel destination writes. Include those cells in
        // the fixed trampoline spill ceiling.
        var boxed_tag_spills: u32 = 0;
        for (t.instrs) |ins| if (ins.op == .phi and ins.aux >= 0 and kinds[ins.b] == .boxed) {
            boxed_tag_spills += 1;
        };
        if (alloc.spill_count + boxed_tag_spills > SPILL_MAX) return null;
        const tr = ar.ensureTrampoline() catch return null;
        shared_exit = tr.shared_exit;
        tramp_entry = tr.entry;
        if (restore_desc) |d| restore_tail = .{
            .desc = d,
            .trampoline = ar.ensureRestoreTrampoline(@intFromPtr(&ngrestore.restoreExit)) catch return null,
        };
        // Doc 63 §5.5: a host call's `guard_native` calls the preflush
        // trampoline through the descriptor.
        if (restore_desc) |d| if (t.host_sites.len != 0) {
            d.preflush = ar.ensurePreflushTrampoline(@intFromPtr(&ngrestore.preflushRecord)) catch return null;
        };
        const slot_count = n + NATIVE_TRANSITION_SLOTS + exit_side_cells.len + @intFromBool(t.isGlue());
        // Five trailing cells are first-class physical links: four keyed
        // return-continuation targets and one continuation-to-head target.
        // Doc 56 Phase 5: a page with the exit-side stub gets one more cell
        // per instruction after the transition cells (`exitSideSlot`), the
        // exit adapters' jump targets. Without the stub the layout is
        // unchanged.
        slots = gpa.alloc(usize, slot_count) catch return null;
        @memset(slots, tr.shared_exit);
        ret_cont_keys = gpa.alloc(u32, RET_CONT_SLOTS) catch {
            gpa.free(slots);
            return null;
        };
        @memset(ret_cont_keys, std.math.maxInt(u32));
        // Doc 54 P2 (+amendment): one row-free hit-counter record per
        // PHYSICAL SLOT, same layout as `slots` — `n` ordinary exit cells
        // (`.sibling_handoff`) then the five transition cells (four
        // `.ret_cont` + the `.call_head`). The emitted hit paths bake
        // record addresses (frame slots) or compute `base + exit_instr*24`
        // (ordinary slots), so the array must be stable before `lower`
        // runs. `gen = 0` never matches a live `episode_gen` (prepare
        // increments before first use, and the gen saturates below maxInt),
        // so every record starts cold.
        link_hit_counters = gpa.alloc(artifact.LinkHitCounter, slot_count) catch {
            gpa.free(ret_cont_keys);
            gpa.free(slots);
            return null;
        };
        for (link_hit_counters, 0..) |*rec, ri| rec.* = .{
            .owner_id = trace_id,
            .kind = @backingInt(@as(artifact.LinkHitKind, if (ri < n)
                .sibling_handoff
            else if (ri < n + RET_CONT_SLOTS)
                .ret_cont
            else if (ri < n + NATIVE_TRANSITION_SLOTS)
                .call_head
            else
                .exit_side)),
        };
        // Doc 54 P2 amendment: the per-slot rowless-follow gate, parallel
        // to `slots` (full length, zero-init = no slot eligible). Written
        // only by `commitSlotMutation`'s paired commit.
        slot_rowless_ok = gpa.alloc(u8, slot_count) catch {
            gpa.free(link_hit_counters);
            gpa.free(ret_cont_keys);
            gpa.free(slots);
            return null;
        };
        @memset(slot_rowless_ok, 0);
        metadata_cells = gpa.alloc(usize, n) catch {
            gpa.free(slot_rowless_ok);
            gpa.free(link_hit_counters);
            gpa.free(ret_cont_keys);
            gpa.free(slots);
            return null;
        };
        @memset(metadata_cells, 0);
        silent_emissions = gpa.alloc(?SilentSiteEmission, n) catch {
            gpa.free(metadata_cells);
            gpa.free(slot_rowless_ok);
            gpa.free(link_hit_counters);
            gpa.free(ret_cont_keys);
            gpa.free(slots);
            return null;
        };
        @memset(silent_emissions, null);
    }
    defer if (silent_emissions.len > 0) gpa.free(silent_emissions);
    var keep_ret_cont_keys = false;
    defer if (ret_cont_keys.len > 0 and !keep_ret_cont_keys) gpa.free(ret_cont_keys);
    var keep_link_hit_counters = false;
    defer if (link_hit_counters.len > 0 and !keep_link_hit_counters) gpa.free(link_hit_counters);
    var keep_slot_rowless_ok = false;
    defer if (slot_rowless_ok.len > 0 and !keep_slot_rowless_ok) gpa.free(slot_rowless_ok);

    var asm_buf = x64.Assembler.init(gpa);
    defer asm_buf.deinit();
    const entry_stubs = lower(gpa, t, trace_id, kinds, &alloc, xalloc, &asm_buf, shared_exit, slots, ret_cont_keys, link_hit_counters, slot_rowless_ok, metadata_cells, silent_emissions, exit_side_cells, seed_ctx, seed_plan, heap, restore_tail) catch |e| {
        if (comptime jitdbg.enabled) dbg_lower_error = e;
        if (metadata_cells.len > 0) gpa.free(metadata_cells);
        if (slots.len > 0) gpa.free(slots);
        return null;
    };
    asm_buf.resolve() catch {
        if (metadata_cells.len > 0) gpa.free(metadata_cells);
        if (slots.len > 0) gpa.free(slots);
        return null;
    };

    var site_count: usize = 0;
    for (silent_emissions) |e| if (e != null) {
        site_count += 1;
    };
    var silent_sites: []SilentSite = &.{};
    if (site_count > 0) {
        silent_sites = gpa.alloc(SilentSite, site_count) catch {
            gpa.free(metadata_cells);
            gpa.free(slots);
            return null;
        };
        var si: usize = 0;
        for (silent_emissions, 0..) |maybe, ei| if (maybe) |em| {
            silent_sites[si] = .{
                .kind = em.kind,
                .exit_instr = @intCast(ei),
                .check_off = @intCast(em.check_off),
                .resume_off = @intCast(em.resume_off),
                .epilogue_off = @intCast(asm_buf.labelOffset(em.epilogue)),
                .metadata_cell = &metadata_cells[ei],
            };
            si += 1;
        };
    }

    const page = if (arena) |a|
        a.alloc(asm_buf.code.items) catch {
            if (silent_sites.len > 0) gpa.free(silent_sites);
            if (metadata_cells.len > 0) gpa.free(metadata_cells);
            if (slots.len > 0) gpa.free(slots);
            return null;
        }
    else
        mapExecutable(asm_buf.code.items) catch {
            if (silent_sites.len > 0) gpa.free(silent_sites);
            if (metadata_cells.len > 0) gpa.free(metadata_cells);
            if (slots.len > 0) gpa.free(slots);
            return null;
        };
    // Resolve the secondary-entry stubs' absolute addresses (base + byte offset). Both
    // live in the same mapped `page`, so they are freed with it — no extra owner.
    const base = @intFromPtr(page.code.ptr);
    const stub_addrs = resolveEntryStubs(entry_stubs, base, page.code.len) catch {
        var invalid_page = page;
        invalid_page.deinit();
        if (silent_sites.len > 0) gpa.free(silent_sites);
        if (metadata_cells.len > 0) gpa.free(metadata_cells);
        if (slots.len > 0) gpa.free(slots);
        return null;
    };
    const linked_entry = stub_addrs.linked_entry;
    const ordinary_entry = stub_addrs.ordinary_entry;
    const glue_caller_next_slot: ?u32 = if (arena != null and t.isGlue())
        @intCast(n + NATIVE_TRANSITION_SLOTS + exit_side_cells.len)
    else
        null;
    const glue_prologue_fail: usize = if (glue_caller_next_slot) |gs| blk: {
        const off = entry_stubs.prologue_fail orelse {
            var invalid_page = page;
            invalid_page.deinit();
            if (silent_sites.len > 0) gpa.free(silent_sites);
            if (metadata_cells.len > 0) gpa.free(metadata_cells);
            if (slots.len > 0) gpa.free(slots);
            return null;
        };
        if (off >= page.code.len) {
            var invalid_page = page;
            invalid_page.deinit();
            if (silent_sites.len > 0) gpa.free(silent_sites);
            if (metadata_cells.len > 0) gpa.free(metadata_cells);
            if (slots.len > 0) gpa.free(slots);
            return null;
        }
        const addr = base + off;
        slots[gs] = addr;
        break :blk addr;
    } else 0;
    // Wiring invariant (2.3b-0/2.3c-0): a frameless production body (arena present ⟺
    // shared_exit set) ALWAYS emits BOTH secondary entries; a self-framed test page
    // never does. Pins that the mechanism produces real secondary entries before an
    // increment arms a slot to them.
    std.debug.assert((arena != null) == (linked_entry != null));
    std.debug.assert((linked_entry != null) == (ordinary_entry != null));
    // Part 1b: every non-glue production page has both proven twins.
    std.debug.assert((stub_addrs.linked_proven_entry != null) == (linked_entry != null and !t.isGlue()));
    std.debug.assert((stub_addrs.linked_proven_entry != null) == (stub_addrs.ordinary_proven_entry != null));
    // Doc 22 §B.4: the plan (source of truth for "this page seeds at entry") and
    // the emitted prologue must agree. This used to be release-asserted over in
    // `stubEnterable`, described there as witnessed by "two independent facts".
    // They are not independent: `seed_hash_exit` is assigned only inside
    // `if (seed_plan.nonEmpty())`, and `stubs.seed_prologue = seed_hash_exit
    // != null` on the single path through `lower` — one fact routed through two
    // fields. As a result that check was a tautology on every real page and
    // could only ever fire on a hand-built test fixture, while costing a branch
    // in a predicate consulted at every arm attempt. Asserted HERE instead,
    // which is where a future conditional-emission path in `lower` would
    // actually break it.
    std.debug.assert(seed_plan.nonEmpty() == entry_stubs.seed_prologue);
    // Doc 56 §4.2 (Phase 1): where each value an exit may need lives. Read
    // off the finished allocation, after emission, so it cannot influence
    // the code. Fail-soft: no map on OOM, like the exit snapshots.
    const exit_locs = exitloc.build(gpa, t, kinds, xalloc) catch ExitLocMap{};
    // Doc 67 §5.3: the slab fact tables, likewise read off the finished
    // allocation and fail-closed (null proves nothing).
    // Doc 87 Phase 2: glue traces use caller-base slot numbering and run an
    // entry wall at `ordinary_entry`, so doc 67's proven-entry skip never
    // applies to edges touching a glue trace.
    const page_facts = if (t.isGlue()) null else factbuild.build(gpa, t, kinds, xalloc, boundary.Skippable.init(t, seed_plan, arena != null));
    keep_exit_side_cells = true;
    keep_restore = true;
    keep_ret_cont_keys = true;
    keep_link_hit_counters = true;
    keep_slot_rowless_ok = true;
    return .{
        .page = page,
        .trampoline_entry = tramp_entry,
        .slots = slots,
        .ret_cont_keys = ret_cont_keys,
        .link_hit_counters = link_hit_counters,
        .slot_rowless_ok = slot_rowless_ok,
        .gpa = gpa,
        .linked_entry = linked_entry,
        .ordinary_entry = ordinary_entry,
        .linked_proven_entry = stub_addrs.linked_proven_entry,
        .ordinary_proven_entry = stub_addrs.ordinary_proven_entry,
        .silent_sites = silent_sites,
        .metadata_cells = metadata_cells,
        .seed_plan = seed_plan,
        .seed_prologue = entry_stubs.seed_prologue,
        .linked_loop_done_ok = entry_stubs.linked_loop_done_ok,
        .has_hash_seed = hhs: {
            for (t.inputs, 0..) |seed, i| {
                if (seed_plan.isActive(i) and seed.kind == .hash_cell) break :hhs true;
            }
            break :hhs false;
        },
        .peeled = t.peeled,
        .peel_marker = t.peel_marker,
        .exit_locs = exit_locs,
        .facts = page_facts,
        .exit_side_cells = exit_side_cells,
        .exit_side_metadata_cells = exit_side_metadata_cells,
        .glue_caller_next_slot = glue_caller_next_slot,
        .glue_prologue_fail = glue_prologue_fail,
        .restore = restore_desc,
        .in_place = alloc.inPlaceCensus(),
    };
}

/// The secondary entry stubs' absolute addresses: `base` plus each byte
/// offset `lower` recorded. An offset outside the page is a lowering bug,
/// reported as an error so the caller frees what it built.
fn resolveEntryStubs(stubs: EntryStubs, base: usize, len: usize) error{InvalidStub}!struct {
    linked_entry: ?usize,
    ordinary_entry: ?usize,
    linked_proven_entry: ?usize,
    ordinary_proven_entry: ?usize,
} {
    const at = struct {
        fn f(off: ?usize, b: usize, n: usize) error{InvalidStub}!?usize {
            const o = off orelse return null;
            if (o >= n) return error.InvalidStub;
            return b + o;
        }
    }.f;
    return .{
        .linked_entry = try at(stubs.linked_entry, base, len),
        .ordinary_entry = try at(stubs.ordinary_entry, base, len),
        .linked_proven_entry = try at(stubs.linked_proven_entry, base, len),
        .ordinary_proven_entry = try at(stubs.ordinary_proven_entry, base, len),
    };
}

/// Doc 89 §6.2: what a record-restoring page's exit tails bake — its
/// restore descriptor and the arena's restore trampoline.
const RestoreTail = struct {
    desc: *const artifact.ExitRestoreDesc,
    trampoline: usize,

    // The descriptor and stubs both walk the body in instruction order.
    // Carry the dense index in snapshot_id until restore replaces it with
    // the public snapshot id. Keep exit_instr intact for the ledger, and
    // rcx live for the raise status (a qword immediate would overlap it).
    fn stamp(self: RestoreTail, a: *x64.Assembler, exit: usize, index: usize) !void {
        if (index >= self.desc.exits.len or self.desc.exits[index].exit_instr != exit) return error.Unsupported;
        try a.movRegImm32(.rax, @intCast(index));
        try a.movMemReg32(.rdx, @offsetOf(NativeResult, "snapshot_id"), .rax);
    }
};

// ---------------------------------------------------------------------------
// Kind proving / admission lives in `nativegen_prove.zig` (file-split
// pass). Re-exported here so every existing `nativegen.X` spelling keeps
// resolving and the move stays behaviour-free.
// ---------------------------------------------------------------------------

const prove = @import("nativegen_prove.zig");
pub const proveKinds = prove.proveKinds;
const isNumKind = prove.isNumKind;
const operandReads = prove.operandReads;

// ---------------------------------------------------------------------------
// Register/slot allocation lives in `nativegen_alloc.zig` (file-split
// pass). Re-exported here so every existing spelling keeps resolving and
// the move stays behaviour-free.
// ---------------------------------------------------------------------------

const ngalloc = @import("nativegen_alloc.zig");
pub const SlotClass = ngalloc.SlotClass;
pub const Alloc = ngalloc.Alloc;
pub const regBit = ngalloc.regBit;
pub const AbiValue = ngalloc.AbiValue;
pub const analyze = ngalloc.analyze;
/// The erroring form, for the jitdbg "unsupported in analyze" probe: its
/// error-return trace names the exact `error.Bail` site.
pub const analyzeInner = ngalloc.analyzeInner;
const jitdbg = @import("jitdbg.zig");
/// Diagnostic only (`-Djit-debug` builds; `void` otherwise): the error the
/// last failed `lower` returned, for the "unsupported after analyze" probe.
/// Read right after the failed compile on the same thread, like
/// `nativegen_prove.dbg_last_idx`.
pub threadlocal var dbg_lower_error: if (jitdbg.enabled) ?anyerror else void = if (jitdbg.enabled) null else {};
const Loc = ngalloc.Loc;
pub const SlotInfo = ngalloc.SlotInfo;
const CALLEE_SAVED_MASK = ngalloc.CALLEE_SAVED_MASK;
const XMM_SCRATCH0 = ngalloc.XMM_SCRATCH0;
const XMM_SCRATCH1 = ngalloc.XMM_SCRATCH1;
const isTransient = ngalloc.isTransient;
const isCommutative = ngalloc.isCommutative;
const locEql = ngalloc.locEql;
const isStringProducerOp = ngalloc.isStringProducerOp;
const isCoalescibleOp = ngalloc.isCoalescibleOp;
const pickReg = ngalloc.pickReg;
const pickRegFrom = ngalloc.pickRegFrom;
const Place = ngalloc.Place;
const locToPlace = ngalloc.locToPlace;
const slotHomePlace = ngalloc.slotHomePlace;
const placeOfRef = ngalloc.placeOfRef;
const ALLOC_ORDER = ngalloc.ALLOC_ORDER;
const XMM_ALLOC_ORDER = ngalloc.XMM_ALLOC_ORDER;
const isCarriedHeapRoot = ngalloc.isCarriedHeapRoot;
const isDynTableRoot = ngalloc.isDynTableRoot;
const isInlineGuardLane = ngalloc.isInlineGuardLane;

const opMayExitInBody = ngalloc.opMayExitInBody;
const BodyCallout = ngalloc.BodyCallout;
const calloutMayCollect = ngalloc.calloutMayCollect;
const bodyCalloutOf = ngalloc.bodyCalloutOf;
const computeSeedPlan = ngalloc.computeSeedPlan;

// ---------------------------------------------------------------------------
// Emission helpers live in `nativegen_emit.zig` (file-split pass).
// Aliased here so `lower`'s call sites stay unchanged and every existing
// `nativegen.X` spelling keeps resolving.
// ---------------------------------------------------------------------------

const emit = @import("nativegen_emit.zig");
pub const boundary = @import("nativegen_boundary.zig");
const ngrestore = @import("nativegen_restore.zig");
const exit_attach = @import("trace_exit_attach.zig");
pub const factbuild = @import("nativegen_factbuild.zig");
pub const slab_facts = @import("nativegen_facts.zig");
const placeToReg = emit.placeToReg;
const regToPlace = emit.regToPlace;
const refBaseReg = emit.refBaseReg;
const ArrayBaseField = emit.ArrayBaseField;
const arrayFieldReg = emit.arrayFieldReg;
const refHomeBaseReg = emit.refHomeBaseReg;
const emitAluRegPlace = emit.emitAluRegPlace;
const emitBinAlu = emit.emitBinAlu;
const emitShift = emit.emitShift;
const emitCompare = emit.emitCompare;
const emitHeapCompare = emit.emitHeapCompare;
const emitFloatCompare = emit.emitFloatCompare;
const emitCompareFlags = emit.emitCompareFlags;
const compareCond = emit.compareCond;
const invertCond = emit.invertCond;
const floatOperandToXmm = emit.floatOperandToXmm;
const emitFloatBinOp = emit.emitFloatBinOp;
const boxedTagSpill = emit.boxedTagSpill;
const snapshotBoxedTags = emit.snapshotBoxedTags;
const flushBoxedSlot = emit.flushBoxedSlot;
const flushSlot = emit.flushSlot;
const movePlace = emit.movePlace;
const Move = emit.Move;
const emitParallelMove = emit.emitParallelMove;
const emitTeardown = emit.emitTeardown;
const emitReturn = emit.emitReturn;
const slotAddr = emit.slotAddr;
const emitLedgerAppend = emit.emitLedgerAppend;
const emitForcedYieldCheck = emit.emitForcedYieldCheck;
const emitSilentEpilogue = emit.emitSilentEpilogue;
const emitSilentCheck = emit.emitSilentCheck;
const nativeExitLabel = emit.nativeExitLabel;
const jccNativeExit = emit.jccNativeExit;
const jmpNativeExit = emit.jmpNativeExit;
const nativeLinkedLoopDoneLabel = emit.nativeLinkedLoopDoneLabel;
const isNumericForLoopDoneGuard = emit.isNumericForLoopDoneGuard;
pub const isCompositeBridgeCandidate = emit.isCompositeBridgeCandidate;
const CALLOUT_SAVED_GP = emit.CALLOUT_SAVED_GP;
const emitCalloutSave = emit.emitCalloutSave;
const emitCopyCalloutReturn = emit.emitCopyCalloutReturn;
const emitCalloutRestore = emit.emitCalloutRestore;
const emitFloatCallout = emit.emitFloatCallout;
const emitFloorCeilCallout = emit.emitFloorCeilCallout;
const emitIntDivMod = emit.emitIntDivMod;
const emitTostrCallout = emit.emitTostrCallout;
const emitSnewCallout = emit.emitSnewCallout;
const emitSconcatCallout = emit.emitSconcatCallout;
const emitScpCallout = emit.emitScpCallout;
const emitMatchCallout = emit.emitMatchCallout;
const emitScapStrCallout = emit.emitScapStrCallout;
const isStrAllocOp = emit.isStrAllocOp;
const emitStr2NumCallout = emit.emitStr2NumCallout;
const emitSgmSetposCallout = emit.emitSgmSetposCallout;
const emitHrefCallout = emit.emitHrefCallout;
const emitTlenCallout = emit.emitTlenCallout;
const emitGuardAbsent = emit.emitGuardAbsent;
const emitTnext = emit.emitTnext;
const emitTset = emit.emitTset;
const emitTsetRun = emit.emitTsetRun;
const emitTinsert = emit.emitTinsert;
const emitTremove = emit.emitTremove;
const emitTmove = emit.emitTmove;
const emitTsort = emit.emitTsort;
const emitHStore = emit.emitHStore;
const emitAStore = emit.emitAStore;
const emitGStore = emit.emitGStore;
const emitLinkedLoopDoneSnapshot = emit.emitLinkedLoopDoneSnapshot;
const emitCompositeBridgeSnapshot = emit.emitCompositeBridgeSnapshot;
const emitCarriedHomesFlush = emit.emitCarriedHomesFlush;

/// Byte offsets (from `page.code.ptr`) of the two frameless secondary entry stubs a
/// production body emits after its exit tables. Both `null` on the self-framed test
/// path (no shared trampoline → no chaining). `compileImpl` resolves them to absolute
/// addresses against the mapped page.
const EntryStubs = struct {
    linked_entry: ?usize = null,
    ordinary_entry: ?usize = null,
    /// Doc 89 §6.15 part 1b: the proven twins, on non-glue production pages.
    linked_proven_entry: ?usize = null,
    ordinary_proven_entry: ?usize = null,
    prologue_fail: ?usize = null,
    /// Doc 22 §B.4: whether `lower` actually emitted the seed prologue at
    /// `body_entry`. Recorded from emission itself (`seed_hash_exit != null`),
    /// NOT recomputed from the plan, so `stubEnterable`'s release-assert
    /// `seed_plan.nonEmpty() == seed_prologue` checks two independent facts.
    seed_prologue: bool = false,
    /// Whether every numeric-for loop-done guard got its linked branch
    /// (`TraceCode.loopDoneFlushSupported`). Recorded from emission itself.
    linked_loop_done_ok: bool = true,
};

/// Doc 55 §2d: one promotable exit's permanent silent check (`emitSilentCheck`):
/// where the check starts, where its reporting fall-through resumes, and the
/// out-of-line epilogue it branches to.
const SilentSiteEmission = struct {
    kind: SilentSiteKind,
    check_off: usize,
    resume_off: usize,
    epilogue: x64.Label,
};

/// Emit `ei`'s silent check and record it. Called at the exact point where the
/// kind's state materialization is complete and its reporting path begins.
/// Doc 89 §6.14: a committed peeled page, whose entry-replay exit only the
/// pre-roll reaches (its homes hold the entry state; nothing to flush).
fn peeledCommitted(t: *const Trace) bool {
    return t.peeled and t.deopt_mode == .committed;
}

fn emitSilentSite(a: *x64.Assembler, silent_emissions: []?SilentSiteEmission, metadata_cells: []usize, ei: usize, kind: SilentSiteKind) !void {
    const silent = try a.label();
    const check_off = try emitSilentCheck(a, &metadata_cells[ei], silent);
    silent_emissions[ei] = .{ .kind = kind, .check_off = check_off, .resume_off = a.code.items.len, .epilogue = silent };
}

/// [RV-1] Hoisted type guards (all before any home load → no home is live if
/// one fails). A failure returns 0 without touching regs[]. An int slot
/// checks TAG_INT; a `.ptr` (table) slot checks TAG_HEAP (its table type and
/// lane are verified after the pointer is loaded). Which slots are checked,
/// and against what, is `boundary.entryTag` / `entryPin`, the calls the
/// entry facts come from. `skippable_part` picks the slots `skippable`
/// admits (doc 89 §6.15 part 1b) or the rest.
fn emitEntryChecks(a: *x64.Assembler, alloc: *const Alloc, skippable: boundary.Skippable, skippable_part: bool, contract: boundary.GlueContract, prologue_fail: x64.Label) !void {
    for (alloc.slots) |s| {
        const tag = boundary.entryTag(s) orelse continue;
        if (skippable.slot(s.slot) != skippable_part) continue;
        // Doc 89 §6.15 link contract part 4: a glue's entry wall checked it.
        if (contract.coversTag(s)) continue;
        // tag lane: `tags[slot]` at rdi+slot (scale-1, free).
        try a.cmpByteMemImm(.rdi, @as(i32, s.slot), tag);
        try a.jcc(.ne, prologue_fail);
        if (boundary.entryPin(s)) |p| {
            try a.cmpQwordMemImm8(.rsi, @as(i32, s.slot) * 8, @intFromBool(p));
            try a.jcc(.ne, prologue_fail);
        }
    }
}

/// Lower a proven trace to machine code (cut-2). ABI: rdi = tags base, rsi = payloads
/// base (the SoA register file's two lanes), rdx = native result out-param, rbx =
/// committed counter, rax/rcx = scratch. A `.loop` trace may give rdi/rsi/rdx to body
/// values (`ngalloc.AbiValue`); the exit stubs restore them, and the code after a stub
/// head reads values through `xalloc` (`Alloc.exitView`, or `alloc` itself). Loop-carried/invariant slots live in registers
/// across iterations (loaded + type-guarded once in the prologue); `regs[]` is written
/// only on a side-exit (the single snapshot) or for write-only slots at the back-edge.
fn lower(gpa: std.mem.Allocator, t: *const Trace, trace_id: u32, kinds: []const Kind, alloc: *const Alloc, xalloc: *const Alloc, a: *x64.Assembler, shared_exit: ?usize, slots: []usize, ret_cont_keys: []u32, link_hit_counters: []artifact.LinkHitCounter, slot_rowless_ok: []u8, metadata_cells: []usize, silent_emissions: []?SilentSiteEmission, exit_side_cells: []usize, seed_ctx: ?*const NativeSeedCtx, seed_plan: SeedPlan, heap: ?*gc.Heap, restore_tail: ?RestoreTail) !EntryStubs {
    const exit_labels = try gpa.alloc(?x64.Label, t.instrs.len);
    defer gpa.free(exit_labels);
    @memset(exit_labels, null);
    const linked_loop_done_labels = try gpa.alloc(?x64.Label, t.instrs.len);
    defer gpa.free(linked_loop_done_labels);
    @memset(linked_loop_done_labels, null);

    // Doc 45 D6 / doc 89 §6.17: an `inline_effects` page's exit restores
    // its record through the page's descriptor from the committed tail,
    // like any committed exit, or from the raise tail (the ledger kind is
    // a per-tail baked constant). The stub of an op that can raise stores
    // its failure word in `runtime_error` (0 for a helper decline; the
    // Status for a tnew / string-helper OOM) and picks the tail on it.
    const inline_effects = t.inline_effects;
    const raise_tail: ?x64.Label = if (inline_effects and restore_tail != null) try a.label() else null;

    // Callee-saved registers we clobber — as a home OR as a transient — must be
    // preserved across the call. `used_callee_saved` already ORs both; iterate a fixed
    // order so push/pop pair up. (Homing only the slot homes here was a latent bug: a
    // linear-scan transient landing in rbp/r12–r15 was clobbered unsaved → SEGV on
    // return once the host actually relied on that register.)
    var callee: [ALLOC_ORDER.len]Reg = undefined;
    var callee_len: usize = 0;
    for (ALLOC_ORDER) |r| {
        if ((regBit(r) & CALLEE_SAVED_MASK) != 0 and (alloc.used_callee_saved & regBit(r)) != 0) {
            callee[callee_len] = r;
            callee_len += 1;
        }
    }

    // Frame = compacted spill area plus one cell per boxed source tag. These tags
    // must survive arbitrary body stores until a one-shot terminal snapshot.
    var boxed_tag_count: u32 = 0;
    for (kinds) |kind| if (kind == .boxed) {
        boxed_tag_count += 1;
    };
    const pushes = 1 + callee_len; // rbx + callee-saved homes
    const frame: i32 = @intCast(std.mem.alignForward(usize, pushes * 8 + (alloc.spill_count + boxed_tag_count) * 8, 16) - pushes * 8);

    // Prologue: save rbx + callee-saved homes, completed = 0, reserve the frame.
    // Frameless (production): the shared trampoline already saved ALL callee-saved,
    // zeroed rbx, and reserved SPILL_MAX*8 of spill area, so the body starts directly
    // at the hoisted guards below. `[rsp + idx*8]` spill addressing is identical
    // (idx < SPILL_MAX, guaranteed by the compileImpl bail); `frame`/`callee` are
    // computed above but used only by the self-framed epilogue.
    if (shared_exit == null) {
        try a.push(.rbx);
        for (callee[0..callee_len]) |r| try a.push(r);
        try a.xorRegReg(.rbx, .rbx);
        if (frame > 0) try a.subRegImm32(.rsp, frame);
    }

    // 2.3b-0 (doc 17): `body_entry` — the trace's real entry, reached fresh from the
    // trampoline (`page.code.ptr`) OR fallen-through from the `linked_entry` stub
    // emitted at the end (which presets `linked_loop_done` for a chained handoff).
    const body_entry = try a.label();
    a.bind(body_entry);
    // Snapshot the entry value of the `rbx` iteration counter into the result so the
    // Zig wrapper can recover this body's OWN committed count as
    // `completed − entry_rbx`. This is the first body instruction (rbx is already
    // zeroed — trampoline for frameless, the `xor` above for self-framed). A child
    // entered via `linked_entry` (2.3b-1) inherits the parent's cumulative `rbx` —
    // recorded here, subtracted out by the wrapper. rdx holds `*NativeResult` for the
    // whole body. Un-fused, rbx = 0, so this stores 0 and `local_completed ==
    // completed` (asserted in the wrapper).
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "entry_rbx"), .rbx);

    const loop_top = try a.label();
    const deopt_exit = try a.label();
    const prologue_fail = try a.label();
    const glue_caller_miss = try a.label();
    // Doc 89 §6.15 link contract part 4: a glue wall's decline at the motion
    // permission or the unicode pin; it stamps `glue_motion_held` and joins
    // `prologue_fail`'s tail.
    const glue_motion_decline = try a.label();
    const prologue_fail_tail = try a.label();

    // Doc 87 Phase 3 / 5c: inline Shape A glue entry wall + caller-base pointer
    // shift. Must precede `emitAbiPark` and `seed_plan`: on caller-pin miss we
    // tail-dispatch through `glue_caller_next` (defaulting to `prologue_fail`),
    // and on shape/wall decline we jump straight to `prologue_fail` — both with
    // `rdi`/`rsi`/`rdx`/`rbx` untouched and no frame mutated.
    if (t.glue) |gm| {
        const ctx = seed_ctx.?;
        const miss_label = if (shared_exit != null) glue_caller_miss else prologue_fail;
        try emit.emitInlineGlueEnter(a, ctx, ctx.frame_abi.?, t, gm, seed_plan, prologue_fail, glue_motion_decline, miss_label);
    }

    // Doc 89 §6.15 part 1b: the entry checks on skippable slots run first,
    // then `proven`, where a proven stub (an arm whose parent exit proved
    // exactly these checks) joins. They read `rdi`/`rsi` in place and touch
    // no cell, so they may precede the park, and no seed writes their slots.
    // A failure here declines before the seed runs. The checks on the other
    // slots (a seeded page's seed slots and the slots above its frame) stay
    // after the seed, below.
    const skippable = boundary.Skippable.init(t, seed_plan, shared_exit != null);
    // Doc 89 §6.15 link contract part 4: what a glue's entry wall checked
    // (every entry of a glue page runs the wall: it has no proven twins).
    const contract = boundary.GlueContract.init(t, seed_plan);
    try emitEntryChecks(a, alloc, skippable, true, contract, prologue_fail);
    const proven = try a.label();
    a.bind(proven);

    // Doc 63 (register pressure, item 3): the ABI registers this trace gave
    // to body values go to their cells; the prologue below still reads them
    // in place (only transients take them, and it runs before any of those
    // is defined).
    try emit.emitAbiPark(a, alloc);
    // Doc 77: the `.loop` back-edge's interrupt exit; bound after the
    // prologue-fail stub iff a back-edge referenced it.
    const interrupt_exit = try a.label();
    var interrupt_used = false;

    // Doc 22 §B.2: the SEED PROLOGUE. A seeded page resolves its own entry inputs
    // (upvalue / global / hash_cell seeds) by calling the VM's C-ABI seeding twin
    // (`NativeSeedCtx.seed_fn` → interp.zig `nativeSeedFn`) before anything reads
    // the slab — the hoisted tag guards below ([RV-1]) read `tags[slot]` for the
    // seeded slots, so the callout MUST precede them. Emitted iff the plan is
    // non-empty (`compileImpl` bailed when the ctx was missing, so `seed_ctx.?` is
    // guaranteed here — the §B.4 invariant `plan.nonEmpty() ⟺ prologue-present` is
    // definitional). Every entry runs it: fresh trampoline entries AND fused hops
    // through LINKED_ENTRY/ORDINARY_ENTRY (both fall into `body_entry`) — inert for
    // the latter until B-iv opens the arm gates to seeded pages.
    //
    // Register bracket: at `body_entry` only rdi (tags), rsi (payloads) and rdx
    // (*NativeResult) are live caller-saved regs — no home is loaded yet, all XMM
    // are dead, and rbx (the cumulative counter) is callee-saved so the C call
    // preserves it. Three pushes take rsp from ≡8 (mod 16, the body's invariant —
    // see emitHrefCallout) to ≡0, so the call site is aligned with no fixup.
    var seed_hash_exit: ?x64.Label = null;
    var seed_capacity_exit: ?x64.Label = null;
    var seed_mismatch_exit: ?x64.Label = null;
    var seed_fallback_stub: ?struct { fallback_l: x64.Label, seed_ok: x64.Label } = null;
    if (seed_plan.nonEmpty()) {
        const ctx = seed_ctx.?;
        const hash_l = try a.label();
        const cap_l = try a.label();
        const mismatch_l = try a.label();
        const seed_ok = try a.label();
        try emitEntryClosures(a, ctx, t, seed_plan, cap_l);
        if (canInlineSeeds(t, seed_plan, ctx)) |count| {
            const fallback_l = try a.label();
            const used_fallback = try emitInlineSeedPrologue(a, ctx, t, seed_plan, count, cap_l, mismatch_l, fallback_l);
            a.bind(seed_ok);
            if (used_fallback) {
                seed_fallback_stub = .{ .fallback_l = fallback_l, .seed_ok = seed_ok };
            }
        } else {
            try emitSeedCallout(a, ctx, t, seed_plan, seed_ok, hash_l, cap_l, mismatch_l);
            a.bind(seed_ok);
        }
        seed_hash_exit = hash_l;
        seed_capacity_exit = cap_l;
        seed_mismatch_exit = mismatch_l;
    }

    // [RV-1] the entry checks on the slots that are not skippable (part 1b:
    // after the seed that writes them), then the hoisted slot loads.
    try emitEntryChecks(a, alloc, skippable, false, contract, prologue_fail);
    // Boxed tags are immutable source state for the whole one-shot body. Taking
    // this snapshot only after every hoisted guard passed preserves the strict
    // prologue-failure contract: failed entry leaves regs[] byte-identical.
    try snapshotBoxedTags(a, t, kinds, alloc);
    for (alloc.slots) |s| {
        if (s.class.homeless()) continue;
        if (s.kind == .none) continue; // doc 45 D6: no home to load into
        if (s.pin_only) continue; // doc 57: checked in memory above, no home
        // payload lane: `payloads[slot]` at rsi+slot*8 (scale-8, free).
        const off: i32 = @as(i32, s.slot) * 8;
        switch (slotHomePlace(s)) {
            .reg => |r| try a.movRegMem(r, .rsi, off),
            .xmm => |x| try a.movsdRegMem(x, .rsi, off), // float slot: load the double
            .mem => |m| {
                // A table with a cell home is loaded with its checks below.
                if (s.kind == .ptr) continue;
                // A slab home is the payload cell itself: nothing to copy.
                if (m.base == .rsi) continue;
                // GP/spill raw 8-byte load (int/bool, and a spilled float — bits
                // are bits, so a spilled float reuses the raw round-trip).
                try a.movRegMem(.rax, .rsi, off);
                try a.movMemReg(.rsp, m.frameDisp(), .rax);
            },
            .imm, .fk => unreachable, // a slot home is a register or a cell
        }
    }
    // [C2-prologue] For each `.ptr` table slot the pointer is now in its home; verify
    // the object is a table and its array lane matches the recorded lane — once, here,
    // since neither changes within a native run (the read path never widens). A miss
    // returns 0 (regs[] untouched). The bool-lane is the only lane proveKinds admits.
    for (alloc.slots) |s| {
        if (s.class.homeless() or s.kind != .ptr) continue;
        const preg: Reg = switch (slotHomePlace(s)) {
            .reg => |r| r,
            .mem => |m| blk: {
                // A cell home (a prologue-only table that gave up its
                // register, or one spilled under pressure) is loaded here,
                // so its checks and base loads read it from rax. A slab
                // home is the payload cell itself, so there is no copy.
                try a.movRegMem(.rax, .rsi, @as(i32, s.slot) * 8);
                if (m.base != .rsi) try a.movMemReg(.rsp, m.frameDisp(), .rax);
                break :blk .rax;
            },
            .xmm, .imm, .fk => unreachable, // a table is a GP value in a register or a cell
        };
        // Doc 89 §6.15 link contract part 4: a glue's wall proved it.
        if (!contract.coversObject(s.slot, .table)) {
            try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, TABLE_TYPE);
            try a.jcc(.ne, prologue_fail);
        }
        // [chunk 2a] The table must have NO metatable unless every guard on
        // it carries `GUARD_TABLE_ANY_META` (`s.meta_ok`, doc 77 §4.1). If
        // `setmetatable` added one between trace entries, the raw load/store
        // would skip `__index`/`__newindex` — so side-exit to tier-0 (full
        // dispatch) when `metatable != null`. Checked once in the prologue:
        // nothing on a trace sets a metatable (`setmetatable` is not a
        // recorded builtin, doc 77 §4.2), so it cannot change *within* a
        // single native run.
        if (!s.meta_ok) {
            try a.cmpQwordMemImm8(preg, METATABLE_OFF, 0);
            try a.jcc(.ne, prologue_fail);
        }
        // A table the trace stores into must not be frozen (doc 76 §5). Once,
        // here, like the metatable: freezing is a library call, never part
        // of a native run.
        if (s.writable) {
            // Certified hash overwrites must first pass through Table.set.
            try a.testByteMemImm(preg, @offsetOf(object.GcHeader, "flags"), object.GcHeader.slow_store_flags);
            try a.jcc(.ne, prologue_fail);
        }
        // A fused store's container must be marked `no_grid` (doc 14). Once:
        // nothing clears the mark.
        if (s.no_grid) {
            try a.cmpByteMemImm(preg, NO_GRID_OFF, 0);
            try a.jcc(.e, prologue_fail);
        }
        // Default non-grid guard (`array.lane != .grid`) unless every covering
        // `guard_table` opted in to `GUARD_TABLE_ALLOW_GRID`, `s.no_grid` already
        // proves `!isGrid()`, or a hoisted prologue `s.lane` check already pinned
        // a non-grid lane. Also emit when `lane_in_body` deferred the lane check
        // (one-shot anchors), otherwise an earlier op before the lane guard
        // would skip the `.grid` check.
        if (s.not_grid and !s.no_grid and (s.lane < 0 or s.lane == GRID_LANE or s.lane_in_body)) {
            try a.cmpByteMemImm(preg, ArrLayout.array_base + ArrLayout.lane, GRID_LANE);
            try a.jcc(.e, prologue_fail);
        }
        // Lane check only for array-accessed tables (s.lane >= 0). A hash-only table
        // (H1: href, no aref) has no pinned lane — skip it; the type + metatable checks
        // above already cover the hash path's validity, and the cell pointer was
        // resolved + validated per-entry by seedTraceInputs.
        if (s.lane >= 0 and !s.lane_in_body) {
            try a.cmpByteMemImm(preg, ArrLayout.array_base + ArrLayout.lane, @intCast(s.lane));
            try a.jcc(.ne, prologue_fail);
        }
        // Grid table (doc 14): the lane check above already proved `array.lane ==
        // .grid` (s.lane == GRID_LANE). Additionally pin the cell element lane and the
        // row stride the recorder folded — gcell's flat-index math uses `stride` as an
        // immediate and gload/gstore use the `grid_elem` width, both sound for the run
        // only if these still match. A grow/widen between entries side-exits here.
        if (s.grid_elem >= 0) {
            try a.cmpByteMemImm(preg, ArrLayout.array_base + ArrLayout.grid_elem, @intCast(s.grid_elem));
            try a.jcc(.ne, prologue_fail);
            // stride is a usize field; the recorder aborted any stride > maxInt(i32),
            // so s.grid_stride fits an imm32 and the full-width compare is exact (a
            // runtime stride grown past i32 simply won't equal it → side-exit).
            try a.movRegMem(.rax, preg, ArrLayout.array_base + ArrLayout.stride);
            try a.cmpRegImm32(.rax, s.grid_stride);
            try a.jcc(.ne, prologue_fail);
            // The stride load reused rax; a cell home reloads the pointer.
            if (preg == .rax) _ = try refHomeBaseReg(a, s, .rax);
        }
        // [Phase 2] Materialize the invariant array bases ONCE, now that the
        // slot is proven a table of the recorded lane. `data`/`present`
        // pointers and `len` are fixed for the whole native run (B5), so they
        // live in dedicated registers and the body reads them instead of
        // re-loading `[tbreg+field]` per iteration. Each home is a
        // callee-saved register (never rax), so the pointer survives the
        // loads. A slot with no reserved home keeps the per-iteration load.
        if (s.data_home) |r| try a.movRegMem(r, preg, ArrLayout.array_base + ArrLayout.data);
        if (s.present_home) |r| try a.movRegMem(r, preg, ArrLayout.array_base + ArrLayout.present);
        if (s.len_home) |r| try a.movRegMem(r, preg, ArrLayout.array_base + ArrLayout.asize);
    }

    // [U1-prologue] For each `.func` slot the callee pointer is now in its home;
    // verify it is a Lua closure of the recorded `Proto.id` — the cross-frame
    // snapshot guard, checked once here (the upvalue/global cell is re-resolved and
    // re-seeded each entry, so it cannot change within a single native run; a
    // `set_upval`/`set_global` in the traced region aborts recording). A miss returns
    // 0 (regs[] untouched), side-exiting to tier-0 which really pushes the call frame
    // and re-runs the iteration. Byte-identical to irinterp's `guard_func` arm: heap
    // + type==function + `closure.proto.id == aux`.
    for (alloc.slots) |s| {
        if (s.class.homeless() or s.kind != .func) continue;
        const preg = try refHomeBaseReg(a, s, .rax);
        // header.type == function (the payload is a TAG_HEAP `*GcHeader`).
        try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, FUNCTION_TYPE);
        try a.jcc(.ne, prologue_fail);
        // proto = [closure + CLOSURE_PROTO_OFF]; then proto.id == recorded id. rax is
        // a free scratch here (never a home); it may also BE `preg` for a spilled home
        // (refHomeBaseReg loaded the closure into rax), and overwriting it with the
        // proto pointer is fine — the closure pointer is dead after this load.
        try a.movRegMem(.rax, preg, CLOSURE_PROTO_OFF);
        try a.cmpDwordMemImm(.rax, PROTO_ID_OFF, s.func_id);
        try a.jcc(.ne, prologue_fail);
    }

    // [guard_builtin prologue] For each `.native` slot the callee pointer is now in its
    // home; verify it is a host native carrying exactly the recorded `RecordedBuiltin` tag
    // — the pure-builtin identity guard, checked once here (the upvalue/global cell is
    // re-resolved + re-seeded each entry, so it cannot change within a native run; a
    // `set_upval`/`set_global` in the traced region aborts recording). A miss returns 0
    // (regs[] untouched), side-exiting to tier-0 which really pushes the call frame and
    // re-runs the iteration. Byte-identical to irinterp's `guard_builtin` arm: heap +
    // type==native + `native.recorded == @enumFromInt(tag)`. The `recorded` field is a 2-byte
    // `?RecordedBuiltin` laid out `[payload, has_value]`, so the non-null check is the flag
    // byte == 1 and the identity check is the payload byte == tag.
    for (alloc.slots) |s| {
        if (s.class.homeless() or s.kind != .native) continue;
        const preg = try refHomeBaseReg(a, s, .rax);
        // header.type == native (the payload is a TAG_HEAP `*GcHeader`).
        try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, NATIVE_TYPE);
        try a.jcc(.ne, prologue_fail);
        // `recorded` non-null (flag byte == 1) AND payload ordinal == recorded tag.
        try a.cmpByteMemImm(preg, NATIVE_RECORDED_OFF + 1, 1);
        try a.jcc(.ne, prologue_fail);
        try a.cmpByteMemImm(preg, NATIVE_RECORDED_OFF, @intCast(s.recorded_tag));
        try a.jcc(.ne, prologue_fail);
    }

    // [guard_string prologue — doc 24 c3 + doc 30 c4b] For each string-pinned
    // slot (a `guard_string`-covered `.heap` slot_load, tagged `is_string` by
    // analyzeInner — invariant OR carried) the pointer is now in its home; the
    // [RV-1] tag-lane check above proved TAG_HEAP, so this pins the object's
    // TYPE — byte-identical to irinterp's `guard_string` arm — once per entry.
    // For an INVARIANT slot that covers the whole run (read-only). For a
    // CARRIED slot it covers iteration 1 only, and iterations 2+ hold a
    // static string-producer result (the c4b classification proof), so
    // string-ness still holds with no per-iteration check. A miss returns 0
    // (regs[] untouched), side-exiting to tier-0 which re-observes and aborts
    // or re-guards.
    for (alloc.slots) |s| {
        if (s.class.homeless() or !s.is_string) continue;
        if (contract.coversObject(s.slot, .string)) continue; // part 4: the glue wall pinned it
        const preg = try refHomeBaseReg(a, s, .rax);
        try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, STRING_TYPE);
        try a.jcc(.ne, prologue_fail);
    }

    // Doc 94: invariant bytes inputs need only one subtype check per entry.
    for (alloc.slots) |s| {
        if (s.class.homeless() or !s.is_bytes) continue;
        if (contract.coversObject(s.slot, .bytes)) continue;
        const preg = try refHomeBaseReg(a, s, .rax);
        try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, layout.BYTES_TYPE);
        try a.jcc(.ne, prologue_fail);
    }

    // Phase E1/E2: with a preheader marker the run-once region (instructions before
    // it) is emitted by the body loop below but lands physically *before* loop_top —
    // so the bind is deferred to the `.preheader` arm. Without a marker the whole
    // trace is the body and loop_top binds here (byte-identical to pre-E1).
    var marker_idx: ?usize = null;
    for (t.instrs, 0..) |ins, i| {
        if (ins.op == .preheader) {
            marker_idx = i;
            break;
        }
    }
    if (marker_idx == null) a.bind(loop_top);

    for (t.instrs, 0..) |ins, i| {
        switch (ins.op) {
            // slot_load: hoisted to the prologue (loop-invariant). guard_int: either
            // hoisted (slot_load operand → one prologue tag-check) or a proven-int
            // derived guard that's statically redundant — both emit nothing here.
            // guard_table/guard_lane: hoisted to the prologue table checks (the lane
            // never changes within a native run) — nothing here either.
            // guard_float joins the hoisted/redundant no-ops: a guard on a slot_load is
            // the prologue TAG_FLOAT tag-check; a guard on a derived float is statically
            // discharged (proveKinds proved the kind) — both emit nothing here.
            // guard_func joins the hoisted no-ops: the closure identity check is in
            // the prologue (loop-invariant snapshot), so nothing here.
            // guard_hash (H1) joins the hoisted/redundant no-ops: the structural
            // recheck happens at entry in `seedTraceInputs` (a failed cell resolve
            // routes the entry to tier-1a, never native) and per-iteration in the
            // `hload` tag-check, so in the native body it emits nothing.
            // guard_grid/guard_stride (doc 14): the grid structural guards, hoisted to
            // the prologue grid-elem/stride checks (invariant within a native run) —
            // nothing here, exactly like guard_table/guard_lane.
            .slot_load, .guard_int, .guard_float, .guard_grid, .guard_stride => {},
            // guard_builtin: a hoisted no-op for the invariant `.native` callee
            // snapshot (the prologue's native-identity check). For a
            // `.heap`-kinded operand — doc 85's native read out of a table,
            // `math.floor` — the same three compares run here, every
            // iteration: header.type == native, `recorded` non-null (flag
            // byte == 1), payload ordinal == the recorded tag. Byte-identical
            // to irinterp's `guard_builtin` arm.
            .guard_builtin => {
                if (kinds[ins.a] == .heap) {
                    const nreg = try refBaseReg(a, alloc, ins.a, .rax);
                    try a.cmpByteMemImm(nreg, HEADER_TYPE_OFF, NATIVE_TYPE);
                    try jccNativeExit(a, exit_labels, i, .ne); // not a native → side-exit
                    try a.cmpByteMemImm(nreg, NATIVE_RECORDED_OFF + 1, 1);
                    try jccNativeExit(a, exit_labels, i, .ne); // no recorder arm → side-exit
                    try a.cmpByteMemImm(nreg, NATIVE_RECORDED_OFF, @intCast(ins.aux));
                    try jccNativeExit(a, exit_labels, i, .ne); // another builtin → side-exit
                }
                // else: `.native` → prologue-hoisted, no-op
            },
            // guard_string (doc 24 c3): a no-op on a slot_load (the prologue's
            // `header.type == string` pin) and on a proven-string producer
            // (statically discharged). On a heap value read out of a table
            // (doc 85) the load proved only TAG_HEAP, so the type is checked
            // here, every iteration.
            .guard_string => {
                if (prove.isLoadedHeapRef(t, kinds, ins.a)) {
                    const sreg = try refBaseReg(a, alloc, ins.a, .rax);
                    try a.cmpByteMemImm(sreg, HEADER_TYPE_OFF, STRING_TYPE);
                    try jccNativeExit(a, exit_labels, i, .ne); // not a string → side-exit
                }
            },
            .guard_bytes => {
                if (ngalloc.bytesGuardInBody(t, alloc.slots, alloc.slot_id_of_ref, ins.a)) {
                    const preg = try refBaseReg(a, alloc, ins.a, .rax);
                    try a.cmpByteMemImm(preg, HEADER_TYPE_OFF, layout.BYTES_TYPE);
                    try jccNativeExit(a, exit_labels, i, .ne);
                }
            },
            // guard_lane: hoisted no-op for an invariant `.ptr` root (the prologue
            // compares the lane byte once). For a per-iteration root — doc 43
            // P3's hload'd table field, or a carried-heap slot (doc 63
            // §5.10.7) — compare `array.lane` inline
            // against the recorded lane ordinal, side-exiting on mismatch (the
            // loaded table may be a different table each iteration, or the same
            // table rehashed to a different lane).
            .guard_lane => {
                if (isInlineGuardLane(kinds, alloc.slots, alloc.slot_id_of_ref, ins.a)) {
                    const tbreg = try refBaseReg(a, alloc, ins.a, .rax);
                    try a.cmpByteMemImm(tbreg, ArrLayout.array_base + ArrLayout.lane, @intCast(ins.aux));
                    try jccNativeExit(a, exit_labels, i, .ne); // lane changed → side-exit
                }
                // else: `.ptr` → prologue-hoisted, no-op
            },
            // guard_func: hoisted no-op for the invariant `.func` callee snapshot
            // (prologue closure/proto-id check). For a `.heap`-kinded operand —
            // doc 43 P2's function-field hload — emit the per-iteration identity
            // check inline: GcHeader.type == function, then proto.id == aux (the
            // recorded stable id; ids survive keyframe restore, pointers do not).
            // Mirrors the prologue check (`stubEnterable`'s func arm) and the
            // dynamic guard_table below. Base resolves through scratch rcx so rax
            // stays free for the proto pointer.
            .guard_func => {
                if (kinds[ins.a] == .heap) {
                    const freg = try refBaseReg(a, alloc, ins.a, .rcx);
                    try a.cmpByteMemImm(freg, HEADER_TYPE_OFF, FUNCTION_TYPE);
                    try jccNativeExit(a, exit_labels, i, .ne); // not a closure → side-exit
                    try a.movRegMem(.rax, freg, CLOSURE_PROTO_OFF);
                    try a.cmpDwordMemImm(.rax, PROTO_ID_OFF, @bitCast(ins.aux));
                    try jccNativeExit(a, exit_labels, i, .ne); // different proto → side-exit
                }
                // else: `.func` → prologue-hoisted, no-op
            },
            // guard_table: hoisted no-op for invariant `.ptr` operands (prologue
            // checks). For per-iteration roots — a `.heap`-kind VALUE_LANE aload
            // result, or a carried-heap slot whose home the back-edge φ shuffle
            // refreshes (doc 22 §A.1) — emit per-iteration type + metatable checks
            // against the CURRENT table.
            .guard_table => {
                if (isDynTableRoot(kinds, alloc.slots, alloc.slot_id_of_ref, ins.a)) {
                    const tbl_reg = try refBaseReg(a, alloc, ins.a, .rax);
                    // Check GcHeader.type == TABLE_TYPE
                    try a.cmpByteMemImm(tbl_reg, HEADER_TYPE_OFF, TABLE_TYPE);
                    try jccNativeExit(a, exit_labels, i, .ne);
                    // Check Table.metatable == null (metatable field is at a
                    // known offset from *GcHeader since header is the first
                    // field), unless the guard allows one (doc 77 §4.1).
                    if (ins.aux & trace.GUARD_TABLE_ANY_META == 0) {
                        try a.cmpQwordMemImm8(tbl_reg, METATABLE_OFF, 0);
                        try jccNativeExit(a, exit_labels, i, .ne);
                    }
                    // A store's guard: not frozen (doc 76 §5).
                    if (ins.aux & trace.GUARD_TABLE_WRITABLE != 0) {
                        try a.testByteMemImm(tbl_reg, @offsetOf(object.GcHeader, "flags"), object.GcHeader.slow_store_flags);
                        try jccNativeExit(a, exit_labels, i, .ne);
                    }
                    // A fused store's container: marked `no_grid`.
                    if (ins.aux & trace.GUARD_TABLE_NO_GRID != 0) {
                        try a.cmpByteMemImm(tbl_reg, NO_GRID_OFF, 0);
                        try jccNativeExit(a, exit_labels, i, .e);
                    }
                    if (ins.aux & trace.GUARD_TABLE_ALLOW_GRID == 0 and ins.aux & trace.GUARD_TABLE_NO_GRID == 0) {
                        try a.cmpByteMemImm(tbl_reg, ArrLayout.array_base + ArrLayout.lane, GRID_LANE);
                        try jccNativeExit(a, exit_labels, i, .e);
                    }
                }
                // else: .ptr → prologue-hoisted, no-op
            },
            // guard_hash: for an invariant `.ptr`-rooted href, the seed validation
            // covers it (no-op). For a dynamically-rooted href (`.heap` aload result
            // or carried-heap slot), emit the per-iteration hash.count() check.
            .guard_hash => {
                const href_ins = t.instrs[ins.a];
                if (ngalloc.isDynHref(t, kinds, alloc.slots, alloc.slot_id_of_ref, ins.a)) {
                    // Load the element table's *GcHeader (the href's table operand).
                    const tbl_reg = try refBaseReg(a, alloc, href_ins.a, .rax);
                    // Compare hash.count() (u32) against the recorded population.
                    try a.cmpDwordMemImm(tbl_reg, HASH_SIZE_FROM_HEADER, @intCast(ins.aux));
                    try jccNativeExit(a, exit_labels, i, .ne);
                }
                // else: .ptr → seed-validated, no-op
            },
            .konst => {
                // H1: a `.none`-kind konst is an interned heap-string href key. href
                // reads the seeded cell, not the key, so the key carries no native
                // value — emit nothing (analyze gave it a dead Loc nothing reads).
                if (kinds[i] == .none) continue;
                const bits = t.consts[@intCast(ins.aux)].payload.bits;
                switch (placeOfRef(alloc, i)) {
                    .reg => |r| try a.movRegImm64(r, @bitCast(bits)),
                    // A float konst is always `.fk`: its readers take the pool cell.
                    .xmm => unreachable,
                    .mem => |m| {
                        // A spilled wide int konst: raw 8-byte store.
                        try a.movRegImm64(.rax, @bitCast(bits));
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    // Each reader takes it as an operand.
                    .imm, .fk => {},
                }
            },
            .add, .sub, .mul, .div, .band, .bor, .bxor => {
                if (kinds[i] == .float) {
                    // float add/sub/mul/div: SSE2 path with cvtsi2sd-promoted int operands.
                    // (div is ALWAYS float here; band/bor/bxor are always int → int branch.)
                    try emitFloatBinOp(a, ins.op, placeOfRef(alloc, i), placeOfRef(alloc, ins.a), kinds[ins.a], placeOfRef(alloc, ins.b), kinds[ins.b]);
                } else {
                    try emitBinAlu(a, ins.op, placeOfRef(alloc, i), placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
                }
            },
            .shl, .shr, .sar => {
                // Always int (proveKinds pins both operands int). Full Lua/mahina semantics
                // via the branch-bracketed cl shift (emitShift); `.sar` adds the
                // sign-fill overflow leg.
                try emitShift(a, ins.op, placeOfRef(alloc, i), placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
            },
            .neg, .bnot => {
                const dst = placeOfRef(alloc, i);
                const pa = placeOfRef(alloc, ins.a);
                switch (dst) {
                    .reg => |R| {
                        if (!(pa == .reg and pa.reg == R)) try placeToReg(a, R, pa);
                        if (ins.op == .neg) try a.negReg(R) else try a.notReg(R);
                    },
                    .mem => |dm| {
                        const D = dm.frameDisp();
                        if (Place.eql(pa, dst)) {
                            // In-place spilled home (win 2): neg/not via rcx round-trip
                            // (F7 has no [mem] form in this encoder).
                            try a.movRegMem(.rcx, .rsp, D);
                            if (ins.op == .neg) try a.negReg(.rcx) else try a.notReg(.rcx);
                            try a.movMemReg(.rsp, D, .rcx);
                        } else {
                            try placeToReg(a, .rax, pa);
                            if (ins.op == .neg) try a.negReg(.rax) else try a.notReg(.rax);
                            try a.movMemReg(.rsp, D, .rax);
                        }
                    },
                    .xmm => unreachable, // int neg/bnot only (float-neg is deferred)
                    .imm, .fk => unreachable, // only a konst is an immediate
                }
            },
            .eq, .ne, .lt, .le, .ult => {
                // proveKinds pins the pair to both-numeric or, for eq/ne, two
                // heap-reference kinds. Heap identity is stable GcHeader.id, not
                // process address (keyframe restore preserves the former only).
                if (alloc.loc[i] == .flags) {
                    // Only the guard right after reads it (`isFlagsCompare`):
                    // set the flags and let it branch on them.
                    try emitCompareFlags(a, ins.op, kinds[ins.a], kinds[ins.b], placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
                } else if (kinds[ins.a] == .float or kinds[ins.b] == .float) {
                    try emitFloatCompare(a, ins.op, placeOfRef(alloc, i), kinds[ins.a], kinds[ins.b], placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
                } else if (kinds[ins.a] == .ptr or kinds[ins.a] == .heap) {
                    try emitHeapCompare(a, ins.op, placeOfRef(alloc, i), placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
                } else {
                    try emitCompare(a, ins.op, placeOfRef(alloc, i), placeOfRef(alloc, ins.a), placeOfRef(alloc, ins.b));
                }
            },
            // int_of_float: convert the float limit (in its float home) to an exact
            // i64, or side-exit. Mirrors `value.floatAsExactInt` via a cvttsd2si
            // round-trip: truncate to int, convert back, and compare for exact
            // equality. A non-integral value, an out-of-`[-2^63, 2^63)` value (whose
            // cvttsd2si yields the integer-indefinite 0x8000…), or a NaN all fail the
            // compare (NaN sets PF). The result lands in the op's int home.
            .int_of_float => {
                try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), .float);
                try a.cvttsd2siRegReg(.rax, XMM_SCRATCH0); // rax = (i64)trunc(f) or indefinite
                try emit.intToXmm(a, XMM_SCRATCH1, .{ .reg = .rax }); // back to double
                try a.ucomisdRegReg(XMM_SCRATCH0, XMM_SCRATCH1);
                try jccNativeExit(a, exit_labels, i, .ne); // ordered & not equal → non-integral / out-of-range
                try jccNativeExit(a, exit_labels, i, .p); // unordered (NaN) → side-exit
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            // The numeric-for step-direction guards (`trace_ir.stepGuardPasses`):
            // side-exit when the step's sign is not the recorded direction,
            // upward iff `0 < step`. An int compares with 0 signed. A float runs
            // `ucomisd step, 0`, whose `a` (CF=0, ZF=0) is exactly an ordered
            // `step > 0`, so a NaN step counts downward as in tier-0.
            .guard_step_up, .guard_step_down => {
                const up = ins.op == .guard_step_up;
                if (kinds[ins.a] == .int) {
                    switch (placeOfRef(alloc, ins.a)) {
                        .reg => |r| try a.cmpRegImm32(r, 0),
                        .mem => |m| try a.cmpQwordMemImm8(m.base, m.disp, 0),
                        .imm => |v| {
                            try a.movRegImm32Sx(.rax, v);
                            try a.cmpRegImm32(.rax, 0);
                        },
                        .xmm, .fk => unreachable, // an int is never homed in an XMM
                    }
                    try jccNativeExit(a, exit_labels, i, if (up) .le else .g);
                } else {
                    try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), .float);
                    try a.xorpdRegReg(XMM_SCRATCH1, XMM_SCRATCH1);
                    try a.ucomisdRegReg(XMM_SCRATCH0, XMM_SCRATCH1);
                    try jccNativeExit(a, exit_labels, i, if (up) .be else .a);
                }
            },
            // The numeric-for overflow guard (`trace_ir.forNoOverflow`, int
            // bound only: `proveKinds` bails a float one): side-exit when
            // `bound + step` overflows, from the add's own OF flag.
            .guard_for_nov => {
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                switch (placeOfRef(alloc, ins.b)) {
                    .reg => |r| try a.addRegReg(.rax, r),
                    .mem => |m| try a.addRegMem(.rax, m.base, m.disp),
                    .imm => |v| try a.addRegImm32(.rax, v),
                    .xmm, .fk => unreachable, // an int is never homed in an XMM
                }
                try jccNativeExit(a, exit_labels, i, .o);
            },
            // fsqrt: the inlined pure builtin. `@sqrt` ≡ `sqrtsd` bit-for-bit under the
            // default MXCSR (round-to-nearest-even, which mahina never changes) — including
            // `sqrt(-0.0) = -0.0`, `sqrt(x<0) = qNaN`, `sqrt(+inf) = +inf` — so this one
            // SSE instruction reproduces the tier-1a oracle's `Value.float(@sqrt(arg))`
            // exactly. The operand is a proven float; stage it into a scratch XMM, sqrt
            // in place, then move to the float home (xmm or spill). No side-exit: a stale
            // callee is caught by the hoisted `guard_builtin`, not here.
            .fsqrt => {
                // proveKinds pinned .float or .int; an int operand promotes here.
                try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), kinds[ins.a]);
                try a.sqrtsdRegReg(XMM_SCRATCH0, XMM_SCRATCH0);
                switch (placeOfRef(alloc, i)) {
                    .xmm => |x| if (x != XMM_SCRATCH0) try a.movapsRegReg(x, XMM_SCRATCH0),
                    .mem => |m| try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0),
                    .reg, .imm, .fk => unreachable, // a float result never homes in a GP register
                }
            },
            // fsin/fcos/pow: a mid-body callout into THE shared noinline `fmath`
            // kernel (doc 23 D4) — never an inline SSE re-derivation, so every
            // tier runs the one compiled body and bit-identity holds by
            // construction. No side-exit (total functions of proven numerics).
            .fsin, .fcos, .fexp, .flog, .flogb, .ftan, .fasin, .facos, .fatan2, .ftrunc, .fmodf_frac, .pow => try emitFloatCallout(a, alloc, kinds, ins, i),
            // Doc 35: floor/ceil — integer-returning callout with sentinel check.
            .ffloor, .fceil => try emitFloorCeilCallout(a, alloc, kinds, ins, i, exit_labels),
            // Branchless pure numeric builtins (`math.abs`, `math.min`, `math.max`).
            .iabs => {
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                try a.movRegReg(.rcx, .rax);
                try a.negReg(.rcx);
                try a.cmovccRegReg(.ns, .rax, .rcx);
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .fabs => {
                try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), .float);
                try a.movqRegXmm(.rax, XMM_SCRATCH0);
                try a.shlRegImm8(.rax, 1);
                try a.shrRegImm8(.rax, 1);
                try a.movqXmmReg(XMM_SCRATCH0, .rax);
                switch (placeOfRef(alloc, i)) {
                    .xmm => |x| if (x != XMM_SCRATCH0) try a.movapsRegReg(x, XMM_SCRATCH0),
                    .mem => |m| try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0),
                    .reg, .imm, .fk => unreachable,
                }
            },
            .imin, .imax => {
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
                try a.cmpRegReg(.rcx, .rax);
                try a.cmovccRegReg(if (ins.op == .imax) .g else .l, .rax, .rcx);
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .fmin, .fmax => {
                // Lua `pickExtremum(max, best=a, v=b)` picks `b` iff `b </ > a`,
                // else `a` (preserving ties `±0.0` and `NaN` in `a`). Intel
                // `minsd/maxsd dst, src` picks `dst` iff `dst </ > src`, else `src`,
                // so `dst = b` and `src = a` matches bit-for-bit.
                try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.b), .float);
                try floatOperandToXmm(a, XMM_SCRATCH1, placeOfRef(alloc, ins.a), .float);
                if (ins.op == .fmax)
                    try a.maxsdRegReg(XMM_SCRATCH0, XMM_SCRATCH1)
                else
                    try a.minsdRegReg(XMM_SCRATCH0, XMM_SCRATCH1);
                switch (placeOfRef(alloc, i)) {
                    .xmm => |x| if (x != XMM_SCRATCH0) try a.movapsRegReg(x, XMM_SCRATCH0),
                    .mem => |m| try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0),
                    .reg, .imm, .fk => unreachable,
                }
            },
            // Doc 25: int lane → inline cqo/idiv + floor adjust (side-exit
            // only on a zero divisor); float lane → the shared fmath kernel
            // callout (total, no exit).
            .mod, .idiv, .rem => if (ins.ty == .int)
                try emitIntDivMod(a, alloc, ins, i, exit_labels)
            else
                try emitFloatCallout(a, alloc, kinds, ins, i),
            // Doc 24 D5: allocating interned-string producers — mid-body
            // callouts into the shared `stralloc` bodies. Side-exit on OOM.
            .tostr_int, .tostr_num => try emitTostrCallout(a, alloc, kinds, heap.?, ins, i, exit_labels),
            // Doc 24 D4/c3: the snew class — mid-body callouts into the shared
            // `stralloc` shims (which run THE SAME cores as tier-0). Side-exit
            // on null (OOM or the collapsed tier-0 raise).
            .sfmt_arg => {
                const slot_addr = @intFromPtr(&heap.?.fmt_args[ins.b]);
                switch (kinds[ins.a]) {
                    .float => {
                        try floatOperandToXmm(a, XMM_SCRATCH0, placeOfRef(alloc, ins.a), .float);
                        try a.movRegImm64(.rcx, @bitCast(@as(u64, slot_addr)));
                        try a.movByteMemImm(.rcx, VALUE_TAG_OFF, TAG_FLOAT);
                        try a.movsdMemReg(.rcx, VALUE_PAYLOAD_OFF, XMM_SCRATCH0);
                    },
                    .nil => {
                        try a.movRegImm64(.rcx, @bitCast(@as(u64, slot_addr)));
                        try a.movByteMemImm(.rcx, VALUE_TAG_OFF, TAG_NIL);
                        try a.xorRegReg(.rax, .rax);
                        try a.movMemReg(.rcx, VALUE_PAYLOAD_OFF, .rax);
                    },
                    .int, .bool, .heap, .ptr, .func, .native => |k| {
                        try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                        try a.movRegImm64(.rcx, @bitCast(@as(u64, slot_addr)));
                        const tag: u8 = switch (k) {
                            .int => TAG_INT,
                            .bool => TAG_BOOL,
                            .heap, .ptr, .func, .native => TAG_HEAP,
                            else => unreachable,
                        };
                        try a.movByteMemImm(.rcx, VALUE_TAG_OFF, tag);
                        try a.movMemReg(.rcx, VALUE_PAYLOAD_OFF, .rax);
                    },
                    else => unreachable,
                }
            },
            .ssub, .srev, .schar1, .srep2, .supper, .slower, .sencode, .sdecode, .sjpart, .sjoin, .tconcat, .sgsub, .sfmt => try emitSnewCallout(a, alloc, heap.?, ins, i, exit_labels),
            .sconcat => try emitSconcatCallout(a, alloc, kinds, heap.?, ins, i, exit_labels),
            .tbounds => {
                const jp_addr = @intFromPtr(&heap.?.join_parts);
                try a.movRegImm64(.rcx, @bitCast(@as(u64, jp_addr)));
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                try a.movMemReg(.rcx, 0, .rax);
                try placeToReg(a, .rax, placeOfRef(alloc, ins.b));
                try a.movMemReg(.rcx, 8, .rax);
                try a.movRegImm64(.rax, @as(i64, ins.aux));
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            // Doc 26 D3/D4: string.codepoint / @codes_iter step — non-allocating
            // string readers. No heap arg; −1 sentinel → side-exit.
            .scp, .scodes_step => try emitScpCallout(a, alloc, ins, i, exit_labels),
            .guard_absent => try emitGuardAbsent(a, alloc, kinds, ins, i, exit_labels),
            .tnext => try emitTnext(a, alloc, kinds, heap.?, ins, i, exit_labels),
            // --- doc 30: the pattern/str2num callout class -------------------
            // (compileImpl bailed heapless traces containing the heap-needing
            // members, so `heap.?` cannot trip for smatch/sgmatch/scap_*.)
            .sfindp, .smatch, .sgmatch => try emitMatchCallout(a, alloc, t, heap, ins, i, exit_labels),
            .scap_str => try emitScapStrCallout(a, alloc, heap.?, ins, i, exit_labels),
            .str2num_i, .str2num_f => try emitStr2NumCallout(a, alloc, ins, i, exit_labels),
            .sgm_setpos => try emitSgmSetposCallout(a, alloc, ins, i, exit_labels),
            // scap_int: ONE baked absolute load of the int cell (word 2b) in
            // the heap's `match_scratch` — the guard_gc counter-load
            // discipline (the Heap lives at a stable address for the VM's
            // lifetime; compileImpl bailed without one). No call, no save
            // area, no exit — the dominating smatch/sgmatch status check
            // already proved the scratch is this iteration's fill.
            .scap_int => {
                const h = heap.?;
                const addr = @intFromPtr(&h.match_scratch.words[2 * @as(usize, ins.b)]);
                try a.movRegImm64(.rax, @bitCast(@as(u64, addr)));
                try a.movRegMem(.rax, .rax, 0);
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            // guard_sid (doc 30 §2a): interned-identity pin — equal bytes ⇔
            // same object within a heap, so one raw pointer compare against
            // the baked konst-pool string (stable: non-moving GC, consts
            // rooted by the trace) proves the operand IS the record-time
            // pattern. Mismatch → ordinary side-exit.
            .guard_sid => {
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                const expected = t.consts[@intCast(ins.aux)].asHeap();
                try a.movRegImm64(.rcx, @bitCast(@as(u64, @intFromPtr(expected))));
                try a.cmpRegReg(.rax, .rcx);
                try jccNativeExit(a, exit_labels, i, .ne);
            },
            // Doc 24 D4: `#s` of a proven string — one load of the cached
            // `cp_len` (a usize field; every real string's count fits i63).
            .slen => {
                const sreg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegMem(.rax, sreg, @offsetOf(string_mod.String, "cp_len"));
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .blen => {
                const preg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegMem(.rax, preg, layout.BYTES_LEN_OFF);
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .bload, .bstore => {
                const preg = try refBaseReg(a, alloc, ins.a, .rax);
                try placeToReg(a, .rcx, placeOfRef(alloc, ins.b));
                // Unsigned (index - 1) < len rejects zero, every negative
                // index (including minInt), and past-end. Empty buffers
                // exit before loading their null data pointer.
                try a.subRegImm32(.rcx, 1);
                try a.cmpRegMem(.rcx, preg, layout.BYTES_LEN_OFF);
                try jccNativeExit(a, exit_labels, i, .ae);
                try a.movRegMem(.rax, preg, layout.BYTES_DATA_OFF);
                if (ins.op == .bload) {
                    try a.loadRegMemSib(.rax, .rax, .rcx, 1, false, 0);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                } else {
                    try a.addRegReg(.rcx, .rax);
                    const vreg = try refBaseReg(a, alloc, @intCast(ins.aux), .rax);
                    try a.cmpRegImm32(vreg, 255);
                    try jccNativeExit(a, exit_labels, i, .a); // unsigned: negatives fail too
                    try a.storeMemReg(.rcx, 1, 0, vreg);
                }
            },
            // Doc 24 D3: the allocation-budget entry guard —
            //   passes ⇔ !gc_stress ∧ object_count + A < next_gc.
            // The heap's field addresses are baked absolute (the Heap lives at
            // a stable address for the VM's lifetime; compileImpl bailed
            // without one). Value-less; an ordinary deopt exit on failure —
            // deliberately NOT chainable/hot-guard-counted (no exit PC).
            .guard_gc => {
                const h = heap.?;
                // gc_stress: a 1-byte bool (0/1). Non-zero → exit.
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.gc_stress))));
                try a.cmpByteMemImm(.rax, 0, 0);
                try jccNativeExit(a, exit_labels, i, .ne);
                // rcx = object_count + A (A is a stamped-positive i32; the sum
                // cannot wrap u64 for any real heap).
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.object_count))));
                try a.movRegMem(.rcx, .rax, 0);
                try a.addRegImm32(.rcx, @intCast(ins.aux));
                // rcx >= next_gc (unsigned) → exit.
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.next_gc))));
                try a.cmpRegMem(.rcx, .rax, 0);
                try jccNativeExit(a, exit_labels, i, .ae);
                // Passed: the string callouts' charge check reads A (doc 80 §3).
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.trace_alloc_bound))));
                try a.movMemImm32(.rax, 0, @intCast(ins.aux));
            },
            // Doc 89 §6.12: the frame-room guard before an inlined push,
            // `RoomAux.fits` over the live VM depth and the episode base
            // (the inline push and glue motion keep `ctx.base` current;
            // `compileImpl` bailed without the ctx or its frame ABI). rax and
            // rcx are the lowering's scratch, as for `guard_gc`.
            .guard_room => {
                const ctx = seed_ctx.?;
                const abi = ctx.frame_abi.?;
                const room = trace_ir.RoomAux.decode(ins.aux);
                if (room.fits(0, 0)) continue;
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(ctx))));
                if (room.frames > 0) {
                    // depth > max_call_depth - frames (unsigned) → exit; a
                    // push past the wall itself always exits.
                    if (room.frames > abi.max_call_depth) {
                        try jmpNativeExit(a, exit_labels, i);
                    } else {
                        try a.movRegMem(.rcx, .rax, @offsetOf(NativeSeedCtx, "vm"));
                        try a.movRegMem32(.rcx, .rcx, abi.vm_depth_off);
                        try a.cmpRegImm32(.rcx, @intCast(abi.max_call_depth - room.frames));
                        try jccNativeExit(a, exit_labels, i, .a);
                    }
                }
                if (room.extent > 0) {
                    // base + extent > reg_capacity (unsigned) → exit.
                    try a.movRegMem(.rcx, .rax, @offsetOf(NativeSeedCtx, "base"));
                    try a.addRegImm32(.rcx, @intCast(room.extent));
                    try a.cmpRegMem(.rcx, .rax, @offsetOf(NativeSeedCtx, "reg_capacity"));
                    try jccNativeExit(a, exit_labels, i, .a);
                }
            },
            // Doc 45 D6: precise-only table allocation. Calls the SAME
            // noinline `table_runtime.tnew` shim tier-1a executes (one
            // compiled body per process → cross-tier identity by
            // construction). Save/restore bracket around the C call; the
            // `**Table` out-param goes through the allocator-owned dedicated
            // frame word (`alloc.tnew_out`, never the callout padding slot).
            // A non-`.ok` Status routes through this instruction's exit
            // label, whose PRECISE stub stores the status (still stashed in
            // rcx — nothing between the `jcc` and the stub touches it) into
            // `runtime_error` and takes the raise tail: record restore +
            // `.raise`, execute-once, never retried (D5).
            .tnew => {
                const h = heap.?; // compileImpl bailed heapless tnew bodies
                std.debug.assert(alloc.callout_save_count != 0); // bodyCalloutOf reserved it
                const out_disp: i32 = @as(i32, @intCast(alloc.tnew_out.?)) * 8;
                try emitCalloutSave(a, alloc);
                // SysV args: rdi = *Heap (stable for the VM's lifetime),
                // rsi = &frame[tnew_out] — computed BEFORE the alignment
                // bump so the displacement is frame-relative.
                try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(h))));
                try a.movRegReg(.rsi, .rsp);
                try a.addRegImm32(.rsi, out_disp);
                const target = if (ins.aux == 0) @intFromPtr(&table_runtime.tnew) else @intFromPtr(&table_runtime.tnewSized);
                if (ins.aux != 0) try a.movRegImm64(.rdx, ins.aux);
                try a.subRegImm32(.rsp, 8);
                try a.movRegImm64(.rax, @bitCast(@as(u64, target)));
                try a.callReg(.rax);
                try a.addRegImm32(.rsp, 8);
                // Stash the u32 Status (eax) in rcx BEFORE the restore
                // (emitCalloutRestore deliberately never touches rax/rcx),
                // zero-extending from the exact ABI width of `tnew`'s return.
                comptime std.debug.assert(@backingInt(table_runtime.Status.ok) == 0);
                try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(table_runtime.tnew));
                try emitCalloutRestore(a, alloc);
                try a.cmpRegImm32(.rcx, 0);
                try jccNativeExit(a, exit_labels, i, .ne); // non-.ok → precise error stub
                // Success: the fresh `*Table`'s `*GcHeader` from the frame
                // word into the tnew's `.heap` home.
                switch (placeOfRef(alloc, i)) {
                    .reg => |r| try a.movRegMem(r, .rsp, out_disp),
                    .mem => |m| {
                        try a.movRegMem(.rax, .rsp, out_disp);
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    .xmm, .imm, .fk => unreachable, // .heap never homes in an XMM
                }
            },
            .tset => try emitTset(a, alloc, kinds, heap.?, ins, i, exit_labels),
            .tset_run => try emitTsetRun(a, alloc, heap.?, ins, i, exit_labels),
            .tclone => {
                const h = heap.?;
                std.debug.assert(alloc.callout_save_count != 0);
                const out_disp: i32 = @as(i32, @intCast(alloc.tnew_out.?)) * 8;
                try emitCalloutSave(a, alloc);
                try placeToReg(a, .rsi, placeOfRef(alloc, ins.a));
                try a.movRegReg(.rdx, .rsp);
                try a.addRegImm32(.rdx, out_disp);
                try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(h))));
                try a.subRegImm32(.rsp, 8);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&table_runtime.tclone))));
                try a.callReg(.rax);
                try a.addRegImm32(.rsp, 8);
                try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(table_runtime.tclone));
                try emitCalloutRestore(a, alloc);
                try a.cmpRegImm32(.rcx, 0);
                try jccNativeExit(a, exit_labels, i, .ne);
                switch (placeOfRef(alloc, i)) {
                    .reg => |r| try a.movRegMem(r, .rsp, out_disp),
                    .mem => |m| {
                        try a.movRegMem(.rax, .rsp, out_disp);
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    .xmm, .imm, .fk => unreachable,
                }
            },
            .tfreeze => {
                const treg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.btsMemImm8(treg, 0, HEADER_READONLY_BIT);
            },
            .tsetmt => {
                const treg = try refBaseReg(a, alloc, ins.a, .rcx);
                if (kinds[ins.b] == .nil) {
                    try a.xorRegReg(.rax, .rax);
                    try a.movMemReg(treg, METATABLE_OFF, .rax);
                } else {
                    const mreg = try refBaseReg(a, alloc, ins.b, .rax);
                    try a.movMemReg(treg, METATABLE_OFF, mreg);
                }
            },
            .tinsert => try emitTinsert(a, alloc, kinds, heap.?, ins, i, exit_labels),
            .tremove => try emitTremove(a, alloc, heap.?, ins, i, exit_labels),
            .tmove => try emitTmove(a, alloc, heap.?, ins, i, exit_labels),
            .tsort => try emitTsort(a, alloc, heap.?, ins, i, exit_labels),
            // ---- doc 63 §5.1: host calls ------------------------------------------
            // guard_native: the callee is exactly the trace's native constant
            // (the object, so two registrations of one C function differ), and
            // that native has not disturbed (§5.9). Both are bakeable: the
            // native is in the trace's weak pool, which retires the trace
            // before the object can be freed (§5.10). Either miss exits
            // through S_B, so tier-0 makes the call. On a pass, flush S_B
            // (§5.5): the window tier-0 has at B, written by the restore an
            // exit uses, called through the arena's preflush trampoline
            // (doc 89 §6.17 P1).
            .guard_native => {
                const k = t.consts[@intCast(ins.aux)];
                const nat = function.Native.fromHeader(k.asHeap());
                const creg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(k.asHeap()))));
                try a.cmpRegReg(creg, .rax);
                try jccNativeExit(a, exit_labels, i, .ne);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&nat.disturbs))));
                try a.cmpByteMemImm(.rax, 0, function.disturb_threshold);
                try jccNativeExit(a, exit_labels, i, .ae);
                // The preflush: this guard's own descriptor entry, written
                // by the arena's preflush trampoline, which returns with
                // every register but the scratch pair as it was. A precise
                // page gives up no ABI register, so the entry's places (the
                // exit view) are the body's.
                const rt = restore_tail orelse return error.Unsupported;
                const entry = rt.desc.indexOf(@intCast(i)) orelse return error.Unsupported;
                std.debug.assert(rt.desc.preflush != 0);
                try a.movRegImm64(.rcx, @intCast(entry));
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(rt.desc))));
                try a.callMem(.rax, @offsetOf(artifact.ExitRestoreDesc, "preflush"));
            },
            // call_host: save the epoch (§5.6), then call the shim through the
            // baked context with the site index, inside the callout bracket.
            // A non-`.ok` Status exits through C_B (coherent: nothing is
            // written back) as a precise error, its stub storing the status
            // from rcx like tnew's.
            .call_host => {
                const h = heap.?; // compileImpl bailed heapless host bodies
                const ctx = seed_ctx.?; // ...and host bodies without the shim
                std.debug.assert(alloc.callout_save_count != 0); // bodyCalloutOf reserved it
                const ep: i32 = @as(i32, @intCast(alloc.host_epoch_save.?)) * 8;
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.host_epoch))));
                try a.movRegMem(.rax, .rax, 0);
                try a.movMemReg(.rsp, ep, .rax);
                try emitCalloutSave(a, alloc);
                try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(ctx))));
                try a.movRegImm64(.rsi, @intCast(ins.a));
                try a.subRegImm32(.rsp, 8);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(ctx.host_call_fn.?))));
                try a.callReg(.rax);
                try a.addRegImm32(.rsp, 8);
                try emitCopyCalloutReturn(a, .rcx, .rax, @TypeOf(ctx.host_call_fn.?));
                try emitCalloutRestore(a, alloc);
                try a.cmpRegImm32(.rcx, 0);
                try jccNativeExit(a, exit_labels, i, .ne);
            },
            // guard_host_epoch: no collection or guest code ran in the call
            // (the epoch is the one saved before it), and the allocation
            // budget still covers the rest of the iteration (`guard_gc`'s
            // rule with `A_rem`). Exits through C_B1, which writes nothing.
            .guard_host_epoch => {
                const h = heap.?;
                const ep: i32 = @as(i32, @intCast(alloc.host_epoch_save.?)) * 8;
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.host_epoch))));
                try a.movRegMem(.rax, .rax, 0);
                try a.cmpRegMem(.rax, .rsp, ep);
                try jccNativeExit(a, exit_labels, i, .ne);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.gc_stress))));
                try a.cmpByteMemImm(.rax, 0, 0);
                try jccNativeExit(a, exit_labels, i, .ne);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.object_count))));
                try a.movRegMem(.rcx, .rax, 0);
                try a.addRegImm32(.rcx, @intCast(ins.aux));
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.next_gc))));
                try a.cmpRegMem(.rcx, .rax, 0);
                try jccNativeExit(a, exit_labels, i, .ae);
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.trace_alloc_bound))));
                try a.movMemImm32(.rax, 0, @intCast(ins.aux));
            },
            // host_result: the result the shim wrote to `R[a + aux]`, tag
            // checked against its recorded type (exit through C_B1 on a
            // mismatch, before any use), then loaded into its home.
            .host_result => {
                const site = t.host_sites[ins.a];
                const slot: i32 = @as(i32, site.a) + ins.aux;
                const want_tag: u8 = switch (kinds[i]) {
                    .int => TAG_INT,
                    .float => TAG_FLOAT,
                    .bool => TAG_BOOL,
                    .nil => TAG_NIL,
                    .heap => TAG_HEAP,
                    else => unreachable, // proveKinds admits only these
                };
                try a.cmpByteMemImm(.rdi, slot, want_tag);
                try jccNativeExit(a, exit_labels, i, .ne);
                if (kinds[i] == .float) {
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, .rsi, slot * 8),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, .rsi, slot * 8);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                    }
                } else {
                    // int, bool (canonical 0/1), heap (the *GcHeader) or nil
                    // (payload 0): the raw 8-byte payload.
                    try a.movRegMem(.rax, .rsi, slot * 8);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // --- hash-part field path (H1) --------------------------------------
            // href: load the loop-invariant value-cell pointer (`*Value`) from its
            // seeded slab slot `[rsi + aux*8]` into the href token's home. The cell was
            // resolved + validated once per entry by `seedTraceInputs` (writing it into
            // payload slot `ins.aux` tagged TAG_INT); the body reads it instead of
            // recomputing the hash lookup, exactly as `aref` reads an invariant base.
            .href => {
                if (ngalloc.isDynHref(t, kinds, alloc.slots, alloc.slot_id_of_ref, i)) {
                    // Doc 49 P5: dispatch on the EFFECTIVE aux — for a
                    // deactivated seed (carried-heap root) this substitutes
                    // the seed's stamped hrefk hint, mirroring
                    // `bodyCalloutOf`'s save-frame decision exactly.
                    const eff = ngalloc.effectiveHrefAux(t, kinds, alloc.slots, alloc.slot_id_of_ref, i);
                    if (trace.HrefAux.decode(eff) != null) {
                        // doc 49 hrefk: the recorder pinned the observed live
                        // node `(slot, mask)` — inline mask/live/key-id guards
                        // + the cell address. No callout, no save frame
                        // (`bodyCalloutOf` skips hrefk hrefs by decode).
                        var kins = ins;
                        kins.aux = eff;
                        try emit.emitHrefK(a, t, alloc, kins, i, exit_labels);
                    } else {
                        // Per-iteration hash-cell resolution via call-out (the root is a
                        // `.heap`-kind aload result, or a carried-heap slot whose current
                        // table the seed cannot describe and whose seed carries no hrefk
                        // hint). Save rdi/rsi (SoA bases) and all live caller-saved
                        // homes, call resolveHashCell, restore, check result.
                        std.debug.assert(alloc.callout_save_count != 0); // save area must be reserved
                        try emitHrefCallout(a, t, alloc, kinds, ins, i, exit_labels);
                    }
                } else {
                    // Invariant root: the aux is a seed slab slot by
                    // construction (the recorder only encodes hrefk for
                    // non-`slot_load` roots, which are `.heap`-kinded here).
                    std.debug.assert(ins.aux >= 0);
                    // Loop-invariant: load seeded cell pointer from slab.
                    const off: i32 = @as(i32, @intCast(ins.aux)) * 8;
                    const payloads = try emit.abiBase(a, alloc, .payloads, .rax);
                    switch (placeOfRef(alloc, i)) {
                        .reg => |r| try a.movRegMem(r, payloads, off),
                        .mem => |m| {
                            try a.movRegMem(.rax, payloads, off);
                            try a.movMemReg(.rsp, m.frameDisp(), .rax);
                        },
                        .xmm, .imm, .fk => unreachable, // a cell pointer is an int kind, never an XMM home
                    }
                }
            },
            // hload: a typed load from the cell. The dominating guard_hash + per-entry
            // seed validation pinned the cell's identity; here we tag-check `[cell+0]`
            // against the recorded field type (side-exit on a type change — the field
            // turned int↔float, bool→heap, etc. mid-loop) and load `[cell+8]`. For a
            // BOOL field this tag check is the field's ONLY strict type pin (the
            // recorder emits no consumer guard — doc 43 P1), same in tier-1a.
            .hload => {
                const creg = try refBaseReg(a, alloc, ins.a, .rcx);
                const want_tag: u8 = switch (kinds[i]) {
                    .float => TAG_FLOAT,
                    .bool => TAG_BOOL,
                    .heap => TAG_HEAP, // doc 43 P2: function/table field — payload is the *GcHeader
                    else => TAG_INT,
                };
                try a.cmpByteMemImm(creg, VALUE_TAG_OFF, want_tag);
                try jccNativeExit(a, exit_labels, i, .ne); // field type changed → drop to tier-1a/tier-0
                if (kinds[i] == .float) {
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, creg, VALUE_PAYLOAD_OFF),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, creg, VALUE_PAYLOAD_OFF);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                    }
                } else {
                    // int, bool, OR heap: raw 8-byte payload load. A bool cell's
                    // payload is the canonical full-width 0/1 (`Value.boolean`
                    // defines all 8 bytes); a heap cell's is the raw *GcHeader —
                    // both land their Kind's GP convention exactly.
                    try a.movRegMem(.rax, creg, VALUE_PAYLOAD_OFF);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // hstore: overwrite the present cell in place — tag byte then payload. The
            // present-key rule (record-time abort on an absent key) guarantees the cell
            // exists and a put never grows, so this is a pure in-place 16-byte write (we
            // touch only tag+payload; the 7 padding bytes are unobservable, matching the
            // oracle's struct-assign which also leaves them undefined). int → TAG_INT +
            // 8-byte payload; float → TAG_FLOAT + `movsd`. Heap values declined (proveKinds).
            .hstore => {
                try emitHStore(a, kinds, alloc, ins);
            },
            // load_meta (doc 77 §5.1): the table's metatable pointer, with the
            // fused exit when there is none, so the `.heap` home is always a
            // table (a `.heap` Kind cannot carry nil). The operand is a
            // guarded table (`trace_finalize` asserts it).
            .load_meta => {
                const treg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegMem(.rax, treg, METATABLE_OFF);
                try a.cmpRegImm32(.rax, 0);
                try jccNativeExit(a, exit_labels, i, .e); // no metatable → tier-0 decides
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .tis_frozen => {
                const treg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.xorRegReg(.rax, .rax);
                try a.btMemImm8(treg, 0, HEADER_READONLY_BIT);
                try a.setcc(.b, .rax);
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            .kvload => {
                const preg = try refBaseReg(a, alloc, ins.a, .rcx);
                const base_off: i32 = @as(i32, ins.b) * @sizeOf(value.Value);
                const want_tag: u8 = switch (kinds[i]) {
                    .float => TAG_FLOAT,
                    .bool => TAG_BOOL,
                    .heap => TAG_HEAP,
                    else => TAG_INT,
                };
                try a.cmpByteMemImm(preg, base_off + VALUE_TAG_OFF, want_tag);
                try jccNativeExit(a, exit_labels, i, .ne);
                if (kinds[i] == .float) {
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, preg, base_off + VALUE_PAYLOAD_OFF),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, preg, base_off + VALUE_PAYLOAD_OFF);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable,
                    }
                } else {
                    try a.movRegMem(.rax, preg, base_off + VALUE_PAYLOAD_OFF);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // uvload (doc 77 §6.6): the closure's upvalue through its cell's
            // lane pointers. rax = the cell, rcx = its tag pointer, then its
            // payload pointer. The anchor-window exit is one unsigned compare
            // of (payload pointer − payloads base) against the window's bytes:
            // a cell open over a slot this trace keeps in a register.
            .uvload => {
                const ua = trace.UvloadAux.decode(ins.aux);
                const freg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegMem(.rax, freg, layout.CLOSURE_CELLS_OFF + @as(i32, ua.index) * 8);
                try a.movRegMem(.rcx, .rax, layout.UPVALUE_TAG_PTR_OFF);
                const want_tag: u8 = switch (kinds[i]) {
                    .float => TAG_FLOAT,
                    .bool => TAG_BOOL,
                    .heap => TAG_HEAP,
                    else => TAG_INT, // proveKinds admits only int/float/bool/heap
                };
                try a.cmpByteMemImm(.rcx, 0, want_tag);
                try jccNativeExit(a, exit_labels, i, .ne); // the value's type changed
                try a.movRegMem(.rcx, .rax, layout.UPVALUE_PAYLOAD_PTR_OFF);
                try a.movRegReg(.rax, .rcx);
                if (alloc.abiDisp(.payloads)) |d| {
                    try a.subRegMem(.rax, .rsp, d);
                } else try a.subRegReg(.rax, .rsi);
                try a.cmpRegImm32(.rax, @as(i32, ua.window) * 8);
                try jccNativeExit(a, exit_labels, i, .b); // open over the anchor window
                if (kinds[i] == .float) {
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, .rcx, 0),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, .rcx, 0);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                    }
                } else {
                    // int, bool or heap: the raw 8-byte payload (a bool's is
                    // the canonical 0/1, a heap value's the *GcHeader).
                    try a.movRegMem(.rax, .rcx, 0);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // guard_uvslot (doc 77 §6.6): the closure's cell is open over anchor
            // slot `slot`: its payload pointer minus the payloads base is
            // exactly that slot's byte offset.
            .guard_uvslot => {
                const ua = trace.UvslotAux.decode(ins.aux);
                const freg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.movRegMem(.rax, freg, layout.CLOSURE_CELLS_OFF + @as(i32, ua.index) * 8);
                try a.movRegMem(.rax, .rax, layout.UPVALUE_PAYLOAD_PTR_OFF);
                if (alloc.abiDisp(.payloads)) |d| {
                    try a.subRegMem(.rax, .rsp, d);
                } else try a.subRegReg(.rax, .rsi);
                try a.cmpRegImm32(.rax, @as(i32, ua.slot) * 8);
                try jccNativeExit(a, exit_labels, i, .ne); // not that slot's cell
            },
            // --- closed-upvalue-cell path (doc 43 P5) ---------------------------
            // The u-family shares the hash-cell machinery: the seeded slab slot
            // holds a `*Value` (here `&cell.loc.closed`, resolved + alias-verified
            // once per entry by `seedTraceInputs`; any failure DECLINES the whole
            // entry to tier-0 — SEED_CAPACITY_DECLINE — so unlike href there is no
            // per-iteration callout twin, and no dynamic-root variant can exist).
            // uref: href's loop-invariant branch verbatim — load the cell pointer
            // from `[rsi + aux*8]` into the token's home.
            .uref => {
                const off: i32 = @as(i32, @intCast(ins.aux)) * 8;
                const payloads = try emit.abiBase(a, alloc, .payloads, .rax);
                switch (placeOfRef(alloc, i)) {
                    .reg => |r| try a.movRegMem(r, payloads, off),
                    .mem => |m| {
                        try a.movRegMem(.rax, payloads, off);
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    .xmm, .imm, .fk => unreachable, // a cell pointer is an int kind, never an XMM home
                }
            },
            // uload: hload minus the `.heap` arm (the recorder never routes a
            // heap-valued cell in v1; proveKinds fails closed). The fused tag
            // check IS the strict pin — for a bool cell it is the only one.
            .uload => {
                const creg = try refBaseReg(a, alloc, ins.a, .rcx);
                const want_tag: u8 = switch (kinds[i]) {
                    .float => TAG_FLOAT,
                    .bool => TAG_BOOL,
                    else => TAG_INT, // proveKinds admits only int/float/bool
                };
                try a.cmpByteMemImm(creg, VALUE_TAG_OFF, want_tag);
                try jccNativeExit(a, exit_labels, i, .ne); // cell type changed → drop to tier-1a/tier-0
                if (kinds[i] == .float) {
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, creg, VALUE_PAYLOAD_OFF),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, creg, VALUE_PAYLOAD_OFF);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                    }
                } else {
                    // int or bool: raw 8-byte payload load (bool payload is the
                    // canonical full-width 0/1 — `Value.boolean` defines all 8 bytes).
                    try a.movRegMem(.rax, creg, VALUE_PAYLOAD_OFF);
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // ustore: hstore's in-place tag+payload overwrite, verbatim — a closed
            // cell is a bare `Value`, exactly the shape emitHStore writes.
            .ustore => {
                try emitHStore(a, kinds, alloc, ins);
            },
            // --- lane-aware array read path (B2, bool lane) ----------------------
            // aref: materialize idx0 = index (doc 18: identity mapping — logical key
            // IS the physical slot, no `- 1`) into the aref token's own location.
            // The table pointer is reached lazily by each consumer through `aref.a`
            // (the invariant table home), so aref itself touches only the index.
            .aref => {
                // A const-key aref is an immediate at each reader: no code here.
                if (alloc.arefImm(i) != null) continue;
                const dst = placeOfRef(alloc, i);
                const idxp = placeOfRef(alloc, ins.b);
                switch (dst) {
                    .reg => |R| {
                        try placeToReg(a, R, idxp);
                    },
                    .mem => |m| {
                        try placeToReg(a, .rax, idxp);
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    .xmm, .imm, .fk => unreachable, // idx0 is an int (aref kind), never an XMM home
                }
            },
            // guard_bounds: idx0 <u asize, else side-exit. [I3] the single idx0 from aref
            // is shared by bounds/present/aload. [I4] precedes guard_present.
            .guard_bounds => {
                const aref_ins = t.instrs[ins.a];
                // [Phase 2] compare against the hoisted `len` register if we have one
                // (reg-reg), else the per-iteration `[tbreg+len]` load.
                const sid = alloc.slot_id_of_ref[aref_ins.a];
                const lenhome: ?Reg = if (sid >= 0) alloc.slots[@intCast(sid)].len_home else null;
                if (alloc.arefImm(ins.a)) |k| {
                    // A constant key compares asize against the immediate:
                    // asize <=u k is the miss.
                    if (lenhome) |lr| {
                        try a.cmpRegImm32(lr, @intCast(k));
                    } else {
                        const tbreg = try refBaseReg(a, alloc, aref_ins.a, .rax);
                        try a.cmpQwordMemImm32(tbreg, ArrLayout.array_base + ArrLayout.asize, @intCast(k));
                    }
                    try jccNativeExit(a, exit_labels, i, .be);
                    continue;
                }
                const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
                if (lenhome) |lr| {
                    try a.cmpRegReg(ireg, lr);
                } else {
                    const tbreg = try refBaseReg(a, alloc, aref_ins.a, .rax);
                    try a.cmpRegMem(ireg, tbreg, ArrLayout.array_base + ArrLayout.asize);
                }
                try jccNativeExit(a, exit_labels, i, .ae); // idx0 >=u asize (unsigned: covers negative keys)
            },
            // guard_present: the slot must hold a value; a hole would read as nil,
            // which the int/bool kind can't hold. The hole test is lane-specific:
            //   - boolean lane: presence is in-band — the data byte is 0 for an
            //     absent slot, so `movzx rax, byte [data+idx0]; cmp; je` bails.
            //   - int/float lanes: a separate presence bitmap — `bt [present], idx0`.
            .guard_present => {
                const aref_ins = t.instrs[ins.a];
                const imm = alloc.arefImm(ins.a);
                if (aref_ins.aux == BOOL_LANE) {
                    // [Phase 2] data base from its hoisted home (or a per-iter load).
                    const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, i);
                    if (imm) |k| {
                        try a.cmpByteMemImm(datareg, emit.arefImmDisp(k, 1), 0);
                        try jccNativeExit(a, exit_labels, i, .e);
                        continue;
                    }
                    const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
                    try a.loadRegMemSib(.rax, datareg, ireg, 1, false, 0); // movzx rax, byte [data+idx0]
                    try a.cmpRegImm32(.rax, 0);
                    try jccNativeExit(a, exit_labels, i, .e); // byte==0 → hole → side-exit
                } else {
                    // [Phase 2] present-bitmap base from its hoisted home (or per-iter load).
                    const preg = try arrayFieldReg(a, alloc, aref_ins.a, .present, .rax, i);
                    if (imm) |k| {
                        try a.btMemImm8(preg, emit.presenceQwordDisp(k), emit.presenceBit(k));
                    } else {
                        const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
                        try a.btMemReg(preg, 0, ireg);
                    }
                    try jccNativeExit(a, exit_labels, i, .ae); // CF==0 → hole → side-exit
                }
            },
            // aload: decode the packed slot the aref addresses into the aload's home.
            // Both lanes reach the table through `aref.a` (the invariant table home)
            // and use rax for the data pointer + rcx for idx0 — exactly the two
            // scratch registers, no third needed (the int load's dst reuses rax).
            .aload => {
                const aref_ins = t.instrs[ins.a];
                if (ins.aux == VALUE_LANE) {
                    // .value-lane aload — load a 16-byte tagged Value element, verify
                    // its tag matches the one recorded, and extract the payload.
                    //
                    // data + idx0*16: SIB can't scale by 16, so shl idx0 by 4 then
                    // add data. The element is a full Value: [tag(1) pad(7) payload(8)].
                    //
                    // The tag check is a FUSED producer-exit: there is no separate
                    // `guard_*` node, the exit identity rides the aload itself
                    // (`opMayExitInBody` reports every VALUE_LANE aload as exiting).
                    // The recorder still emits a `guard_table`/`guard_int`/`guard_float`
                    // after the load for the tier-1a oracle; `proveKinds` discharges it
                    // statically against the kind proven here, so it emits nothing.
                    //
                    // Four element shapes (doc 32, doc 85 §5): a heap pointer (a
                    // table for array-of-structs, or a string, closure or native),
                    // an int, a float, or a bool. A hole reads back as an
                    // in-band nil `Value`, whose tag matches none of the four — so the
                    // absent `guard_present` (the .value lane has no presence bitmap)
                    // costs nothing: the tag check IS the presence check.
                    const want_tag: u8 = switch (kinds[i]) {
                        .heap => TAG_HEAP,
                        .int => TAG_INT,
                        .float => TAG_FLOAT,
                        .bool => TAG_BOOL,
                        else => unreachable, // proveKinds admitted only these four
                    };
                    // Address in rcx, NOT rax. `arrayFieldReg(…, .rax)` returns `.rax`
                    // itself whenever `data` was not hoisted into a register home
                    // (register pressure — `pickRegFrom` can fail), so the older
                    // "shl rax; add rax, datareg" sequence degenerated to
                    // `add rax, rax` and computed a garbage address. Consume the index
                    // into scratch rcx FIRST, then fetch the data base, then add: rcx
                    // is never a home (`BASE_HOME_ORDER` starts at r15) so nothing can
                    // alias it, and `arrayFieldReg`'s fallback only writes rax.
                    // A constant key addresses `[data + k*16]` straight off the
                    // data base (fetched into rcx, which nothing homes in).
                    var elem: Reg = .rcx;
                    var off: i32 = 0;
                    if (alloc.arefImm(ins.a)) |k| {
                        elem = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rcx, i);
                        off = emit.arefImmDisp(k, 16);
                    } else {
                        const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
                        try a.movRegReg(.rcx, ireg); // rcx = idx0
                        try a.shlRegImm8(.rcx, 4); // rcx = idx0 * 16
                        const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, i);
                        try a.addRegReg(.rcx, datareg); // rcx = &data[idx0] (Value*)
                    }
                    try a.cmpByteMemImm(elem, off + VALUE_TAG_OFF, want_tag);
                    try jccNativeExit(a, exit_labels, i, .ne); // type changed → side-exit
                    if (kinds[i] == .float) {
                        // The payload is the raw 8-byte double — `movsd` it into the
                        // aload's float home (xmm or spill cell). Byte-identical to
                        // tier-0's `decode`, which returns the stored Value verbatim;
                        // no FP rounding in a load, so 8-mode parity is inherited and
                        // NaN payloads survive.
                        switch (placeOfRef(alloc, i)) {
                            .xmm => |x| try a.movsdRegMem(x, elem, off + VALUE_PAYLOAD_OFF),
                            .mem => |m| {
                                try a.movsdRegMem(XMM_SCRATCH0, elem, off + VALUE_PAYLOAD_OFF);
                                try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                            },
                            .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                        }
                    } else {
                        // .heap → the *GcHeader; .int → the i64; .bool → the
                        // canonical full-width 0/1 (`Value.boolean` defines all
                        // 8 bytes). The same 8-byte payload load each way.
                        try a.movRegMem(.rax, elem, off + VALUE_PAYLOAD_OFF);
                        try regToPlace(a, placeOfRef(alloc, i), .rax);
                    }
                } else {
                    // Scalar lanes: data base from hoisted home (or per-iter load).
                    const datareg = try arrayFieldReg(a, alloc, aref_ins.a, .data, .rax, i);
                    if (alloc.arefImm(ins.a)) |k| {
                        // A constant key: the element is `[data + k*w]`.
                        if (ins.aux == F64_LANE) {
                            const off = emit.arefImmDisp(k, 8);
                            switch (placeOfRef(alloc, i)) {
                                .xmm => |x| try a.movsdRegMem(x, datareg, off),
                                .mem => |m| {
                                    try a.movsdRegMem(XMM_SCRATCH0, datareg, off);
                                    try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                                },
                                .reg, .imm, .fk => unreachable,
                            }
                        } else {
                            const w: u8 = if (ins.aux == BOOL_LANE or ins.aux == U8_LANE) 1 else intLaneWidth(ins.aux);
                            const signed = !(ins.aux == BOOL_LANE or ins.aux == U8_LANE);
                            try a.loadRegMem(.rax, datareg, w, signed, emit.arefImmDisp(k, w));
                            if (ins.aux == BOOL_LANE) try a.subRegImm32(.rax, 1);
                            try regToPlace(a, placeOfRef(alloc, i), .rax);
                        }
                        continue;
                    }
                    const ireg = try refBaseReg(a, alloc, ins.a, .rcx);
                    if (ins.aux == F64_LANE) {
                        // f64 lane: load the raw 8-byte double at `[data + idx0*8]` into
                        // the aload's float home (an xmm reg or a spill cell). No decode —
                        // tier-0's `array.decode` for `.f64` is a raw `@bitCast`, so `movsd`
                        // moves byte-identical bits (no FP rounding in a load → 8-mode
                        // parity inherited). `lea` the element address (datareg + idx0*8)
                        // into rax, then `movsd` from `[rax]`.
                        try a.leaRegMemSib(.rax, datareg, ireg, 8, 0); // rax = &data[idx0]
                        switch (placeOfRef(alloc, i)) {
                            .xmm => |x| try a.movsdRegMem(x, .rax, 0),
                            .mem => |m| {
                                try a.movsdRegMem(XMM_SCRATCH0, .rax, 0);
                                try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                            },
                            .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                        }
                    } else {
                        if (ins.aux == BOOL_LANE) {
                            // bool lane: load the in-band byte (1=false, 2=true) and decode
                            // to a clean 0/1 boolean with `byte - 1`. The dominating
                            // guard_present already proved the byte is non-zero (a hole
                            // would be 0), so the result is exactly 0 or 1.
                            try a.loadRegMemSib(.rax, datareg, ireg, 1, false, 0); // movzx rax, byte [data+idx0]
                            try a.subRegImm32(.rax, 1); // 1→0 (false), 2→1 (true)
                        } else if (ins.aux == U8_LANE) {
                            // u8 lane: zero-extend the byte element at `[data + idx0]` into a
                            // full 64-bit int (range 0..255). `movzx` (signed=false), no
                            // `sub` — this is the only point u8 diverges from the signed int
                            // lanes, and it matches `array.decode`'s zero-extend exactly.
                            try a.loadRegMemSib(.rax, datareg, ireg, 1, false, 0); // movzx rax, byte [data+idx0]
                        } else {
                            // int lane (i8…i64): sign-extend the width-byte element at
                            // `[data + idx0*w]` into a full 64-bit int.
                            const w = intLaneWidth(ins.aux);
                            try a.loadRegMemSib(.rax, datareg, ireg, w, true, 0);
                        }
                        try regToPlace(a, placeOfRef(alloc, i), .rax);
                    }
                } // close outer `else` for scalar lanes
            },
            // guard_fits (B4b): range-check the int value (`a`) against the lane's
            // signed bounds and side-exit if it would overflow. Native stores at the
            // lane width and cannot widen the lane the way tier-0 would, so a value
            // that no longer fits must drop back to tier-1a (which then widens). i64
            // holds every int → no check. The compare clobbers only rax (scratch).
            .guard_fits => {
                // `layout.fitsGuardExits` is the inventory twin of this arm
                // (`opMayExitInBody`): only a narrow int lane emits an exit.
                // The f64 and bool lanes' guard_fits is a tier-1a-only
                // soundness guard: every 8-byte pattern is a valid double and
                // the lane never narrows, and a bool is proven `.bool` in
                // proveKinds. (The oracle, which runs the raw trace, still
                // re-checks `fits`.) i64 holds every int.
                if (!layout.fitsGuardExits(ins.aux)) {
                    std.debug.assert(ins.aux == F64_LANE or ins.aux == BOOL_LANE or ins.aux == I64_LANE);
                } else if (ins.aux == U8_LANE) {
                    // u8 lane: range-check against the *unsigned-byte* bounds
                    // `[0,255]` (NOT the i8 `[-128,127]` the width-1 signed lane
                    // would imply). The value is a full untagged int in rax; the
                    // signed `cmp`+`jcc(.l/.g)` against 0 and 255 is exact (both
                    // bounds are small positive constants, no sign-bit ambiguity).
                    try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                    try a.cmpRegImm32(.rax, 0);
                    try jccNativeExit(a, exit_labels, i, .l); // value < 0 → side-exit (widen)
                    try a.cmpRegImm32(.rax, 255);
                    try jccNativeExit(a, exit_labels, i, .g); // value > 255 → side-exit (widen)
                } else {
                    const w = intLaneWidth(ins.aux);
                    const lo: i32 = switch (w) {
                        1 => std.math.minInt(i8),
                        2 => std.math.minInt(i16),
                        4 => std.math.minInt(i32),
                        else => unreachable,
                    };
                    const hi: i32 = switch (w) {
                        1 => std.math.maxInt(i8),
                        2 => std.math.maxInt(i16),
                        4 => std.math.maxInt(i32),
                        else => unreachable,
                    };
                    try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                    try a.cmpRegImm32(.rax, lo);
                    try jccNativeExit(a, exit_labels, i, .l); // value < lane min → side-exit (signed)
                    try a.cmpRegImm32(.rax, hi);
                    try jccNativeExit(a, exit_labels, i, .g); // value > lane max → side-exit (signed)
                }
            },
            // --- lane-aware array write path (B3 bool / B4b int) -----------------
            // astore: write the value into the slot the aref addresses.
            // `idx0` (from the aref) is shared with the dominating guard_bounds [I3].
            .astore => {
                try emitAStore(a, t, kinds, alloc, ins, alloc.astorePresenceProven(i), i);
            },
            // guard_append (B5-grow): the append precondition, the grow analogue of
            // guard_bounds. Three memory-relative checks, no extra register beyond the
            // two the array path already uses (idx0 in `ireg`, table in `tbreg`):
            //   (1) idx0 == asize — the exact append successor (doc 18 D2.3: the key IS
            //       the next slot under identity mapping).
            //   (2) idx0 <u cap   — room without a realloc. `asize == idx0` from (1), so
            //       comparing idx0 (not a reloaded len) against cap is equivalent and
            //       needs no third register.
            //   (3) hash.size == 0 — the hash is empty, so tier-0's `migrateFromHash`
            //       would be a no-op; a non-empty hash means a contiguous successor
            //       could live there, so side-exit and let tier-0 handle the migrate.
            // Any miss side-exits to tier-0, which reallocs / migrates and re-enters —
            // so the on-trace append (astore_append) never allocates [determinism: the
            // realloc only ever runs as this side-exit, identically across all tiers].
            .guard_append => {
                const aref_ins = t.instrs[ins.a];
                const ireg = try refBaseReg(a, alloc, ins.a, .rcx); // idx0
                const tbreg = try refBaseReg(a, alloc, aref_ins.a, .rax); // table ptr
                try a.cmpRegMem(ireg, tbreg, ArrLayout.array_base + ArrLayout.asize);
                try jccNativeExit(a, exit_labels, i, .ne); // idx0 != asize → not the append successor
                try a.cmpRegMem(ireg, tbreg, ArrLayout.array_base + ArrLayout.cap);
                try jccNativeExit(a, exit_labels, i, .ae); // idx0 (==asize) >=u cap → would realloc
                try a.cmpDwordMemImm(tbreg, ArrLayout.hash_size, 0);
                try jccNativeExit(a, exit_labels, i, .ne); // hash non-empty → migrate possible
            },
            // alen (doc 23 D3): the `#t` fast-case border, `max(asize−1, 0)`.
            // Re-verifies the same premises tier-1a checks — hash empty, the
            // lane in the recorded probe's class (`AlenProbe`), (asize ≤ 1 ∨
            // slot asize−1 present) — with memory-operand compares mirroring
            // guard_append, side-exiting to tier-0 (which owns the general
            // border search) on any miss. The bitmap-lane test is a single
            // unsigned range compare: the bitmap lanes are exactly the
            // contiguous ordinals `i8..u8` (pinned by a comptime assert
            // against `Lane.scalarPresenceLane` below); an in-band lane is
            // one ordinal, one compare.
            .tlen => try emitTlenCallout(a, alloc, ins, i),
            .alen => {
                comptime {
                    for (@typeInfo(arr.Lane).@"enum".field_values) |fv| {
                        const l: arr.Lane = @fromBackingInt(@intCast(fv));
                        const in_range = fv >= @backingInt(arr.Lane.i8) and fv <= @backingInt(arr.Lane.u8);
                        std.debug.assert(l.scalarPresenceLane() == in_range);
                        std.debug.assert((trace_ir.AlenProbe.ofLane(l) == .bitmap) == in_range);
                    }
                }
                const probe = trace_ir.AlenProbe.of(ins);
                const tbreg = try refBaseReg(a, alloc, ins.a, .rax); // table ptr
                try a.cmpDwordMemImm(tbreg, ArrLayout.hash_size, 0);
                try jccNativeExit(a, exit_labels, i, .ne); // hash non-empty → general border
                // The lane must still be in the recorded probe's class, so the
                // probe below reads slot asize−1 through the right layout.
                switch (probe) {
                    .bitmap => {
                        try a.cmpByteMemImm(tbreg, ArrLayout.array_base + ArrLayout.lane, @backingInt(arr.Lane.i8));
                        try jccNativeExit(a, exit_labels, i, .b); // below i8 → .value/.boolean (in-band)
                        try a.cmpByteMemImm(tbreg, ArrLayout.array_base + ArrLayout.lane, @backingInt(arr.Lane.u8));
                        try jccNativeExit(a, exit_labels, i, .a); // above u8 → grid
                    },
                    .value, .boolean => {
                        const lane: arr.Lane = if (probe == .value) .value else .boolean;
                        try a.cmpByteMemImm(tbreg, ArrLayout.array_base + ArrLayout.lane, @backingInt(lane));
                        try jccNativeExit(a, exit_labels, i, .ne);
                    },
                }
                try a.movRegMem(.rcx, tbreg, ArrLayout.array_base + ArrLayout.asize); // rcx = asize
                const skip_presence = try a.label();
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.be, skip_presence); // asize ≤ 1 → border 0, nothing to probe
                // rax is free from here: the table pointer has had its last use.
                switch (probe) {
                    .bitmap => {
                        try a.movRegMem(.rax, tbreg, ArrLayout.array_base + ArrLayout.present);
                        try a.cmpRegImm32(.rax, 0);
                        try jccNativeExit(a, exit_labels, i, .e); // no bitmap allocated → side-exit
                        try a.subRegImm32(.rcx, 1); // rcx = asize − 1 (the border candidate)
                        try a.btMemReg(.rax, 0, .rcx); // CF = present(asize−1)
                        try jccNativeExit(a, exit_labels, i, .ae); // bit clear → trailing hole → tier-0
                    },
                    // In-band lanes: asize > 1 means `data` is allocated. `lea`
                    // leaves rcx (the result) and the flags alone.
                    .value => {
                        try a.movRegMem(.rax, tbreg, ArrLayout.array_base + ArrLayout.data);
                        try a.subRegImm32(.rcx, 1);
                        // &data[asize−1] with 16-byte elements: SIB scales by 8
                        // at most, so add rcx*8 twice.
                        try a.leaRegMemSib(.rax, .rax, .rcx, 8, 0);
                        try a.leaRegMemSib(.rax, .rax, .rcx, 8, 0);
                        try a.cmpByteMemImm(.rax, VALUE_TAG_OFF, TAG_NIL);
                        try jccNativeExit(a, exit_labels, i, .e); // nil → trailing hole → tier-0
                    },
                    .boolean => {
                        try a.movRegMem(.rax, tbreg, ArrLayout.array_base + ArrLayout.data);
                        try a.subRegImm32(.rcx, 1);
                        try a.leaRegMemSib(.rax, .rax, .rcx, 1, 0);
                        try a.cmpByteMemImm(.rax, 0, 0); // 0 = absent
                        try jccNativeExit(a, exit_labels, i, .e);
                    },
                }
                const done = try a.label();
                try a.jmp(done);
                a.bind(skip_presence);
                try a.xorRegReg(.rcx, .rcx); // asize ≤ 1 → border 0
                a.bind(done);
                try regToPlace(a, placeOfRef(alloc, i), .rcx);
            },
            // astore_append (B5-grow): commit one value to `data[asize]` and bump asize.
            // guard_append proved `idx0 == asize < cap` and an empty hash, so this is the
            // lane store — bool: in-band byte (`1=false, 2=true`, value+1); int i8…i64/u8:
            // width-truncating store + presence bit; f64 (doc 47): movsd + presence bit —
            // followed by an in-place `inc qword [tbl+len]`. len has NO register home
            // for an append trace (the home-reservation switch skips astore_append), so
            // the table struct stays the single source of truth: the bump is immediately
            // visible to ANY later guard's side-exit, with no register→regs[] writeback.
            // Later guards DO follow in the body (the loop's index guards / continuation
            // `guard_true`), and a side-exit there is sound: that guard's snapshot resumes
            // tier-0 *past* the already-committed store, so the append + len bump happen
            // exactly once — identical to a pure tier-0 run. (Even in the degenerate case
            // where an exit were to replay the store, len is already bumped, so it lands
            // as an idempotent in-bounds overwrite of the same slot, never a 2nd append.)
            // Were len instead register-homed and flushed only at the back-edge, a
            // post-bump exit would persist a STALE len — which is precisely why len lives
            // in memory here. The realloc a full `append` would do never appears on-trace
            // — it was peeled to the guard_append side-exit.
            //
            // Register discipline: rax/rcx are scratch and are never allocation homes
            // (ALLOC_ORDER excludes them), so no operand of this op is *homed* in rax/rcx
            // — the byte store may clobber rax freely, then `refBaseReg(table, .rax)`
            // re-materializes the table pointer (a callee-saved home reg is returned
            // as-is; a spilled home is reloaded fresh into rax) for the len bump.
            .astore_append => {
                const aref_ins = t.instrs[ins.a];
                // The lane store is the in-bounds astore's, presence bit included:
                // bool's in-band byte, int's width-truncating store (guard_fits
                // proved it fits) or f64's movsd (doc 47), then `bts [present],
                // idx0` — [I5] the absent→present commit point (recArraySet refuses
                // nil/out-of-lane, so it never clears). Every store lands before
                // the len bump below publishes the slot.
                try emitAStore(a, t, kinds, alloc, ins, false, i);
                // len += 1, in place in the table struct (no len_home for appends). The
                // table pointer is re-fetched into rax (the value/presence stores above
                // clobbered it). Bumping len LAST publishes the fully-written slot —
                // identical for both lanes, and the single point any later guard's
                // side-exit observes the append as already committed.
                const tbreg = try refBaseReg(a, alloc, aref_ins.a, .rax);
                try a.incMemQword(tbreg, ArrLayout.array_base + ArrLayout.asize);
            },
            // --- flattened-grid cell path (doc 14, Phase 8) ---------------------
            // garow: materialize row0 = row - 1 (the 0-based row) into the garow token's
            // home, exactly like `aref`'s idx0. The grid table is reached lazily by each
            // consumer through `garow.a`; garow itself touches only the row operand (b).
            .garow => {
                const dst = placeOfRef(alloc, i);
                const rowp = placeOfRef(alloc, ins.b);
                switch (dst) {
                    .reg => |R| {
                        try placeToReg(a, R, rowp);
                        try a.subRegImm32(R, 1);
                    },
                    .mem => |m| {
                        try placeToReg(a, .rax, rowp);
                        try a.subRegImm32(.rax, 1);
                        try a.movMemReg(.rsp, m.frameDisp(), .rax);
                    },
                    .xmm, .imm, .fk => unreachable, // row0 is an int (aref kind), never an XMM home
                }
            },
            // gcell: materialize the FLAT cell index flat = row0*stride + (col - 1) into
            // the gcell token's home. `row0` is the garow value (a), `col` the column
            // (b), and `stride` is folded as an immediate from the grid table slot — the
            // prologue `guard_stride` proved it equals the runtime stride, so the folded
            // multiply is exact for the whole native run.
            .gcell => {
                const garow_ins = t.instrs[ins.a];
                const sid = alloc.slot_id_of_ref[garow_ins.a]; // table slot (always homed)
                const stridev: i32 = alloc.slots[@intCast(sid)].grid_stride;
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a)); // rax = row0
                try a.movRegImm64(.rcx, stridev); // rcx = stride
                try a.imulRegReg(.rax, .rcx); // rax = row0*stride
                try placeToReg(a, .rcx, placeOfRef(alloc, ins.b)); // rcx = col
                try a.addRegReg(.rax, .rcx); // rax = row0*stride + col
                try a.subRegImm32(.rax, 1); // flat = row0*stride + (col - 1)
                try regToPlace(a, placeOfRef(alloc, i), .rax);
            },
            // guard_gcol: col in [1, stride], else side-exit. `col` is b; `stride` is
            // folded from the grid table slot (gcell.a = garow, garow.a = table slot).
            // Together with the garow's guard_bounds (row0 <u rows) this proves the flat
            // index lands inside the `cap*stride` buffer.
            .guard_gcol => {
                const gcell_ins = t.instrs[ins.a];
                const garow_ins = t.instrs[gcell_ins.a];
                const sid = alloc.slot_id_of_ref[garow_ins.a];
                const stridev: i32 = alloc.slots[@intCast(sid)].grid_stride;
                const colreg = try refBaseReg(a, alloc, ins.b, .rcx);
                try a.cmpRegImm32(colreg, 1);
                try jccNativeExit(a, exit_labels, i, .l); // col < 1 → side-exit (≤0 / grow)
                try a.cmpRegImm32(colreg, stridev);
                try jccNativeExit(a, exit_labels, i, .g); // col > stride → side-exit (grow)
            },
            // guard_gpresent: the cell must hold a value (a hole decodes as nil, which
            // the int cell kind can't carry). `bt [present], flat` against the per-cell
            // presence bitmap, indexed by the gcell flat index.
            .guard_gpresent => {
                const gcell_ins = t.instrs[ins.a];
                const garow_ins = t.instrs[gcell_ins.a];
                const preg = try arrayFieldReg(a, alloc, garow_ins.a, .present, .rax, i);
                const flatreg = try refBaseReg(a, alloc, ins.a, .rcx);
                try a.btMemReg(preg, 0, flatreg);
                try jccNativeExit(a, exit_labels, i, .ae); // CF==0 → hole → side-exit
            },
            // gload: load the grid cell at the flat index (gcell value) and decode by the
            // grid_elem width into the gload's home. Int lanes sign-extend (zero-extend
            // u8) into a GP home (matching `array.decodeGridCell`); the f64 lane `movsd`s
            // the raw 8-byte double at `[data + flat*8]` into an XMM/spill float home —
            // no decode/rounding (decodeGridCell for `.f64` is a raw `@bitCast`, so the
            // bits move byte-identically, 8-mode parity inherited). Mirrors the aload arm.
            .gload => {
                const gcell_ins = t.instrs[ins.a];
                const garow_ins = t.instrs[gcell_ins.a];
                const datareg = try arrayFieldReg(a, alloc, garow_ins.a, .data, .rax, i);
                const flatreg = try refBaseReg(a, alloc, ins.a, .rcx);
                if (ins.aux == F64_LANE) {
                    try a.leaRegMemSib(.rax, datareg, flatreg, 8, 0); // rax = &data[flat]
                    switch (placeOfRef(alloc, i)) {
                        .xmm => |x| try a.movsdRegMem(x, .rax, 0),
                        .mem => |m| {
                            try a.movsdRegMem(XMM_SCRATCH0, .rax, 0);
                            try a.movsdMemReg(.rsp, m.frameDisp(), XMM_SCRATCH0);
                        },
                        .reg, .imm, .fk => unreachable, // a float never homes in a GP register
                    }
                } else if (ins.aux == U8_LANE) {
                    try a.loadRegMemSib(.rax, datareg, flatreg, 1, false, 0); // movzx
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                } else {
                    const w = intLaneWidth(ins.aux);
                    try a.loadRegMemSib(.rax, datareg, flatreg, w, true, 0); // sign-extend
                    try regToPlace(a, placeOfRef(alloc, i), .rax);
                }
            },
            // gstore: write the cell at the flat index, then set the presence bit LAST
            // (the absent→present commit point). An int lane does a width-truncating
            // store (guard_fits proved the value fits grid_elem); the f64 lane stages
            // the value into a scratch XMM and `movsd`s the raw double at `[data+flat*8]`
            // (full-width, no truncation — `encodeGridCell` for `.f64` is a raw
            // `@bitCast`, so the bits commit byte-identically). Mirrors the in-bounds
            // `astore` int / f64 paths.
            .gstore => {
                try emitGStore(a, t, alloc, ins, i);
            },
            // The kind cases below are `ngalloc.bodyExitShape`'s
            // `.truth_true`/`.truth_false`: change both together.
            .guard_true => switch (kinds[ins.a]) {
                .nil => try jmpNativeExit(a, exit_labels, i),
                // Every non-bool proven value is statically truthy (only
                // nil/false are falsy in Lua) → guard always passes (no-op).
                .int, .float, .ptr, .func, .native, .heap => {},
                .bool => if (alloc.loc[ins.a] == .flags) {
                    const c = t.instrs[ins.a];
                    const ck: Kind = if (kinds[c.a] == .float or kinds[c.b] == .float) .float else kinds[c.a];
                    try jccNativeExit(a, exit_labels, i, invertCond(compareCond(c.op, ck))); // false → side-exit
                } else {
                    switch (placeOfRef(alloc, ins.a)) {
                        .reg => |r| try a.cmpRegImm32(r, 0),
                        .mem => |m| try a.cmpQwordMemImm8(m.base, m.disp, 0),
                        .imm => |v| {
                            try a.movRegImm32Sx(.rax, v);
                            try a.cmpRegImm32(.rax, 0);
                        },
                        .xmm, .fk => unreachable, // a bool is never homed in an XMM
                    }
                    try jccNativeExit(a, exit_labels, i, .e); // false (0) → side-exit
                },
                .none, .aref, .href, .boxed => unreachable, // proveKinds restricts to inspected value kinds
            },
            .guard_false => switch (kinds[ins.a]) {
                .nil => {},
                // A non-bool proven value is never falsy → always side-exit.
                .int, .float, .ptr, .func, .native, .heap => try jmpNativeExit(a, exit_labels, i),
                .bool => if (alloc.loc[ins.a] == .flags) {
                    const c = t.instrs[ins.a];
                    const ck: Kind = if (kinds[c.a] == .float or kinds[c.b] == .float) .float else kinds[c.a];
                    try jccNativeExit(a, exit_labels, i, compareCond(c.op, ck)); // true → side-exit
                } else {
                    switch (placeOfRef(alloc, ins.a)) {
                        .reg => |r| try a.cmpRegImm32(r, 0),
                        .mem => |m| try a.cmpQwordMemImm8(m.base, m.disp, 0),
                        .imm => |v| {
                            try a.movRegImm32Sx(.rax, v);
                            try a.cmpRegImm32(.rax, 0);
                        },
                        .xmm, .fk => unreachable, // a bool is never homed in an XMM
                    }
                    try jccNativeExit(a, exit_labels, i, .ne); // true (≠0) → side-exit
                },
                .none, .aref, .href, .boxed => unreachable, // proveKinds restricts to inspected value kinds
            },
            // Doc 57: value pins. On an invariant slot the prologue compared tag
            // and payload once → nothing here. On a carried slot or an internal
            // φ the value changes per iteration → compare the 0/1 payload with
            // the pin and side-exit on a mismatch. `guard_is_nil` is always the
            // prologue check (proveKinds: its operand is a `.nil` slot_load,
            // which is never carried).
            .guard_is_nil => {},
            // Doc 63 §5.10.7: proven `.bool` (proveKinds), so it cannot fail.
            .guard_bool => {},
            .guard_is_false, .guard_is_true => {
                if (!ngalloc.pinHoisted(t, alloc.slots, alloc.slot_id_of_ref, ins.a)) {
                    const want: i8 = @intFromBool(ins.op == .guard_is_true);
                    switch (placeOfRef(alloc, ins.a)) {
                        .reg => |r| try a.cmpRegImm32(r, want),
                        .mem => |m| try a.cmpQwordMemImm8(m.base, m.disp, want),
                        .imm => |v| {
                            try a.movRegImm32Sx(.rax, v);
                            try a.cmpRegImm32(.rax, want);
                        },
                        .xmm, .fk => unreachable, // a bool is never homed in an XMM
                    }
                    try jccNativeExit(a, exit_labels, i, .ne);
                }
            },
            // Doc 57: `not` of a proven bool (canonical 0/1) → `xor 1`.
            .not => {
                const dst = placeOfRef(alloc, i);
                try placeToReg(a, .rax, placeOfRef(alloc, ins.a));
                try a.xorRegImm32(.rax, 1);
                try regToPlace(a, dst, .rax);
            },
            .loop => {
                // [RV-2] write-only slots commit to regs[] BEFORE the shuffle, so the
                // shuffle can't clobber a write-only source that aliases a carried home.
                for (alloc.slots) |s| {
                    if (s.class != .write_only) continue;
                    // Commit the value at its store_ref location (the slot has no home).
                    // flushSlot tags by kind (TAG_FLOAT + movsd for a float store).
                    try flushSlot(a, @as(i32, s.slot), s.kind, placeOfRef(alloc, @intCast(s.store_ref)));
                }
                // PHI shuffle: carried home(slot) <- store_ref location. A win-2
                // coalesced slot already updated its home in place (the move would be a
                // self-move), so it is dropped from the parallel move entirely.
                var nmoves: usize = 0;
                for (alloc.slots) |s| {
                    // Doc 39: a steady-φ slot's entry home is dead post-run-once —
                    // its carried value rides the internal φ's move below (the
                    // entry home's register class may not even match the steady
                    // kind), so the slot-home move is skipped entirely.
                    if (s.class == .carried and !s.coalesced and s.steady_phi < 0) nmoves += 1;
                }
                // Internal φs (Phase E2): each updates its computed home from its
                // back-edge value `b` in this same parallel shuffle — the move set
                // spans both register files, so a φ↔slot cycle is broken correctly.
                for (t.instrs) |p| {
                    if (p.op == .phi and p.aux == trace.PHI_INTERNAL) nmoves += 1;
                }
                const moves = try gpa.alloc(Move, nmoves);
                defer gpa.free(moves);
                const done = try gpa.alloc(bool, nmoves);
                defer gpa.free(done);
                var mi: usize = 0;
                for (alloc.slots) |s| {
                    if (s.class != .carried or s.coalesced or s.steady_phi >= 0) continue;
                    moves[mi] = .{
                        .dst = slotHomePlace(s),
                        .src = placeOfRef(alloc, @intCast(s.store_ref)),
                        .is_float = s.kind == .float,
                    };
                    mi += 1;
                }
                for (t.instrs, 0..) |p, pi| {
                    if (p.op != .phi or p.aux != trace.PHI_INTERNAL) continue;
                    moves[mi] = .{
                        .dst = placeOfRef(alloc, pi), // the φ's computed home
                        .src = placeOfRef(alloc, @intCast(p.b)), // its back-edge update
                        .is_float = kinds[pi] == .float,
                    };
                    mi += 1;
                }
                try emitParallelMove(a, moves, done);
                try a.incReg(.rbx);
                // Doc 77: the only bound on a trace that loops on its own
                // back-edge is a guard failing, and in a pure loop none does.
                // After the shuffle every carried home holds the next
                // iteration's inputs, so the state equals a guard exit at the
                // top of an iteration. One byte, one predictable branch. The
                // byte is the host's (`Heap.requestInterrupt`), never a
                // counter the program moves. No heap (a bare test page) means
                // no host to ask. Only every `INTERRUPT_POLL_LAPS`-th trip
                // reads it: `rbx` already counts trips (chain-cumulative, so
                // it only paces the check, it decides nothing), and the hot
                // path then costs one `test` fused with the back-edge branch,
                // with no `movabs` and no load. Latency to Ctrl-C is at most
                // that many trips.
                if (heap) |h| {
                    try a.testRegImm32(.rbx, INTERRUPT_POLL_LAPS - 1);
                    try a.jcc(.ne, loop_top);
                    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&h.interrupt_requested))));
                    try a.cmpByteMemImm(.rax, 0, 0);
                    try a.jcc(.ne, interrupt_exit);
                    interrupt_used = true;
                }
                try a.jmp(loop_top);
            },
            .link => {
                // Doc 39: peel is gated on `link_target == null` at recording, so a
                // peeled trace can never carry a `.link` terminal.
                std.debug.assert(!t.peeled);
                // A link-terminated continuation is a one-shot hand-off, not a loop
                // back-edge. Flush every slot-bound φ snapshot directly into regs[]
                // so the linked inner root sees exactly the same entry state as the
                // tier-1a `.link` arm's `flushPhiWriteback`.
                //
                // doc 34: use the STORE value's kind for the tag, not the slot's load
                // kind. In a `.link` trace, a carried slot may be type-unstable
                // (loaded float, stored int — e.g. spectral-norm's `a` accumulator
                // resets to int 0). The receiving trace's prologue re-checks the type,
                // so flushing with the true store type is correct.
                try emit.emitExitWrites(a, t, kinds, alloc, .writeback, i);
                // Doc 87 Phase 3: inline glue frame-motion commit AFTER all
                // caller + new-callee φ writes flushed, shifting `rdi`/`rsi`
                // to the target frame's base.
                if (t.glue) |gm| {
                    const ctx = seed_ctx.?;
                    try emit.emitInlineGlueMove(a, ctx, ctx.frame_abi.?, gm, ins.aux);
                }
                try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(i));
                if (shared_exit != null) try emitSilentSite(a, silent_emissions, metadata_cells, i, .link_terminal);
                // 2.3c-2a: record this `.link` transition (chain source C→I) before the
                // handoff. `exit_instr` = i is now in memory; `exit_reason` is the inherited
                // `.normal`.
                try emitLedgerAppend(a, trace_id, .link_terminal);
                // Chainable: the `.link` terminal is a single-contract hand-off, so
                // its exit jumps through slot[i] (default `shared_exit`, armed → child).
                try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, slotAddr(slots, i));
            },
            // Doc 44 P0: the one-shot head-trace close — `.link`'s flush
            // discipline with a plain (never chainable) exit. Flush every
            // slot-bound φ snapshot into regs[] with the STORE value's kind
            // (the `.link` doc-34 rule: tier-0 re-checks types at the resume
            // pc, so load/store instability is safe), publish the terminal's
            // instruction index, and return through `shared_exit` — no slot
            // indirection, no arm patch site: the dispatcher's terminal
            // consumer (doc 44) owns resumption at `terminal.aux`.
            .terminal => {
                std.debug.assert(!t.peeled); // head closes bypass peel
                try emit.emitExitWrites(a, t, kinds, alloc, .writeback, i);
                // Doc 44 D11 / doc 54: native frame push at the self-call
                // terminal — a LOWERING decision only (recording and tier-1a
                // keep the interp terminal; the ten-leg matrix keeps its D10
                // shape). The flush above already materialized the caller
                // window, including the argument registers the callee layout
                // reads. The inline push sequence pushes a REAL VM frame
                // (opCall-verbatim: depth, stack_top, call_seq stream, region
                // context) and refreshes the episode ctx, so this page shifts
                // its lane pointers onto the pushed window (self-call ⇒ same
                // proto ⇒ compile-time `num_registers`) and re-enters its own
                // body: `entry_rbx` re-snapshots the unchanged rbx (harmless),
                // then the seed prologue + hoisted entry-type guards re-run
                // against the NEW activation — the ordinary_entry replica
                // (`linked_loop_done = 0`) keeps the materialization mode
                // clean. Any refusal falls through to the plain terminal exit
                // below, byte-identical to pre-D11 (tier-0 re-executes the
                // call generically, raising any overflow error itself).
                var no_push: ?x64.Label = null;
                const term = t.instrs[i];
                // Doc 54 P0: commit-time static push eligibility — the four
                // terminal-shape checks the helper re-derived per push are
                // record-time invariants of the committed page (`term.aux`
                // and the proto's code are immutable), so they move to
                // emission: an ineligible page gets NO push epilogue at all
                // (the old callout declined on every single push — pure
                // waste), and an eligible one bakes `instr.a/b/c` as
                // immediates.
                // A dynamic argument window (`b == all_results`) pushes with the
                // count the recorder resolved (`term.b` = the window's end + 1).
                const push_static: ?bytecode.Instr = blk: {
                    const proto_ = t.anchor.proto;
                    if (term.aux < 0 or term.aux >= proto_.code.len) break :blk null;
                    var ci = proto_.code[@intCast(term.aux)];
                    if (ci.op != .call) break :blk null;
                    if (ci.b == bytecode.all_results) {
                        if (term.b == 0 or term.b - 1 <= ci.a) break :blk null;
                        ci.b = @intCast(term.b - 1 - ci.a - 1);
                    }
                    if (proto_.is_vararg) break :blk null;
                    break :blk ci;
                };
                // Head pages descend into themselves — doc 54 P0: via the
                // INLINE push sequence (no C-ABI callout; decline = the
                // plain terminal exit below). Continuation pages ride the
                // SAME inline sequence in fall-through mode (doc 54 P2) and
                // continue into their dedicated `.call_head` trailing slot.
                if (trace_code.anchorKind(t.anchor.pc) == .head and
                    @as(trace.TerminalKind, @fromBackingInt(@intCast(@as(u16, @intCast(term.a))))) == .self_call_interp)
                {
                    if (push_static) |ci| if (seed_ctx) |ctx| if (ctx.frame_abi) |abi| {
                        const decline = try a.label();
                        try emit.emitInlineSelfPush(a, ctx, abi, .{
                            .callee_slot = ci.a,
                            .nargs = ci.b,
                            .ret_count = ci.c,
                            .term_aux = term.aux,
                            .num_params = t.anchor.proto.num_params,
                            .nreg = t.anchor.proto.num_registers,
                            .proto_addr = @intFromPtr(t.anchor.proto),
                        }, body_entry, decline);
                        no_push = decline;
                    };
                } else if (trace_code.anchorKind(t.anchor.pc) == .cont and
                    @as(trace.TerminalKind, @fromBackingInt(@intCast(@as(u16, @intCast(term.a))))) == .self_call_interp)
                {
                    // Doc 54 P2: the cont push rides the same inline sequence
                    // as the head push (the C-ABI helper is deleted), in
                    // fall-through mode — after the committed push the lanes
                    // sit on the pushed window and control falls through to
                    // the cross-page `.call_head` dispatch below. A
                    // continuation still performs the real push even while
                    // its call-head slot is unarmed: the committed
                    // `.call_push` final row is the formation evidence path
                    // (consume-at-entry learns the *actual* selected head
                    // page and arms this owner after hotguard evidence);
                    // pre-gating on an armed slot would make formation
                    // circular — no push => no final row => no pending arm.
                    if (push_static) |ci| if (seed_ctx) |ctx| if (ctx.frame_abi) |abi| if (shared_exit) |se| {
                        const decline = try a.label();
                        try emit.emitInlineSelfPush(a, ctx, abi, .{
                            .callee_slot = ci.a,
                            .nargs = ci.b,
                            .ret_count = ci.c,
                            .term_aux = term.aux,
                            .num_params = t.anchor.proto.num_params,
                            .nreg = t.anchor.proto.num_registers,
                            .proto_addr = @intFromPtr(t.anchor.proto),
                        }, null, decline);
                        // Cross-page dispatch through the trailing
                        // `.call_head` slot — two-mode (doc 54 P2).
                        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&slots[t.instrs.len + RET_CONT_SLOTS]))));
                        try a.movRegMem(.rax, .rax, 0);
                        const rows_tail = try a.label();
                        const cap_decline = try a.label();
                        // Miss (unarmed): the committed push's final
                        // `.call_push` row + return to the dispatcher, which
                        // reloads the pushed frame at pc 0.
                        try a.movRegImm64(.rcx, @bitCast(@as(u64, se)));
                        try a.cmpRegReg(.rax, .rcx);
                        try a.jcc(.e, rows_tail);
                        // Armed. Row-free only while the ledger is EMPTY — a
                        // rows-first episode keeps today's positional row and
                        // the forced-yield cap at the jump.
                        try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "ledger_len"), 0);
                        try a.jcc(.ne, rows_tail);
                        // Row-free: publish the slot's hit counter, mark the
                        // episode, jump straight into the child head's
                        // `ordinary_entry`. No row, no completed/exit_instr/
                        // final_trace_id stores (the eventual real exit
                        // stamps its own), no forced-yield check — the
                        // descent budget consumed at the sequence top is the
                        // blackout bound.
                        try emit.emitRowFreeHitPublish(a, ctx, &link_hit_counters[t.instrs.len + RET_CONT_SLOTS], cap_decline);
                        try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "frame_motion_taken"), 1);
                        // P2 amendment: a committed cross-page frame hop
                        // re-opens the one-rowless-sibling-hop window.
                        try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), 0);
                        try a.jmpReg(.rax);
                        // Touched-list overflow: end the episode through the
                        // ordinary miss shape (final row + dispatcher
                        // bounce); the next episode drains fresh.
                        a.bind(cap_decline);
                        try a.movRegImm64(.rax, @bitCast(@as(u64, se)));
                        a.bind(rows_tail);
                        // Stash the dispatch target across the row append
                        // (`emitLedgerAppend` clobbers rax/rcx; r10 is dead
                        // scratch here and nothing below writes it).
                        try a.movRegReg(.r10, .rax);
                        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(i));
                        try emitLedgerAppend(a, trace_id, .call_push);
                        // A cap cut can return before the child stamps itself.
                        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
                        try a.movRegReg(.rax, .r10);
                        try emitForcedYieldCheck(a, se);
                        try a.jmpReg(.rax);
                        no_push = decline;
                    };
                }
                // Doc 44 D12c / doc 54 P1: native frame pop at the return
                // terminal — the symmetric twin of the push above, and like
                // it a LOWERING decision only (recording and tier-1a keep
                // the interp terminal). The flush above materialized the
                // callee window, return-value registers included, so the
                // INLINE pop sequence copies results into the parent lane
                // window verbatim opRet. Static eligibility mirrors the
                // push: an ineligible page emits NO pop epilogue at all
                // (fail closed — the old C-ABI helper declined on every
                // single pop, pure waste); an eligible one bakes `instr.a/b`
                // as immediates and leaves only the descent byte, the
                // net-pushed floor, the open-upvalue ceiling, and the
                // dynamic return wiring as runtime checks. A committed pop
                // exits through a DISTINCT `.ret_pop` ledger row (top frame
                // = the popped-into caller at its frozen cursor — the motion
                // consumer's resume contract); any decline falls through to
                // the plain `head_terminal` exit, byte-identical to pre-D12c
                // (tier-0 re-executes the `ret` generically).
                // Doc 77 §8: a `return_closed_interp` terminal's `ret_close`
                // ran its closes on trace, so its pop is a `ret`'s; its
                // decline resumes tier 0 with the closes done
                // (`interp.resumeClosedRet`), never re-executing them.
                const term_kind: trace.TerminalKind = @fromBackingInt(@intCast(@as(u16, @intCast(term.a))));
                if (term_kind == .return_interp or term_kind == .return_closed_interp) {
                    // A dynamic `ret a, all_results` pops with the count the
                    // recorder resolved (`term.b` = the window's end + 1): the
                    // values the trace wrote back are exactly `[a, end)`, and
                    // a caller that itself wants `all_results` still declines
                    // at run time (step 5), leaving tier-0 the published top.
                    const pop_static: ?struct { ci: bytecode.Instr, count: u32 } = blk: {
                        const proto_ = t.anchor.proto;
                        if (proto_.is_vararg) break :blk null;
                        if (term.aux < 0 or term.aux >= proto_.code.len) break :blk null;
                        const ci = proto_.code[@intCast(term.aux)];
                        const want_op: @TypeOf(ci.op) = if (term_kind == .return_closed_interp) .ret_close else .ret;
                        if (ci.op != want_op) break :blk null;
                        const count: u32 = if (ci.b == bytecode.all_results) dyn: {
                            if (term.b == 0 or term.b - 1 < ci.a) break :blk null;
                            break :dyn @as(u32, term.b - 1) - ci.a;
                        } else ci.b;
                        if (@as(u32, ci.a) + count > proto_.num_registers) break :blk null;
                        break :blk .{ .ci = ci, .count = count };
                    };
                    if (pop_static) |ps| if (seed_ctx) |ctx| if (ctx.frame_abi) |abi| {
                        const no_pop = try a.label();
                        try emit.emitInlineSelfRetPop(a, ctx, abi, .{
                            .a_reg = ps.ci.a,
                            .count = @intCast(ps.count),
                            .nreg = t.anchor.proto.num_registers,
                            .proto_addr = @intFromPtr(t.anchor.proto),
                        }, no_pop);
                        try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "popped_frames"));
                        try a.addRegImm32(.rax, 1);
                        try a.movMemReg(.rdx, @offsetOf(NativeResult, "popped_frames"), .rax);
                        // Doc 54 P2: the armed `.ret_cont` chain runs BEFORE
                        // the committed-pop row so a row-free hit appends
                        // nothing. Dynamic resume-PC dispatch: keys and
                        // target cells are stable page-owned storage;
                        // publication writes the key before the target. Each
                        // armed hit splits two-mode on `ledger_len`; a miss
                        // (no key / unarmed slot / touched-list overflow)
                        // exits with the committed pop's final `.ret_pop` row
                        // — the formation evidence path.
                        const miss = try a.label();
                        var rows_hit: ?x64.Label = null;
                        if (shared_exit != null) rows_hit = try a.label();
                        if (shared_exit) |se| {
                            const nreg: i32 = t.anchor.proto.num_registers;
                            for (ret_cont_keys, 0..) |*key, ki| {
                                const next = try a.label();
                                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(ctx))));
                                try a.movRegMem32(.rax, .rax, @offsetOf(NativeSeedCtx, "ret_resume_pc"));
                                try a.movRegImm64(.rcx, @bitCast(@as(u64, @intFromPtr(key))));
                                // Keys are u32: a qword comparison also reads the
                                // next key (and reads past the final key).
                                try a.movRegMem32(.rcx, .rcx, 0);
                                try a.cmpRegReg(.rax, .rcx);
                                try a.jcc(.ne, next);
                                try a.movRegImm64(.rcx, @bitCast(@as(u64, @intFromPtr(&slots[t.instrs.len + ki]))));
                                try a.movRegMem(.rax, .rcx, 0);
                                try a.movRegImm64(.rcx, @bitCast(@as(u64, se)));
                                try a.cmpRegReg(.rax, .rcx);
                                try a.jcc(.e, next);
                                // Armed hit. Row-free only on an EMPTY ledger
                                // (rows-first episodes stay positional).
                                try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "ledger_len"), 0);
                                try a.jcc(.ne, rows_hit.?);
                                // Row-free: counter publish, episode mark,
                                // lane shift onto the popped-into caller
                                // window, dispatch. No row, no scalar-exit
                                // stores, no forced-yield (the budget is the
                                // bound).
                                try emit.emitRowFreeHitPublish(a, ctx, &link_hit_counters[t.instrs.len + ki], miss);
                                try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "frame_motion_taken"), 1);
                                // P2 amendment: committed frame hop —
                                // re-open the one-rowless-sibling-hop window.
                                try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), 0);
                                try a.subRegImm32(.rdi, nreg);
                                try a.subRegImm32(.rsi, nreg * 8);
                                try a.jmpReg(.rax);
                                a.bind(next);
                            }
                        }
                        a.bind(miss);
                        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(i));
                        try emitLedgerAppend(a, trace_id, .ret_pop);
                        try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);
                        if (shared_exit) |se| {
                            // Rows-first episode's armed hit: today's
                            // positional `.ret_pop` row + the cap-bounded
                            // dispatch, byte-equivalent to the pre-P2 path.
                            const nreg: i32 = t.anchor.proto.num_registers;
                            a.bind(rows_hit.?);
                            // Stash the dispatch target across the row append
                            // (`emitLedgerAppend` clobbers rax/rcx; r10 is
                            // dead scratch here).
                            try a.movRegReg(.r10, .rax);
                            try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(i));
                            try emitLedgerAppend(a, trace_id, .ret_pop);
                            // A cap cut returns before a child stamps itself.
                            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
                            try a.movRegReg(.rax, .r10);
                            try a.subRegImm32(.rdi, nreg);
                            try a.subRegImm32(.rsi, nreg * 8);
                            try emitForcedYieldCheck(a, se);
                            try a.jmpReg(.rax);
                        }
                        a.bind(no_pop);
                    };
                }
                if (no_push) |l| a.bind(l);
                // The plain terminal exit hands tier-0 an unexecuted `ret`/call.
                // When it reads a dynamic window the recorder resolved
                // (`term.b` = end + 1, in the leaf's registers), publish it as
                // `reg_top` first: the trace never maintained it, and every
                // value of the window was just written back. Reached only by a
                // declined or absent push/pop, so no callee is running. The
                // gate above guarantees the ctx and ABI exist.
                if (term.b != 0) {
                    const ctx = seed_ctx.?;
                    const abi = ctx.frame_abi.?;
                    try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(ctx))));
                    try a.movRegMem(.rax, .r9, @offsetOf(trace_code.NativeSeedCtx, "base"));
                    try a.addRegImm32(.rax, @as(i32, term.b) - 1);
                    try a.movRegMem(.r8, .r9, @offsetOf(trace_code.NativeSeedCtx, "vm"));
                    try a.movMemReg(.r8, abi.vm_reg_top_off, .rax);
                    try a.movByteMemImm(.r8, abi.vm_reg_top_pending_off, 1);
                }
                try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(i));
                try emitLedgerAppend(a, trace_id, .head_terminal);
                try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);
            },
            // A φ emits no code in the body: a slot-bound φ's writeback is driven by
            // its slot's `.carried`/`.write_only` class above (the back-edge shuffle /
            // deopt flush read `store_ref`, which was set from this φ's `b` in
            // `analyzeInner`). An internal φ's home is seeded at the `.preheader` arm
            // and updated in the back-edge shuffle — also nothing here.
            .phi => {},
            // Phase E1/E2: the preheader marker. The run-once region (instructions
            // before it) was just emitted by the loop above, physically ahead of
            // loop_top. Seed each internal φ's computed home from its init (a run-once
            // value, already materialized), then bind loop_top so everything below
            // repeats each iteration. A preheader-less trace bound loop_top earlier.
            .preheader => {
                for (t.instrs, 0..) |p, pi| {
                    if (p.op != .phi or p.aux != trace.PHI_INTERNAL) continue;
                    try movePlace(a, placeOfRef(alloc, pi), placeOfRef(alloc, @intCast(p.a)));
                }
                a.bind(loop_top);
            },
            else => unreachable, // proveKinds rejected everything else
        }
    }

    // Per-guard side-exit stubs. Each writes the deterministic failing IR index, RESOLVES
    // its dispatch target into the memory-staged `NativeResult.exit_target`, then jumps to
    // the shared single-snapshot flush (`deopt_exit`), which flushes carried homes, writes
    // `completed`, and jumps `qword [rdx+exit_target]` (2.3c-0). The resolved target lives
    // in a `*NativeResult` field (not a register) because `flushSlot`'s spilled-payload
    // path clobbers rax — a register-staged holder would not survive the flush.
    //
    // Ordinary guard: resolve THROUGH its OWN `slot[ei]` (deref it now — arming only
    // happens between native runs, so the value is stable across the flush) — default
    // `shared_exit` (byte-identical to 2.1's direct jump), armed to a child body entry in
    // 2.3c-1. Loop-done guard: the `linked_loop_done != 0` case jumps to the linked-
    // materialized stub (mode 1); the ORDINARY fallthrough (mode 0) must bypass `slot[ei]`
    // — that slot is EXCLUSIVELY the linked exit (P-C option (b) invariant) — so it
    // resolves directly to `shared_exit`.
    var linked_loop_done_ok = true;
    // Doc 89 §6.2: a committed page's exits with work past the iteration
    // start share one tail into the restore trampoline, and end the burst
    // with a terminal `.committed` row (`replayLedger` consumes it). Doc 89
    // §6.15 item 8: that includes a loop-done guard whose record does work.
    // It restores its own post-loop record like any other committed exit,
    // and the exit side, not a linked branch, takes it into the code past
    // the loop. A loop-done guard merged to the iteration start (§6.6) is an
    // ordinary loop-done deopt, which a linked fusion cannot model: the
    // branch below then clears `linked_loop_done_ok`.
    const committed_tail: ?x64.Label = if (restore_tail != null) try a.label() else null;
    var committed_stubs: usize = 0;
    for (exit_labels, 0..) |maybe_l, ei| {
        if (maybe_l) |l| {
            // Home coalescing orders in-place carried updates after every
            // exit `opMayExitInBody` names, and the allocator extends
            // snapshot-ref liveness only to those (`analyzeInner`): an exit
            // outside it could commit a partial iteration or read recycled
            // homes.
            std.debug.assert(opMayExitInBody(t, kinds, alloc.slots, alloc.slot_id_of_ref, ei));
            a.bind(l);
            try emit.emitAbiRestore(a, xalloc);
            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), @intCast(ei));
            // Doc 45 D6: an `inline_effects` page's exits never open a patch
            // window and never take the linked loop-done branch (codex
            // points 6/7): each is terminal. Two shapes (doc 89 §6.17 P3:
            // the eager guard_gc, the third, is gone; an unmerged exit with
            // no record fails the compile):
            //   merged     → a one-shot's branch guard no effect precedes
            //                (doc 89 §6.17 P2, `isMergedInlineExit`), also
            //                `snap == 0`: stage slot[ei] for a
            //                `.sibling_handoff` and take `deopt_exit`, as an
            //                ordinary one-shot branch guard does.
            //   snap  > 0  → restore the record (doc 89 §6.17). An op that
            //                can raise stores its failure word in
            //                `runtime_error` and takes the raise tail when
            //                it is nonzero: tnew's non-`.ok` Status, or an
            //                allocating string helper's `StrResult` word
            //                (doc 45 D5; `emitStrResultCheck` — 0 for a
            //                decline, the Status for an OOM). Both stay
            //                stashed in rcx: the stub is entered straight
            //                from the body's `jcc`. Every other exit takes
            //                the committed tail, and the word stays
            //                `initResult`'s zero.
            if (inline_effects) {
                const pins = t.instrs[ei];
                if (exit_attach.isMergedInlineExit(t, ei)) {
                    // Zero allocations, zero state effects, and regs[]
                    // untouched at the entry pc.
                    if (shared_exit != null) {
                        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&slots[ei]))));
                        try a.movRegMem(.rax, .rax, 0);
                        try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                    }
                    try a.jmp(deopt_exit);
                } else if (pins.snap == 0) {
                    // Doc 89 §6.17 P3: every body exit of an inline-effects
                    // trace names a record (finalize's mandatory check) or
                    // is merged; never trust the IR.
                    return error.Unsupported;
                } else {
                    // Doc 63 §5.2: only a host op exits through a coherent
                    // snapshot (finalize's placement rule; admission refuses
                    // the rest).
                    std.debug.assert(!t.exit_snapshots[pins.snap - 1].coherent or trace_ir.isHostCoherentOp(pins.op));
                    // Every exit lowering emits is in `opMayExitInBody`'s
                    // inventory, so each one that restores has an entry.
                    std.debug.assert(ngalloc.committedExit(t, kinds, alloc.slots, alloc.slot_id_of_ref, ei));
                    const rt = restore_tail orelse return error.Unsupported;
                    try rt.stamp(a, ei, committed_stubs);
                    committed_stubs += 1;
                    if (pins.op == .tnew or pins.op == .tset or pins.op == .tset_run or pins.op == .tclone or pins.op == .tinsert or pins.op == .tremove or pins.op == .tmove or pins.op == .tsort or pins.op == .call_host or isStrAllocOp(pins.op)) {
                        try a.movMemReg32(.rdx, @offsetOf(NativeResult, "runtime_error"), .rcx);
                        try a.cmpDwordMemImm(.rdx, @offsetOf(NativeResult, "runtime_error"), 0);
                        try a.jcc(.ne, raise_tail.?);
                    }
                    try a.jmp(committed_tail.?);
                }
                continue;
            }
            // Doc 56 Phases 4–5: the exit-side stub. A published cell sends
            // this exit to its adapter (resume-coherent at `P`), but only
            // within a native call started by the dispatcher's direct entry
            // (`exit_side_ok`; every trace that call chains into included —
            // the dispatcher replays the ledger, whose `.exit_side` grammar
            // is Phase 5's). Silence does not matter (doc 56 Phase 6): a
            // promoted adapter continues silently, and an unpromoted one
            // takes its reporting path, which ends silence into a suffix
            // whose first row is its `.exit_side` row. §4.8.3
            // R1: a live ORDINARY arm (a sibling handoff, an M1
            // `ordinary_guard`, a region bridge — anything but `shared_exit`
            // in `slots[ei]`) wins: the exit takes the ordinary path it was
            // armed for. Touches only rax, rcx and the flags, all dead at a
            // coarse guard exit (rcx is outside `ALLOC_ORDER`; the bridge
            // stub below uses it too). An attachable loop-done guard is a
            // committed one (§6.15 item 8), whose slot no arm takes: it
            // stays `shared_exit`, so the compare above falls through.
            if (exit_side_cells.len != 0 and t.exitAttachable(ei)) {
                const ordinary = try a.label();
                if (shared_exit) |se| if (slotAddr(slots, ei)) |sa| {
                    try a.movRegImm64(.rax, @bitCast(@as(u64, sa)));
                    try a.movRegMem(.rax, .rax, 0);
                    try a.movRegImm64(.rcx, @bitCast(@as(u64, se)));
                    try a.cmpRegReg(.rax, .rcx);
                    try a.jcc(.ne, ordinary);
                };
                try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&exit_side_cells[ei]))));
                try a.cmpQwordMemImm8(.rax, 0, 0);
                try a.jcc(.e, ordinary);
                try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "exit_side_ok"), 0);
                try a.jcc(.e, ordinary);
                try a.jmpMem(.rax, 0);
                a.bind(ordinary);
            }
            // Doc 89 §6.2: a committed exit restores its record and returns
            // to the runtime. Every exit lowering emits is in
            // `opMayExitInBody`'s inventory, so each one with work past the
            // iteration start has a descriptor entry.
            if (!t.exitReplaysEntry(ei)) {
                std.debug.assert(ngalloc.committedExit(t, kinds, alloc.slots, alloc.slot_id_of_ref, ei));
                try restore_tail.?.stamp(a, ei, committed_stubs);
                committed_stubs += 1;
                try a.jmp(committed_tail.?);
                continue;
            }
            if (isNumericForLoopDoneGuard(t, ei)) {
                // [doc 30 §6 named coupling] Only emit the linked branch when the
                // snapshot walk can commit EVERY sunk store below the guard — a
                // range containing `sgm_setpos` (which the walk's closed inventory
                // does not commit) must never take the linked path. With the branch
                // unemitted this guard is mode-0-always: ordinary deopt, tier-0
                // replays the final iteration (replay-idempotent, sound). Tier-1a
                // declines through the same predicate in flushNumericForLoopDone,
                // which also declines when the skipped `R[a+3]` may be read
                // after the loop (doc 61 §5 site 5).
                // Doc 39: a peeled trace never takes the linked-materialized path —
                // its snapshot walk has no notion of the run-once/steady split
                // (the φ snapshot would commit entry-class state). Mode-0-always:
                // ordinary deopt through `deopt_exit`, which carries the peeled
                // flush semantics.
                if (t.deopt_mode != .committed and t.linkedLoopDoneEmitted(ei)) {
                    try a.cmpQwordMemImm8(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 0);
                    try a.jcc(.ne, try nativeLinkedLoopDoneLabel(a, linked_loop_done_labels, ei));
                } else linked_loop_done_ok = false;
                // mode 0 (ordinary loop-done deopt): bypass slot[ei] → `shared_exit`.
                if (shared_exit) |se| {
                    try a.movRegImm64(.rax, @bitCast(@as(u64, se)));
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                }
            } else if (shared_exit) |se| {
                if (isCompositeBridgeCandidate(t, ei)) {
                    // Part A-v: generic edge-4 bridge stub. The slot remains
                    // `shared_exit` throughout A-v, so execution always branches to
                    // `ordinary_mini`; the armed body is dead scaffolding until A-vii.
                    const ordinary_mini = try a.label();

                    // Stub head: unarmed slots take today's ordinary deopt path.
                    try a.movRegImm64(.rax, @bitCast(@as(u64, slotAddr(slots, ei).?)));
                    try a.movRegMem(.rax, .rax, 0);
                    try a.movRegImm64(.rcx, @bitCast(@as(u64, se)));
                    try a.cmpRegReg(.rax, .rcx);
                    try a.jcc(.e, ordinary_mini);

                    // Cap check FIRST, before any VM-state or result mutation beyond
                    // the legacy exit_instr write above. Reserve two ledger cells:
                    // this bridge receipt and the successor's terminal receipt.
                    const bridge_full = try a.label();
                    try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "ledger_len"));
                    try a.cmpRegImm32(.rax, @intCast(trace_exec.LEDGER_CAP - 2));
                    try a.jcc(.a, bridge_full);

                    try emitCompositeBridgeSnapshot(a, t, kinds, xalloc, ei);
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
                    try emitSilentSite(a, silent_emissions, metadata_cells, ei, .region_bridge);
                    try emitLedgerAppend(a, trace_id, .region_bridge);

                    // Re-resolve after the snapshot/append clobbered scratch regs,
                    // stage in the flush-immune result field, then hand off directly.
                    try a.movRegImm64(.rax, @bitCast(@as(u64, slotAddr(slots, ei).?)));
                    try a.movRegMem(.rax, .rax, 0);
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                    try a.jmpMem(.rdx, @offsetOf(NativeResult, "exit_target"));

                    // Armed, but no room for the bridge row plus the successor's
                    // terminal row: `ledger_len` is CAP − 1 here (an exit never
                    // runs on a full ledger — every armed dispatch yields at CAP).
                    // Take the ordinary deopt with the ARMED target staged: the
                    // deopt tail's row fills the ledger, and `emitForcedYieldCheck`
                    // stamps it `.yielded` and redirects to `shared_exit`. That is
                    // the cap-yield every other arm kind reports, and the evidence
                    // silent promotion waits for (`considerSilentPromotion`). A
                    // plain `.normal` deopt here made a cycle whose cap always
                    // lands on its bridge — the sieves under exit-side (doc 56
                    // G6 follow-up) — unpromotable, paying a coarse deopt, a
                    // tier-0 replay and a ledger walk every 32 rows.
                    a.bind(bridge_full);
                    try a.movRegImm64(.rax, @bitCast(@as(u64, slotAddr(slots, ei).?)));
                    try a.movRegMem(.rax, .rax, 0);
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                    const staged = try a.label();
                    try a.jmp(staged);

                    // Unarmed: VM-state/output-equivalent to the pre-A-v mini-stub.
                    a.bind(ordinary_mini);
                    try a.movRegImm64(.rax, @bitCast(@as(u64, se)));
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                    a.bind(staged);
                } else {
                    // Non-candidate ordinary guard: preserve the exact pre-A-v
                    // emission — resolve through its own slot (deref → stage).
                    try a.movRegImm64(.rax, @bitCast(@as(u64, slotAddr(slots, ei).?)));
                    try a.movRegMem(.rax, .rax, 0);
                    try a.movMemReg(.rdx, @offsetOf(NativeResult, "exit_target"), .rax);
                }
            }
            if (shared_exit != null and !isNumericForLoopDoneGuard(t, ei) and !isCompositeBridgeCandidate(t, ei))
                try emitSilentSite(a, silent_emissions, metadata_cells, ei, .deopt);
            try a.jmp(deopt_exit);
        }
    }

    // Doc 89 §6.2: the committed exit tail. The stub reloaded the ABI
    // registers and wrote `exit_instr`; the body's values are still in
    // their places. Stamp `completed`, the reason, the terminal ledger row
    // and the final id, then hand the descriptor (rax) to the restore
    // trampoline, which saves the allocatable registers, runs
    // `restoreExit` and leaves through `shared_exit`.
    if (restore_tail) |rt| {
        // One stub per descriptor entry: `opMayExitInBody` is exactly the
        // set of ops lowering emits an exit for, so a descriptor entry with
        // no stub means the inventory drifted.
        if (std.debug.runtime_safety and committed_stubs != rt.desc.exits.len) {
            for (rt.desc.exits) |e| if (exit_labels[e.exit_instr] == null)
                std.debug.panic("exit %{d} ({s}) has a restore entry but no stub: opMayExitInBody drifted from lowering", .{ e.exit_instr, @tagName(t.instrs[e.exit_instr].op) });
            unreachable;
        }
        // Each tail: `completed`, the reason, the terminal ledger row and
        // the final id, then the descriptor (rax) to the trampoline.
        // `runtime_error` is zero from `initResult` unless a raise-capable
        // stub stored a status there, and a nonzero one takes the raise
        // tail, which ends the episode: no tail writes it.
        const Tail = struct { label: ?x64.Label, reason: trace_exec.ExitReason, kind: trace_exec.LedgerKind };
        const tails = [_]Tail{
            .{ .label = committed_tail, .reason = .committed, .kind = .committed },
            .{ .label = raise_tail, .reason = .raise, .kind = .raise },
        };
        for (tails) |tail| {
            const l = tail.label orelse continue;
            a.bind(l);
            try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @intCast(@backingInt(tail.reason)));
            try emitLedgerAppend(a, trace_id, tail.kind);
            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
            try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(rt.desc))));
            try a.movRegImm64(.rcx, @bitCast(@as(u64, rt.trampoline)));
            try a.jmpReg(.rcx);
        }
    }

    // LINKED_LOOP_DONE_EXIT: only used by `runLinkedLoopDone`. The ordinary native
    // side-exit path leaves the failing iteration for tier-0 replay; a native link
    // chain consumes the post-loop continuation instead, so it must commit the
    // post-guard stores and phi snapshot before returning.
    for (linked_loop_done_labels, 0..) |maybe_l, ei| {
        if (maybe_l) |l| {
            a.bind(l);
            // Doc 89 §6.15 item 8: only an entry-replay page links a
            // loop-done; a committed one restores its record and returns.
            std.debug.assert(t.deopt_mode != .committed);
            try emitLinkedLoopDoneSnapshot(a, t, kinds, xalloc, ei);
            try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
            if (shared_exit != null) try emitSilentSite(a, silent_emissions, metadata_cells, ei, .loop_done_linked);
            // 2.3c-2a: record this loop-done transition (chain source I→C once 2.3c-2c
            // arms slot[ei]) before the handoff. `exit_instr` = ei was written into memory
            // by the mini-stub (its `jne` reached here); `exit_reason` is `.normal`.
            try emitLedgerAppend(a, trace_id, .loop_done_linked);
            // Chainable: the linked-loop-done stub commits the post-guard state, then
            // hands off through slot[ei] (default `shared_exit`, armed → continuation).
            try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, slotAddr(slots, ei));
        }
    }

    // DEOPT_EXIT: the single snapshot flush. Write each carried home back to regs[]
    // — invariant + write-only slots are already coherent. Then write `completed`
    // to the native result out-param and return.
    a.bind(deopt_exit);
    // Doc 39: a peeled trace that has completed ZERO local iterations must leave
    // regs[] untouched — the boxes still hold the int entry state, and tier-0
    // replays iterations 1–2 from the header in full int semantics (the
    // byte-identity core; mirrors irinterp's flush-only-at-`.loop` invariant).
    // The predicate is `rbx == entry_rbx`, NOT `rbx == 0`: rbx is
    // chain-cumulative, so a body entered through an armed link starts with
    // rbx > 0 and local completions are `rbx − entry_rbx`. rax is free here —
    // the mini-stubs staged `exit_target` in MEMORY precisely because this
    // flush block clobbers rax.
    // Doc 89 §6.14: on a COMMITTED peeled page only the pre-roll reaches
    // this block (every body exit restores its record), so the homes still
    // hold the entry state the slab has, and the steady homes are not seeded:
    // the flush is skipped statically.
    var skip_flush: ?x64.Label = null;
    if (t.peeled and t.deopt_mode != .committed) {
        const l = try a.label();
        try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "entry_rbx"));
        try a.cmpRegReg(.rbx, .rax);
        try a.jcc(.e, l);
        skip_flush = l;
    }
    if (!t.isGlue() and !peeledCommitted(t)) try emitCarriedHomesFlush(a, t, kinds, xalloc);
    if (skip_flush) |l| a.bind(l);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
    // 2.3c-2a: record this ordinary / loop-done-ordinary transition. The mini-stub wrote
    // `exit_instr` = ei into memory and staged `exit_target` (its own `slot[ei]`, which
    // 2.3c-1 can arm to a child, making THIS a chain source too); `exit_reason` is
    // `.normal`. The append clobbers rax/rcx but not the memory-staged `exit_target` the
    // dispatch below reads. Precedes the final_trace_id stamp — harmless, `t.id` is the
    // same value we pass as the ledger id.
    // P2 AMENDMENT (doc 54): the rowless armed sibling fast path, tested
    // BEFORE the row append. Post-motion, an armed one-shot→one-shot
    // `.sibling_handoff` exit (gate byte set by `commitSlotMutation`'s
    // paired publish) FOLLOWS its arm without a ledger row — the carried-
    // home flush above already left the shared anchor coherent, exactly the
    // state the sibling's own prologue guards re-validate. Bounds: at most
    // ONE rowless hop between committed frame motions (`sibling_hop_taken`,
    // cleared only at committed push/pop/frame-hop points) and the descent
    // budget's pre-publication decrement-and-test. EVERY decline falls into
    // the unchanged rows tail below: the `.deopt` row appends as the
    // episode's final row and `emitForcedYieldCheck`'s motion branch
    // refuses the arm (dispatcher bounce, outcome `.normal`) — the pre-
    // amendment behaviour, now the degenerate case instead of the only one.
    var deopt_rows_tail: ?x64.Label = null;
    if (shared_exit) |se| if (seed_ctx) |ctx| {
        const old_tail = try a.label();
        // Single target load — the memory-staged resolved `slot[ei]` value
        // the mini-stub wrote (never a slot re-read: no tear). rax stays
        // the live jump target through the publish (contract-preserved).
        try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "exit_target"));
        try a.movRegImm64(.rcx, @bitCast(@as(u64, se)));
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.e, old_tail); // unarmed
        try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "frame_motion_taken"), 0);
        try a.jcc(.e, old_tail); // rows mode (no motion yet)
        try a.cmpByteMemImm(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), 4);
        try a.jcc(.ae, old_tail); // max 4 rowless sibling hops since the last motion
        // Per-slot gate byte: slot_rowless_ok[exit_instr] (layout parallel
        // to `slots`; only one-shot→one-shot sibling arms publish 1).
        try a.movRegMem32(.rcx, .rdx, @offsetOf(NativeResult, "exit_instr"));
        try a.movRegImm64(.r9, @bitCast(@as(u64, @intFromPtr(slot_rowless_ok.ptr))));
        try a.addRegReg(.r9, .rcx);
        try a.cmpByteMemImm(.r9, 0, 0);
        try a.jcc(.e, old_tail); // arm kind/endpoints not rowless-eligible
        // Descent budget: pre-publication decrement-and-test (every rowless
        // transition pays; a zero budget declines without storing).
        try a.movRegMem32(.r9, .rdx, @offsetOf(NativeResult, "descent_budget"));
        try a.subRegImm32(.r9, 1);
        try a.jcc(.s, old_tail);
        try a.movMemReg32(.rdx, @offsetOf(NativeResult, "descent_budget"), .r9);
        // Record address at runtime: counters_base + exit_instr * 24 — the
        // ordinary cells of the extended `link_hit_counters` array (rcx
        // still holds the index). Touched-list overflow → rows tail.
        try a.movRegImm64(.r10, @sizeOf(artifact.LinkHitCounter));
        try a.imulRegReg(.r10, .rcx);
        try a.movRegImm64(.r11, @bitCast(@as(u64, @intFromPtr(link_hit_counters.ptr))));
        try a.addRegReg(.r10, .r11);
        try emit.emitRowFreeHitPublishReg(a, ctx, old_tail);
        // Mark the hop window consumed, then jump straight into the
        // sibling's ordinary entry. No row, no completed/final stamps (the
        // eventual real exit stamps its own), no forced-yield check.
        try a.movzxRegMem8(.rcx, .rdx, @offsetOf(NativeResult, "sibling_hop_taken"));
        try a.addRegImm32(.rcx, 1);
        try a.movByteMemReg(.rdx, @offsetOf(NativeResult, "sibling_hop_taken"), .rcx);
        try a.jmpReg(.rax);
        deopt_rows_tail = old_tail;
    };
    if (deopt_rows_tail) |l| a.bind(l);
    try emitLedgerAppend(a, trace_id, .deopt);
    // P-B: stamp the final trace id. `emitReturn` normally does this, but here the
    // dispatch target is the resolved value the mini-stub already staged into
    // `exit_target` (its own `slot[ei]`'s value, or `shared_exit` for a loop-done
    // ordinary exit), not a fixed address baked in this shared block — so inline the id
    // stamp + dispatch.
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "final_trace_id"), @bitCast(trace_id));
    if (shared_exit) |se| {
        // 2.3c-0: frameless — dispatch through the memory-staged resolved target. The
        // mini-stub wrote `exit_target` BEFORE the flush ran, so the flush's rax clobber
        // (spilled-payload path) cannot destroy it. An unarmed ordinary `slot[ei]` holds
        // `shared_exit` (byte-identical to 2.1's direct jump); 2.3c-1 arms it to a child
        // body entry. 2.3c-2c: load the resolved target into rax and apply the forced-yield
        // cap (redirects an armed source-branch dispatch to `shared_exit` when the ledger is
        // full) before jumping. (P2 amendment: the reload is REQUIRED — the fast path
        // above and `emitLedgerAppend` both leave rax clobbered on this path; reloading
        // the memory-staged value is legal, it is not a slot re-read.)
        try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "exit_target"));
        try emitForcedYieldCheck(a, se);
        try a.jmpReg(.rax);
    } else {
        // Self-framed test page: no slot table, no shared trampoline — tear down the
        // per-trace frame and `ret` exactly as before (mini-stubs staged nothing here).
        try emitTeardown(a, frame, callee[0..callee_len]);
    }

    // PROLOGUE_FAIL: a hoisted type guard failed before this body committed any
    // iteration of its OWN loop. regs[] is untouched (the cut-1 EXIT would have
    // flushed half-initialized homes) and there is no per-body guard identity, so
    // `exit_instr = -1`. Not chainable outward (no child makes sense before the first
    // committed iteration), so it jumps straight to `shared_exit`.
    //
    // S3 (doc 17, 2.3b): write `completed = rbx`, NOT the literal 0. When this body
    // is entered fresh via the trampoline (`xor rbx,rbx`) — the only way it is
    // reached today, since nothing arms a link — rbx is provably 0 here (no `.loop`
    // back-edge `inc rbx` runs before the hoisted guards), so this is byte-identical
    // to the old `completed = 0`. Once a native parent `jmp`s into this body under
    // the shared frame (armed link, 2.3b), rbx already holds the PARENT's cumulative
    // iteration count; committing `rbx` here preserves that progress instead of
    // erasing it, so `completed = 0` at a chained child's entry-guard failure can no
    // longer wipe the chain's committed work. `movMemReg` is a full 64-bit store
    // (matching `deopt_exit`), so the `usize` field is fully written, not just its
    // low half.
    if (t.isGlue() and shared_exit != null) {
        a.bind(glue_caller_miss);
        const next_slot = slots.len - 1;
        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&slots[next_slot]))));
        try a.jmpMem(.rax, 0);
    }
    if (t.isGlue()) {
        a.bind(glue_motion_decline);
        try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "glue_motion_held"), 1);
        try a.jmp(prologue_fail_tail);
    }
    a.bind(prologue_fail);
    try a.movByteMemImm(.rdx, @offsetOf(NativeResult, "glue_motion_held"), 0);
    a.bind(prologue_fail_tail);
    try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), -1);
    // 2.3c-0b: stamp the reason so a consumer distinguishes THIS (native prologue-fail,
    // no local progress) from a tier-1a clean completion — both otherwise show
    // `exit_instr == maxInt`. Only this stub writes a non-`.normal` reason.
    try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @backingInt(trace_exec.ExitReason.prologue_fail));
    // 2.3c-2a: record the prologue-fail as the terminal transition. `exit_instr` = -1 and
    // `exit_reason` = `.prologue_fail` are in memory; a chained child's entry-guard failure
    // after the parent committed thus shows up in the ledger with its own `trace_id` and
    // zero local progress. Terminal (jumps to `shared_exit`), so it is always the LAST
    // ledger entry — never a chain source, no cap needed.
    try emitLedgerAppend(a, trace_id, .prologue_fail);
    try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);

    // INTERRUPT (doc 77): a `.loop` back-edge saw `Heap.interrupt_requested`
    // after committing its iteration, so `rbx` already counts it and the
    // carried homes hold the next iteration's inputs. Flush them (a peeled
    // trace needs no skip: at least one back-edge has been taken), report no
    // guard identity (`exit_instr = -1`, reason stays `.normal`), and return
    // to `shared_exit` through no slot, so no arm can carry control past the
    // dispatcher. Re-zero `gc_headroom` from here (the main thread, no race)
    // so tier-0's next safepoint reaches the trampoline even when the
    // handler's own zero lost to an allocation's decrement.
    if (interrupt_used) {
        a.bind(interrupt_exit);
        // Every exit stub's head: re-establish the ABI registers (rdx is the
        // live `*NativeResult`; a trace may have given it to a body value).
        try emit.emitAbiRestore(a, xalloc);
        try emit.emitCarriedHomesFlush(a, t, kinds, xalloc);
        // After the flush: rax/rcx may hold carried homes before it. A qword
        // `mov [rax], imm32` zeroes the i64 headroom with rax alone.
        try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(&heap.?.gc_headroom))));
        try a.movMemImm32(.rax, 0, 0);
        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), -1);
        try emitLedgerAppend(a, trace_id, .interrupt);
        try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);
    }

    // SEED DECLINE exits (doc 22 §B.2): the entry seed prologue's callout declined
    // before the body ran — cloned from `prologue_fail` above (same pre-commit
    // shape: `completed = rbx` preserves a fused predecessor's cumulative progress,
    // no guard identity so `exit_instr = -1`, reason stamped BEFORE the ledger
    // append so `emitLedgerAppend`'s memory reads see it, terminal so always the
    // LAST ledger entry — never a chain source, no cap needed). Two distinct
    // reasons because the consumers differ: a hash decline reruns THIS entry on
    // tier-1a (slab already holds the VM-seeding-equivalent state, including the
    // 0-bits cell slot); a capacity decline moves to the next candidate (nothing
    // was written). Present iff the seed prologue is (same `plan.nonEmpty()` gate).
    if (seed_hash_exit) |hash_l| {
        if (seed_fallback_stub) |fb| {
            a.bind(fb.fallback_l);
            try emitSeedCallout(a, seed_ctx.?, t, seed_plan, fb.seed_ok, hash_l, seed_capacity_exit.?, seed_mismatch_exit.?);
        }
        a.bind(hash_l);
        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), -1);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @backingInt(trace_exec.ExitReason.seed_hash_decline));
        try emitLedgerAppend(a, trace_id, .seed_hash_decline);
        try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);

        a.bind(seed_capacity_exit.?);
        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), -1);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @backingInt(trace_exec.ExitReason.seed_capacity_decline));
        try emitLedgerAppend(a, trace_id, .seed_capacity_decline);
        try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);

        a.bind(seed_mismatch_exit.?);
        try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_instr"), -1);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "exit_reason"), @backingInt(trace_exec.ExitReason.seed_mismatch_decline));
        try emitLedgerAppend(a, trace_id, .seed_mismatch_decline);
        try emitReturn(a, frame, callee[0..callee_len], shared_exit, trace_id, null);
    }

    // B-3a: all silent epilogues live out of line in this same allocation. Each is
    // reached only through its exit's `emitSilentCheck` while that exit's metadata
    // cell is published (doc 55 §2d), so it is unreachable while the cell is zero.
    // Each kind's state materialization precedes its check; ordinary deopt
    // duplicates the shared carried-home flush here.
    if (shared_exit) |se| {
        for (silent_emissions, 0..) |maybe, ei| if (maybe) |em| {
            a.bind(em.epilogue);
            if (em.kind == .deopt) {
                // Doc 39: same zero-local-completion skip + steady-home flush as
                // the shared `deopt_exit` block above — this is its silent
                // duplicate and must stay semantically identical.
                var silent_skip: ?x64.Label = null;
                if (t.peeled and t.deopt_mode != .committed) {
                    const l = try a.label();
                    try a.movRegMem(.rax, .rdx, @offsetOf(NativeResult, "entry_rbx"));
                    try a.cmpRegReg(.rbx, .rax);
                    try a.jcc(.e, l);
                    silent_skip = l;
                }
                if (!peeledCommitted(t)) try emitCarriedHomesFlush(a, t, kinds, xalloc);
                if (silent_skip) |l| a.bind(l);
                try a.movMemReg(.rdx, @offsetOf(NativeResult, "completed"), .rbx);
            }
            try emitSilentEpilogue(a, em.kind, &metadata_cells[ei], se, trace_id);
        };
    }

    // LINKED_ENTRY (doc 17, 2.3b-0): a secondary entry point for an armed native
    // `.link`-terminal handoff. A parent whose slot is armed into THIS trace targets
    // this stub instead of `body_entry` so a numeric-for loop-done inside this body
    // materializes in linked mode (commit the final iteration + phi snapshot, then
    // hand to its continuation) exactly as `runLinkedLoopDone` sets up. It presets
    // `linked_loop_done = 1` — `movMemImm32` is REX.W `C7 /0` (`mov qword …, imm32`,
    // sign-extended), so it stores the FULL u64 = 1, matching the reader
    // (`cmpQwordMemImm8 … , 0; jne`, a full-width nonzero test) — then falls through to
    // `body_entry` (which snapshots `entry_rbx` and runs the hoisted guards). Emitted
    // only on the frameless production path; self-framed test pages never chain, so
    // their `linked_entry` stays `null`. INERT until 2.3b-1 arms a slot to it.
    var stubs = EntryStubs{};
    // §B.4 record: the prologue was emitted iff its decline labels exist. Both
    // secondary entries below `jmp body_entry`, so a seeded page seeds on EVERY
    // entry kind — this bit is entry-kind-independent by construction.
    stubs.seed_prologue = seed_hash_exit != null;
    stubs.linked_loop_done_ok = linked_loop_done_ok;
    stubs.prologue_fail = a.labelOffset(prologue_fail);
    if (shared_exit != null) {
        const linked_entry = try a.label();
        a.bind(linked_entry);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 1);
        try a.jmp(body_entry);
        stubs.linked_entry = a.labelOffset(linked_entry);

        // ORDINARY_ENTRY (doc 17, 2.3c-0): the dual of `linked_entry`. Presets
        // `linked_loop_done = 0` then falls into `body_entry`. A fused handoff inherits
        // the shared `NativeResult.linked_loop_done`, which `linked_entry` may have left
        // at 1; the inner→continuation slot (2.3c-2) targets THIS entry so the
        // continuation runs in ordinary mode regardless of the flag it inherited.
        // `movMemImm32` is REX.W (`C7 /0`, sign-extended) → full u64 = 0, matching the
        // full-width reader. INERT until 2.3c-2 arms a slot to it.
        const ordinary_entry = try a.label();
        a.bind(ordinary_entry);
        try a.movMemImm32(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 0);
        try a.jmp(body_entry);
        stubs.ordinary_entry = a.labelOffset(ordinary_entry);

        // Doc 89 §6.15 part 1b: the PROVEN twins of the two stubs above. An
        // arm targets one only when its parent exit's facts prove every
        // check on this page's skippable slots (`R`), so the twin presets
        // the same flag, stores `entry_rbx` (the first thing `body_entry`
        // does), and joins at `proven`, after those checks: the park, the
        // seed, the remaining checks and the heap structure checks all
        // still run. A glue page has no tables, so nothing could arm one.
        if (!t.isGlue()) {
            const linked_proven = try a.label();
            a.bind(linked_proven);
            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 1);
            try a.movMemReg(.rdx, @offsetOf(NativeResult, "entry_rbx"), .rbx);
            try a.jmp(proven);
            stubs.linked_proven_entry = a.labelOffset(linked_proven);

            const ordinary_proven = try a.label();
            a.bind(ordinary_proven);
            try a.movMemImm32(.rdx, @offsetOf(NativeResult, "linked_loop_done"), 0);
            try a.movMemReg(.rdx, @offsetOf(NativeResult, "entry_rbx"), .rbx);
            try a.jmp(proven);
            stubs.ordinary_proven_entry = a.labelOffset(ordinary_proven);
        }
    }
    return stubs;
}

/// Returns the compile-time slab capacity `count` when every active seed in
/// `seed_plan` can be emitted inline in x86-64 (eliminating the per-entry
/// `nativeSeedFn` C-ABI callout), or `null` to keep the direct C-ABI callout.
///
/// Safety invariants:
/// - Requires `ctx.inline_seed_ok` (true on real `Vm`s, false on hand-built
///   mock-`seed_fn` test contexts).
/// - Requires `!t.upvalue_disjoint_check`.
/// - Every active seed writes a distinct synthetic slot above every live frame
///   window (the anchor's; for a glue, the popped callee's, its slots counting
///   from the ancestor's base), and the capacity check precedes every write,
///   so jumping to the cold `seed_fn` fallback on any miss (e.g. rehashed
///   `_G`, deleted global, or drifted hash count) is mathematically
///   idempotent.
fn canInlineSeeds(t: *const Trace, seed_plan: SeedPlan, ctx: *const NativeSeedCtx) ?i32 {
    if (!ctx.inline_seed_ok) return null;
    if (t.upvalue_disjoint_check) return null;
    const callee_nreg = t.anchor.proto.num_registers;
    const nreg: usize = if (t.glue) |gm| gm.total_pop_shift + callee_nreg else t.entryWindow();
    var count: usize = if (t.glue) |*gm| gm.entrySlotBound(callee_nreg) else nreg;
    var seen_slots: [64]u16 = undefined;
    var seen_len: usize = 0;

    var m = seed_plan.bits;
    while (m != 0) : (m &= m - 1) {
        const i: usize = @ctz(m);
        if (i >= t.inputs.len) return null;
        const seed = t.inputs[i];
        if (seed.slot < nreg) return null;
        if (@as(usize, seed.slot) * 8 > std.math.maxInt(i32)) return null;
        for (seen_slots[0..seen_len]) |prev| {
            if (prev == seed.slot) return null;
        }
        seen_slots[seen_len] = seed.slot;
        seen_len += 1;
        count = @max(count, @as(usize, seed.slot) + 1);

        switch (seed.kind) {
            .upvalue => {
                const off = @as(usize, @intCast(layout.CLOSURE_CELLS_OFF)) + @as(usize, seed.source) * 8;
                if (off > std.math.maxInt(i32)) return null;
            },
            .globals, .string_metatable, .entry_closure => {},
            .global => {
                if (seed.source >= t.anchor.proto.constants.len) return null;
                if (!t.anchor.proto.constants[seed.source].isHeap()) return null;
                if (trace.HrefAux.decode(seed.hrefk_aux) == null) return null;
            },
            .callee_global => {
                if (seed.source >= t.consts.len) return null;
                if (!t.consts[seed.source].isHeap()) return null;
                if (trace.HrefAux.decode(seed.hrefk_aux) == null) return null;
            },
            .hash_cell => {
                if (seed.source >= t.consts.len) return null;
                if (!t.consts[seed.source].isHeap()) return null;
                if (trace.HrefAux.decode(seed.hrefk_aux) == null) return null;
                if (@as(usize, seed.table_reg) * 8 > std.math.maxInt(i32)) return null;
            },
            .lib_native => {
                if (@as(usize, seed.source) * 8 > std.math.maxInt(i32)) return null;
            },
            .callee_upvalue => {
                const off = @as(usize, @intCast(layout.CLOSURE_CELLS_OFF)) + @as(usize, seed.source) * 8;
                if (off > std.math.maxInt(i32)) return null;
                if (@as(usize, seed.callee_slot) * 8 > std.math.maxInt(i32)) return null;
            },
            .caller_upvalue => {
                // The glue's entry wall proved every popped frame's parent
                // is there, so an ancestor within `pop_count` is live.
                const gm = t.glue orelse return null;
                if (ctx.frame_abi == null or seed.caller_depth > gm.pop_count) return null;
                const off = @as(usize, @intCast(layout.CLOSURE_CELLS_OFF)) + @as(usize, seed.source) * 8;
                if (off > std.math.maxInt(i32)) return null;
            },
            .upvalue_cell, .upvalue_slot_alias => return null,
        }
    }
    if (count > std.math.maxInt(i32)) return null;
    return @intCast(count);
}

/// Doc 89 §6.19 E6: a framed trace's `entry_closure` seeds, copied from the
/// run's result (the parent's adapter or the wrapper put them there) into
/// their slots. Ahead of both seeding forms, neither of which touches them:
/// the callout has no result to read, and the seeds that resolve through a
/// callee's closure come later in the list. The capacity check covers every
/// active seed, so nothing is written when the entry will decline.
fn emitEntryClosures(a: *x64.Assembler, ctx: *const NativeSeedCtx, t: *const Trace, seed_plan: SeedPlan, cap_l: x64.Label) !void {
    if (t.entry_frames.isEmpty()) return;
    var count: usize = t.entryWindow();
    var m = seed_plan.bits;
    while (m != 0) : (m &= m - 1) count = @max(count, @as(usize, t.inputs[@ctz(m)].slot) + 1);
    try a.movRegImm64(.r8, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.movRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "base"));
    try a.addRegImm32(.rax, @intCast(count));
    try a.cmpRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "reg_capacity"));
    try a.jcc(.a, cap_l);
    for (t.inputs) |seed| {
        if (seed.kind != .entry_closure) continue;
        const slot: i32 = seed.slot;
        try a.movRegMem(.rax, .rdx, @as(i32, @offsetOf(NativeResult, "exit_closures")) + @as(i32, @intCast(seed.source)) * 8);
        try a.movByteMemImm(.rdi, slot, TAG_HEAP);
        try a.movMemReg(.rsi, slot * 8, .rax);
    }
}

/// Emit the C-ABI `NativeSeedCtx.seed_fn` callout (used both directly when
/// `canInlineSeeds` declines and as the out-of-line cold fallback when an
/// inline probe misses). Caller maintains `rsp ≡ 8 (mod 16)` and live
/// `(rdi, rsi, rdx, rbx)`.
fn emitSeedCallout(
    a: *x64.Assembler,
    ctx: *const NativeSeedCtx,
    t: *const Trace,
    seed_plan: SeedPlan,
    seed_ok: x64.Label,
    hash_l: x64.Label,
    cap_l: x64.Label,
    mismatch_l: x64.Label,
) !void {
    try a.push(.rdi);
    try a.push(.rsi);
    try a.push(.rdx);
    // SysV args: rdi = &ctx (per-VM, heap-stable), rsi = &t (committed traces
    // are heap-allocated + immutable), rdx = the plan bitmap BY VALUE.
    try a.movRegImm64(.rdi, @bitCast(@as(u64, @intFromPtr(ctx))));
    try a.movRegImm64(.rsi, @bitCast(@as(u64, @intFromPtr(t))));
    try a.movRegImm64(.rdx, @bitCast(seed_plan.bits));
    try a.movRegImm64(.rax, @bitCast(@as(u64, @intFromPtr(ctx.seed_fn))));
    try a.callReg(.rax);
    try emitCopyCalloutReturn(a, .rax, .rax, @TypeOf(ctx.seed_fn));
    try a.pop(.rdx);
    try a.pop(.rsi);
    try a.pop(.rdi);
    // Four-state result, fail closed: SEED_OK runs the body,
    // SEED_HASH_DECLINE takes hash_l, SEED_MISMATCH_DECLINE takes mismatch_l,
    // and EVERYTHING else takes cap_l.
    try a.cmpRegImm32(.rax, @intCast(NativeSeedCtx.SEED_OK));
    try a.jcc(.e, seed_ok);
    try a.cmpRegImm32(.rax, @intCast(NativeSeedCtx.SEED_HASH_DECLINE));
    try a.jcc(.e, hash_l);
    try a.cmpRegImm32(.rax, @intCast(NativeSeedCtx.SEED_MISMATCH_DECLINE));
    try a.jcc(.e, mismatch_l);
    try a.jmp(cap_l);
}

/// Seed `slot` from the `Upvalue` cell in `r10`, assuming the caller already
/// established the cell is closed or open strictly below `seed_base`.
/// Clobbers rax, r11.
fn emitSeedFromCellRaw(a: *x64.Assembler, slot: i32) !void {
    try a.movRegMem(.r11, .r10, layout.UPVALUE_TAG_PTR_OFF);
    try a.movzxRegMem8(.rax, .r11, 0);
    try a.movByteMemReg(.rdi, slot, .rax);
    try a.movRegMem(.r11, .r10, layout.UPVALUE_PAYLOAD_PTR_OFF);
    try a.movRegMem(.rax, .r11, 0);
    try a.movMemReg(.rsi, slot * 8, .rax);
}

/// Seed `slot` with the value of the `Upvalue` cell in r10, declining via
/// `mismatch_l` if the cell is open on the running stack at or above `seed_base`
/// (`rsi` = `&running.payloads[seed_base]`, where `seed_base = ctx.base - below`).
/// Clobbers rax, r11.
fn emitSeedFromCell(a: *x64.Assembler, slot: i32, below: i32, mismatch_l: x64.Label) !void {
    // Unsigned range test `(cell.payload - rsi) < (total_stack_slots + below - ctx.base) * 8`
    // detects open cells in `[seed_base .. total_stack_slots)` of the running stack.
    // Closed cells and foreign coroutine stacks occupy disjoint allocations outside it.
    try a.movRegMem(.rax, .r10, layout.UPVALUE_PAYLOAD_PTR_OFF);
    try a.subRegReg(.rax, .rsi);
    const total_plus_below: i64 = @as(i64, @intCast(regwindow.total_stack_slots)) + @as(i64, below);
    try a.movRegImm64(.r11, total_plus_below);
    try a.subRegMem(.r11, .r8, @offsetOf(NativeSeedCtx, "base"));
    try a.shlRegImm8(.r11, 3);
    try a.cmpRegReg(.rax, .r11);
    try a.jcc(.b, mismatch_l);

    try emitSeedFromCellRaw(a, slot);
}

/// Emit straight-line inline seeding for all active seeds in `seed_plan`.
/// Returns true iff any seed emitted a branch to `fallback_l`.
///
/// Register plan (all caller-saved scratches free at `body_entry`):
/// - `rdi`/`rsi`/`rdx`/`rbx`: untouched live entry registers.
/// - `r8`: `&ctx` (baked imm64).
/// - `r9`: `ctx.closure` (loaded once if any `.upvalue` seed is active).
/// - `rcx`: `ctx.globals` (loaded once if any `.globals`/`.global`/`.callee_global` seed is active).
/// - `rax`, `r10`: per-seed scratch.
/// - `r11`: scratch of the upvalue kinds; else the hash nodes `held` names.
///
/// Seeds of one table (or of one callee's upvalues) come in runs, since the
/// recorder adds them as the trace reads its fields. Each run validates its
/// base once: nothing here writes a table, a closure or a slot a later seed
/// takes its base from after that seed's own source was written.
fn emitInlineSeedPrologue(
    a: *x64.Assembler,
    ctx: *const NativeSeedCtx,
    t: *const Trace,
    seed_plan: SeedPlan,
    count: i32,
    cap_l: x64.Label,
    mismatch_l: x64.Label,
    fallback_l: x64.Label,
) !bool {
    try a.movRegImm64(.r8, @bitCast(@as(u64, @intFromPtr(ctx))));

    // 1. Capacity check before any slab write (`base + count > reg_capacity`).
    // A glue's slots count from the ancestor's base, which its entry wall
    // proved to sit `total_pop_shift` below the callee's (`ctx.base`).
    // `emitEntryClosures` already made it for a framed trace.
    const below: i32 = if (t.glue) |gm| gm.total_pop_shift else 0;
    if (t.entry_frames.isEmpty()) {
        try a.movRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "base"));
        try a.addRegImm32(.rax, count - below);
        try a.cmpRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "reg_capacity"));
        try a.jcc(.a, cap_l);
    }

    var need_closure = false;
    var need_globals = false;
    var need_upval_check = false;
    {
        var m = seed_plan.bits;
        while (m != 0) : (m &= m - 1) {
            switch (t.inputs[@ctz(m)].kind) {
                .upvalue => {
                    need_closure = true;
                    if (t.glue != null) need_upval_check = true;
                },
                .callee_upvalue, .caller_upvalue => need_upval_check = true,
                .globals, .global, .callee_global => need_globals = true,
                else => {},
            }
        }
    }

    var used_fallback = false;
    if (need_closure) {
        try a.movRegMem(.r9, .r8, @offsetOf(NativeSeedCtx, "closure"));
    }
    if (need_globals) {
        try a.movRegMem(.rcx, .r8, @offsetOf(NativeSeedCtx, "globals"));
        try a.cmpRegImm32(.rcx, 0);
        try a.jcc(.e, fallback_l);
        used_fallback = true;
    }

    const use_ceiling = need_upval_check and ctx.frame_abi != null;
    if (use_ceiling) {
        const abi = ctx.frame_abi.?;
        const slow_l = try a.label();
        const done_l = try a.label();
        try a.movRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "base"));
        if (below != 0) try a.subRegImm32(.rax, below);
        try a.movRegMem(.r10, .r8, @offsetOf(NativeSeedCtx, "vm"));
        // open_upvalue_ceiling <= seed_base guarantees no open upvalue on this
        // thread sits at or above seed_base, so raw cell reads suffice.
        try a.cmpRegMem(.rax, .r10, abi.vm_open_upvalue_ceiling_off);
        try a.jcc(.b, slow_l);
        if (try emitInlineSeedBody(a, ctx, t, seed_plan, below, mismatch_l, fallback_l, false)) {
            used_fallback = true;
        }
        try a.jmp(done_l);
        a.bind(slow_l);
        if (try emitInlineSeedBody(a, ctx, t, seed_plan, below, mismatch_l, fallback_l, true)) {
            used_fallback = true;
        }
        a.bind(done_l);
        return used_fallback;
    }
    if (try emitInlineSeedBody(a, ctx, t, seed_plan, below, mismatch_l, fallback_l, true)) {
        used_fallback = true;
    }
    return used_fallback;
}

fn emitInlineSeedBody(
    a: *x64.Assembler,
    ctx: *const NativeSeedCtx,
    t: *const Trace,
    seed_plan: SeedPlan,
    below: i32,
    mismatch_l: x64.Label,
    fallback_l: x64.Label,
    per_cell_upval: bool,
) !bool {
    var used_fallback = false;
    // The nodes in r11: whose they are, and the shape checked for them.
    const Nodes = struct { base: union(enum) { globals, slot: u16 }, mask: u32, count: u32 };
    var held: ?Nodes = null;
    // The slot whose closure and upvalue count (at least this many) the
    // previous `.callee_upvalue` seed proved.
    var proved_callee: ?struct { slot: u16, len: usize } = null;

    var active_bits = seed_plan.bits;
    while (active_bits != 0) : (active_bits &= active_bits - 1) {
        const seed = t.inputs[@ctz(active_bits)];
        const slot_i32: i32 = @intCast(seed.slot);
        const payload_off: i32 = slot_i32 * 8;
        switch (seed.kind) {
            .entry_closure => {}, // `emitEntryClosures`
            .upvalue => {
                const cell_off: i32 = layout.CLOSURE_CELLS_OFF + @as(i32, @intCast(seed.source)) * 8;
                try a.movRegMem(.r10, .r9, cell_off);
                // Non-glue closures execute strictly above every cell they own;
                // only glue runs below popped frames' upvalues (`ancestor.base`).
                if (t.glue != null and per_cell_upval) {
                    try emitSeedFromCell(a, slot_i32, below, mismatch_l);
                } else {
                    try emitSeedFromCellRaw(a, slot_i32);
                }
                held = null;
            },
            // The callee's own seed ran earlier in the array, or its slot is
            // the frame's. A slot that holds no such closure goes to the
            // callout, which seeds nil for the trace's `guard_func` to fail.
            .callee_upvalue => {
                const callee_i32: i32 = @intCast(seed.callee_slot);
                const proved_len: ?usize = if (proved_callee) |c| (if (c.slot == seed.callee_slot) c.len else null) else null;
                if (proved_len == null) {
                    try a.cmpByteMemImm(.rdi, callee_i32, TAG_HEAP);
                    try a.jcc(.ne, fallback_l);
                }
                try a.movRegMem(.r10, .rsi, callee_i32 * 8);
                if (proved_len == null) {
                    try a.cmpByteMemImm(.r10, HEADER_TYPE_OFF, FUNCTION_TYPE);
                    try a.jcc(.ne, fallback_l);
                }
                const source: usize = seed.source;
                if (proved_len == null or proved_len.? <= source) {
                    try a.movRegMem(.rax, .r10, layout.CLOSURE_UPVALUES_LEN_OFF);
                    try a.cmpRegImm32(.rax, @intCast(source));
                    try a.jcc(.be, fallback_l);
                    proved_callee = .{ .slot = seed.callee_slot, .len = source + 1 };
                }
                held = null;
                try a.movRegMem(.r10, .r10, layout.CLOSURE_CELLS_OFF + @as(i32, @intCast(seed.source)) * 8);
                if (per_cell_upval) {
                    try emitSeedFromCell(a, slot_i32, below, mismatch_l);
                } else {
                    try emitSeedFromCellRaw(a, slot_i32);
                }
                used_fallback = true;
            },
            .caller_upvalue => {
                // r10 = frames[depth - 1 - caller_depth].closure's cell.
                const abi = ctx.frame_abi.?;
                try a.movRegMem(.r10, .r8, @offsetOf(NativeSeedCtx, "vm"));
                try a.movRegMem32(.rax, .r10, abi.vm_depth_off);
                try a.movRegImm64(.r11, abi.frame_size);
                try a.imulRegReg(.rax, .r11);
                try a.addRegMem(.rax, .r10, abi.vm_frames_off);
                const back: i32 = (1 + @as(i32, seed.caller_depth)) * @as(i32, abi.frame_size);
                try a.movRegMem(.r10, .rax, abi.frame_closure_off - back);
                try a.movRegMem(.r10, .r10, layout.CLOSURE_CELLS_OFF + @as(i32, @intCast(seed.source)) * 8);
                if (per_cell_upval) {
                    try emitSeedFromCell(a, slot_i32, below, mismatch_l);
                } else {
                    try emitSeedFromCellRaw(a, slot_i32);
                }
                held = null;
            },
            .globals => {
                try a.movByteMemImm(.rdi, slot_i32, TAG_HEAP);
                try a.movMemReg(.rsi, payload_off, .rcx);
            },
            .global, .callee_global => {
                const key = if (seed.kind == .global)
                    t.anchor.proto.constants[seed.source]
                else
                    t.consts[seed.source];
                const dec = trace.HrefAux.decode(seed.hrefk_aux).?;
                const key_id: u32 = key.asHeap().id;
                const node_off: i32 = @as(i32, @intCast(dec.slot)) * layout.NODE_SIZE;
                const want: Nodes = .{ .base = .globals, .mask = dec.mask, .count = 0 };
                if (held == null or !std.meta.eql(held.?, want)) {
                    try a.cmpDwordMemImm(.rcx, layout.HASH_MASK_FROM_HEADER, dec.mask);
                    try a.jcc(.ne, fallback_l);
                    try a.movRegMem(.r11, .rcx, layout.HASH_NODES_FROM_HEADER);
                    held = want;
                }
                try a.cmpByteMemImm(.r11, node_off + layout.NODE_VALUE_OFF + VALUE_TAG_OFF, TAG_NIL);
                try a.jcc(.e, fallback_l);
                try a.cmpByteMemImm(.r11, node_off + layout.NODE_KEY_TAG_OFF, @backingInt(key.tag));
                try a.jcc(.ne, fallback_l);
                try a.cmpDwordMemImm(.r11, node_off + layout.NODE_KEY_ID_OFF, key_id);
                try a.jcc(.ne, fallback_l);
                try a.movzxRegMem8(.rax, .r11, node_off + layout.NODE_VALUE_OFF + VALUE_TAG_OFF);
                try a.movByteMemReg(.rdi, slot_i32, .rax);
                try a.movRegMem(.rax, .r11, node_off + layout.NODE_VALUE_OFF + VALUE_PAYLOAD_OFF);
                try a.movMemReg(.rsi, payload_off, .rax);
                used_fallback = true;
            },
            .hash_cell => {
                const key = t.consts[seed.source];
                const dec = trace.HrefAux.decode(seed.hrefk_aux).?;
                const key_id: u32 = key.asHeap().id;
                const node_off: i32 = @as(i32, @intCast(dec.slot)) * layout.NODE_SIZE;
                const treg_i32: i32 = @intCast(seed.table_reg);
                const want: Nodes = .{ .base = .{ .slot = seed.table_reg }, .mask = dec.mask, .count = seed.expected_count };
                if (held == null or !std.meta.eql(held.?, want)) {
                    try a.cmpByteMemImm(.rdi, treg_i32, TAG_HEAP);
                    try a.jcc(.ne, fallback_l);
                    try a.movRegMem(.r10, .rsi, treg_i32 * 8);
                    try a.cmpByteMemImm(.r10, HEADER_TYPE_OFF, TABLE_TYPE);
                    try a.jcc(.ne, fallback_l);
                    try a.cmpDwordMemImm(.r10, HASH_SIZE_FROM_HEADER, seed.expected_count);
                    try a.jcc(.ne, fallback_l);
                    try a.cmpDwordMemImm(.r10, layout.HASH_MASK_FROM_HEADER, dec.mask);
                    try a.jcc(.ne, fallback_l);
                    try a.movRegMem(.r11, .r10, layout.HASH_NODES_FROM_HEADER);
                    held = want;
                }
                try a.cmpByteMemImm(.r11, node_off + layout.NODE_VALUE_OFF + VALUE_TAG_OFF, TAG_NIL);
                try a.jcc(.e, fallback_l);
                try a.cmpByteMemImm(.r11, node_off + layout.NODE_KEY_TAG_OFF, @backingInt(key.tag));
                try a.jcc(.ne, fallback_l);
                try a.cmpDwordMemImm(.r11, node_off + layout.NODE_KEY_ID_OFF, key_id);
                try a.jcc(.ne, fallback_l);
                try a.movRegReg(.r10, .r11);
                try a.addRegImm32(.r10, node_off + layout.NODE_VALUE_OFF);
                try a.movByteMemImm(.rdi, slot_i32, TAG_INT);
                try a.movMemReg(.rsi, payload_off, .r10);
                used_fallback = true;
            },
            .lib_native => {
                try a.movRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "lib_natives_len"));
                try a.cmpRegImm32(.rax, @intCast(seed.source));
                try a.jcc(.be, fallback_l);
                try a.movRegMem(.r10, .r8, @offsetOf(NativeSeedCtx, "lib_natives_ptr"));
                try a.cmpRegImm32(.r10, 0);
                try a.jcc(.e, fallback_l);
                try a.movRegMem(.rax, .r10, @as(i32, @intCast(seed.source)) * 8);
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, fallback_l);
                try a.movByteMemImm(.rdi, slot_i32, TAG_HEAP);
                try a.movMemReg(.rsi, payload_off, .rax);
                used_fallback = true;
            },
            .string_metatable => {
                try a.movRegMem(.rax, .r8, @offsetOf(NativeSeedCtx, "string_metatable"));
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, fallback_l);
                try a.movByteMemImm(.rdi, slot_i32, TAG_HEAP);
                try a.movMemReg(.rsi, payload_off, .rax);
                used_fallback = true;
            },
            else => unreachable,
        }
    }
    return used_fallback;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
//
// The test suite lives in sibling `*_test.zig` files (split by theme). Zig only
// analyses a file that is reachable by import, so this block is what makes them
// run under `zig build test`.

test {
    _ = @import("nativegen_core_test.zig");
    _ = @import("nativegen_float_test.zig");
    _ = @import("nativegen_lowering_test.zig");
    _ = @import("nativegen_arrayread_test.zig");
    _ = @import("nativegen_arraywrite_test.zig");
    _ = @import("nativegen_carriedheap_test.zig");
    _ = @import("nativegen_hrefk_test.zig");
    _ = @import("nativegen_exitloc_test.zig");
    _ = @import("nativegen_bool_test.zig");
    _ = @import("nativegen_facts_test.zig");
    _ = @import("nativegen_factbuild_test.zig");
    _ = adapter;
}
