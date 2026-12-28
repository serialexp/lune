//! Bounded UTF-8 lazy DFA engine (forward leftmost-first + anchored reverse)
//! with literal prefix prefiltering (doc 96 §1.3 Phase 3).
//!
//! Host-free, wasm32-freestanding clean.
//! - Forward DFA preserves exact PikeVM leftmost-first priority order in each
//!   state's ordered NFA PC slice with quit-after-match truncation and
//!   1-byte-delayed look-ahead resolution (`$`, `\z`, `\b`, `\B`).
//! - Unanchored starts are injected ONLY at UTF-8 code-point boundaries (never
//!   at UTF-8 continuation bytes `0x80..=0xBF`).
//! - Anchored reverse DFA scans backward from `match_end` to `search_start`
//!   keeping the smallest (furthest-back) `match_start`, honoring true bytes
//!   outside `[search_start, match_end]`.
//! - Transient DFA state tables are capped at `max_cache_bytes` (default
//!   256 KiB per program, shared across forward + reverse). On first fill,
//!   tables flush in place without rescanning prior input; on second fill
//!   within the same search, the caller falls back cleanly to PikeVM.

const std = @import("std");
const types = @import("types.zig");
const compiler = @import("compiler.zig");
const utf8_nfa = @import("utf8_nfa.zig");
const pikevm = @import("pikevm.zig");
const onepass_mod = @import("onepass.zig");
const backtrack_mod = @import("backtrack.zig");

const CompiledProgram = compiler.CompiledProgram;
const ByteNfa = utf8_nfa.ByteNfa;
const ByteClasses = utf8_nfa.ByteClasses;
const AssertKind = types.AssertKind;
const Limits = types.Limits;
const PollHook = types.PollHook;
const SearchError = types.SearchError;
const Stats = types.Stats;

pub const default_max_cache_bytes: usize = 256 * 1024;

const SID_UNKNOWN: u32 = 0;
const SID_DEAD: u32 = 1;
const MATCH_BIT: u32 = 0x8000_0000;
const SID_MASK: u32 = 0x7FFF_FFFF;
const SID_DEAD_MATCH: u32 = SID_DEAD | MATCH_BIT;

const DfaError = SearchError || error{CacheFull};

/// Mutually exclusive look-behind classes for a single preceding byte (or
/// start-of-subject in forward / end-of-subject in reverse).
pub const LookBehind = enum(u2) {
    start = 0,
    nl = 1,
    word = 2,
    other = 3,

    pub inline fn fromForwardPos(subject: []const u8, pos: usize) LookBehind {
        if (pos == 0) return .start;
        const b = subject[pos - 1];
        if (b == '\n') return .nl;
        if (types.isAsciiWord(b)) return .word;
        return .other;
    }

    pub inline fn fromReversePos(subject: []const u8, pos: usize) LookBehind {
        if (pos == subject.len) return .start;
        const b = subject[pos];
        if (b == '\n') return .nl;
        if (types.isAsciiWord(b)) return .word;
        return .other;
    }

    pub inline fn fromClass(bc: *const ByteClasses, cls: u16) LookBehind {
        if (bc.isNl(cls)) return .nl;
        if (bc.isWord(cls)) return .word;
        return .other;
    }
};

const LookAhead = struct {
    is_end: bool,
    is_nl: bool,
    is_word: bool,
    is_utf8_cont: bool,

    inline fn fromClass(bc: *const ByteClasses, cls: u16) LookAhead {
        return .{
            .is_end = false,
            .is_nl = bc.isNl(cls),
            .is_word = bc.isWord(cls),
            .is_utf8_cont = bc.isUtf8Cont(cls),
        };
    }

    const eoi: LookAhead = .{
        .is_end = true,
        .is_nl = false,
        .is_word = false,
        .is_utf8_cont = false,
    };
};

inline fn evalAssertCtx(kind: AssertKind, lb: LookBehind, la: LookAhead) bool {
    return switch (kind) {
        .start_text => lb == .start,
        .end_text => la.is_end,
        .start_line => lb == .start or lb == .nl,
        .end_line => la.is_end or la.is_nl,
        .word_boundary => (lb == .word) != la.is_word,
        .not_word_boundary => (lb == .word) == la.is_word,
    };
}

const StateMeta = struct {
    /// Bit layout:
    /// - bits 0..1: LookBehind
    /// - bit 2: is_match (entering this state means a match ended 1 byte earlier)
    /// - bit 3: unanchored_open (forward only: inject fwd_start at non-cont bytes)
    flags: u8,
    /// Cached EOI transition outcome: 0 = unknown, 1 = no match, 2 = match.
    eoi_match: u8,
    pcs_offset: u32,
    pcs_len: u32,

    inline fn packFlags(lb: LookBehind, is_match: bool, unanchored_open: bool) u8 {
        return @as(u8, @intFromEnum(lb)) |
            (@as(u8, @intFromBool(is_match)) << 2) |
            (@as(u8, @intFromBool(unanchored_open)) << 3);
    }

    inline fn lookBehind(self: StateMeta) LookBehind {
        return @enumFromInt(@as(u2, @truncate(self.flags)));
    }

    inline fn isMatch(self: StateMeta) bool {
        return (self.flags & 0x04) != 0;
    }

    inline fn unanchoredOpen(self: StateMeta) bool {
        return (self.flags & 0x08) != 0;
    }
};

const KeyLookup = struct {
    flags: u8,
    pcs: []const u32,
};

const StateMapCtx = struct {
    states: *const std.ArrayList(StateMeta),
    state_pcs: *const std.ArrayList(u32),

    pub fn hash(self: StateMapCtx, state_idx: u32) u64 {
        const meta = self.states.items[state_idx];
        const pcs = self.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len];
        return hashKey(meta.flags, pcs);
    }

    pub fn eql(self: StateMapCtx, a_idx: u32, b_idx: u32) bool {
        const ma = self.states.items[a_idx];
        const mb = self.states.items[b_idx];
        if (ma.flags != mb.flags or ma.pcs_len != mb.pcs_len) return false;
        const pa = self.state_pcs.items[ma.pcs_offset .. ma.pcs_offset + ma.pcs_len];
        const pb = self.state_pcs.items[mb.pcs_offset .. mb.pcs_offset + mb.pcs_len];
        return std.mem.eql(u32, pa, pb);
    }
};

const StateLookupAdapter = struct {
    states: *const std.ArrayList(StateMeta),
    state_pcs: *const std.ArrayList(u32),

    pub fn hash(_: StateLookupAdapter, k: KeyLookup) u64 {
        return hashKey(k.flags, k.pcs);
    }

    pub fn eql(self: StateLookupAdapter, k: KeyLookup, state_idx: u32) bool {
        const m = self.states.items[state_idx];
        if (m.flags != k.flags or m.pcs_len != k.pcs.len) return false;
        const p = self.state_pcs.items[m.pcs_offset .. m.pcs_offset + m.pcs_len];
        return std.mem.eql(u32, p, k.pcs);
    }
};

fn hashKey(flags: u8, pcs: []const u32) u64 {
    var h = std.hash.Wyhash.init(flags);
    h.update(std.mem.sliceAsBytes(pcs));
    return h.final();
}

/// One direction's lazy DFA transition table and state intern pool.
const DfaTable = struct {
    stride: usize,
    /// Flat transition table: `trans[state_idx * stride + cls]`.
    /// Entries 0 (UNKNOWN) and 1 (DEAD) are reserved placeholder rows.
    trans: std.ArrayList(u32) = .empty,
    /// Parallel to state indices `0..num_states`.
    states: std.ArrayList(StateMeta) = .empty,
    /// Concatenated NFA PC arrays owned by `states`.
    state_pcs: std.ArrayList(u32) = .empty,
    /// Intern map from `(flags, pcs)` -> `state_idx` (`>= 2`).
    state_map: std.HashMapUnmanaged(u32, void, StateMapCtx, 80) = .empty,
    /// Cached start states indexed by `LookBehind` (`0 = uninitialized`).
    start_unanchored: [4]u32 = .{ 0, 0, 0, 0 },
    start_anchored: [4]u32 = .{ 0, 0, 0, 0 },

    fn init(gpa: std.mem.Allocator, stride: usize) error{OutOfMemory}!DfaTable {
        var t = DfaTable{ .stride = stride };
        try t.resetReserved(gpa);
        return t;
    }

    fn deinit(self: *DfaTable, gpa: std.mem.Allocator) void {
        self.trans.deinit(gpa);
        self.states.deinit(gpa);
        self.state_pcs.deinit(gpa);
        self.state_map.deinit(gpa);
    }

    fn clear(self: *DfaTable, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        self.trans.clearRetainingCapacity();
        self.states.clearRetainingCapacity();
        self.state_pcs.clearRetainingCapacity();
        self.state_map.clearRetainingCapacity();
        self.start_unanchored = .{ 0, 0, 0, 0 };
        self.start_anchored = .{ 0, 0, 0, 0 };
        try self.resetReserved(gpa);
    }

    /// Free backing memory of the transient tables (for cache-level 2 MiB eviction).
    fn releaseMemory(self: *DfaTable, gpa: std.mem.Allocator) void {
        self.trans.clearAndFree(gpa);
        self.states.clearAndFree(gpa);
        self.state_pcs.clearAndFree(gpa);
        self.state_map.clearAndFree(gpa);
        self.start_unanchored = .{ 0, 0, 0, 0 };
        self.start_anchored = .{ 0, 0, 0, 0 };
    }

    fn ensureReserved(self: *DfaTable, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        if (self.states.items.len == 0) {
            try self.resetReserved(gpa);
        }
    }

    fn resetReserved(self: *DfaTable, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        try self.trans.resize(gpa, 2 * self.stride);
        @memset(self.trans.items, SID_UNKNOWN);
        // Row 1 (DEAD) always transitions to DEAD.
        @memset(self.trans.items[self.stride .. 2 * self.stride], SID_DEAD);
        try self.states.resize(gpa, 2);
        self.states.items[0] = .{ .flags = 0, .eoi_match = 1, .pcs_offset = 0, .pcs_len = 0 };
        self.states.items[1] = .{ .flags = 0, .eoi_match = 1, .pcs_offset = 0, .pcs_len = 0 };
    }

    fn approxBytes(self: *const DfaTable) usize {
        return self.trans.items.len * @sizeOf(u32) +
            self.states.items.len * @sizeOf(StateMeta) +
            self.state_pcs.items.len * @sizeOf(u32) +
            @as(usize, self.state_map.capacity()) * (@sizeOf(u32) + 1);
    }

    fn allocBytes(self: *const DfaTable) usize {
        return self.trans.capacity * @sizeOf(u32) +
            self.states.capacity * @sizeOf(StateMeta) +
            self.state_pcs.capacity * @sizeOf(u32) +
            @as(usize, self.state_map.capacity()) * (@sizeOf(u32) + 1);
    }

    fn internState(
        self: *DfaTable,
        gpa: std.mem.Allocator,
        flags: u8,
        pcs: []const u32,
        total_bytes_other: usize,
        max_cache_bytes: usize,
    ) error{ OutOfMemory, CacheFull }!u32 {
        const is_match = (flags & 0x04) != 0;
        const unanchored_open = (flags & 0x08) != 0;
        if (pcs.len == 0 and !unanchored_open) {
            return if (is_match) SID_DEAD_MATCH else SID_DEAD;
        }

        const lookup = KeyLookup{ .flags = flags, .pcs = pcs };
        const adapter = StateLookupAdapter{ .states = &self.states, .state_pcs = &self.state_pcs };
        if (self.state_map.getEntryAdapted(lookup, adapter)) |entry| {
            const idx = entry.key_ptr.*;
            return if (is_match) (idx | MATCH_BIT) else idx;
        }

        // Enforce cache byte budget BEFORE allocating a new state row.
        const added = self.stride * @sizeOf(u32) + @sizeOf(StateMeta) + pcs.len * @sizeOf(u32) + 8;
        if (self.approxBytes() + total_bytes_other + added > max_cache_bytes) {
            return error.CacheFull;
        }
        // Keep room for MATCH_BIT (bit 31).
        if (self.states.items.len >= 0x7FFF_FFFE) {
            return error.CacheFull;
        }

        const idx: u32 = @intCast(self.states.items.len);
        const pcs_offset: u32 = @intCast(self.state_pcs.items.len);

        try self.state_pcs.appendSlice(gpa, pcs);
        try self.states.append(gpa, .{
            .flags = flags,
            .eoi_match = 0,
            .pcs_offset = pcs_offset,
            .pcs_len = @intCast(pcs.len),
        });
        const old_len = self.trans.items.len;
        try self.trans.resize(gpa, old_len + self.stride);
        @memset(self.trans.items[old_len .. old_len + self.stride], SID_UNKNOWN);

        const ctx = StateMapCtx{ .states = &self.states, .state_pcs = &self.state_pcs };
        try self.state_map.putContext(gpa, idx, {}, ctx);

        return if (is_match) (idx | MATCH_BIT) else idx;
    }
};

/// Transient lazy DFA + reusable scratch buffers attached lazily to a
/// `CompiledProgram`. Never serialized, excluded from `program_bytes` and GC
/// pacing.
pub const LazyDfa = struct {
    gpa: std.mem.Allocator,
    nfa: ByteNfa,
    fwd: DfaTable,
    rev: DfaTable,
    max_cache_bytes: usize,
    /// Number of cache flushes observed (for tests / instrumentation).
    flush_count: u64 = 0,
    /// Number of searches that fell back to PikeVM after second fill (for tests).
    fallback_count: u64 = 0,

    // Reusable determinizer scratch (zero per-transition heap allocations).
    visited: []u32,
    gen: u32 = 0,
    dfs_stack: std.ArrayList(u32) = .empty,
    closed_pcs: std.ArrayList(u32) = .empty,
    next_pcs: std.ArrayList(u32) = .empty,
    saved_pcs: std.ArrayList(u32) = .empty,

    // Lazily compiled one-pass DFA for anchored capture resolution (null if
    // not one-pass, 0 explicit groups, or exceeds budget).
    onepass: ?onepass_mod.Dfa = null,
    onepass_tried: bool = false,
    onepass_cache: onepass_mod.Cache = .{},

    // Reusable BoundedBacktracker cache (zero per-call heap allocations).
    backtrack_cache: backtrack_mod.Cache = .{},

    // Reusable PikeVM scratch so DFA->PikeVM capture narrowing does 0 heap allocs!
    pike_scratch: pikevm.Scratch = .{},

    pub fn create(
        gpa: std.mem.Allocator,
        prog: *const CompiledProgram,
        max_cache_bytes: usize,
    ) utf8_nfa.BuildError!*LazyDfa {
        var nfa = try utf8_nfa.build(gpa, prog);
        errdefer nfa.deinit(gpa);

        const stride: usize = nfa.byte_classes.num_classes;
        var fwd = try DfaTable.init(gpa, stride);
        errdefer fwd.deinit(gpa);
        var rev = try DfaTable.init(gpa, stride);
        errdefer rev.deinit(gpa);

        const visited = try gpa.alloc(u32, nfa.fwd.len);
        errdefer gpa.free(visited);
        @memset(visited, 0);

        const self = try gpa.create(LazyDfa);
        self.* = .{
            .gpa = gpa,
            .nfa = nfa,
            .fwd = fwd,
            .rev = rev,
            .max_cache_bytes = max_cache_bytes,
            .visited = visited,
        };
        return self;
    }

    pub fn destroy(self: *LazyDfa) void {
        const gpa = self.gpa;
        self.pike_scratch.deinit(gpa);
        self.backtrack_cache.deinit(gpa);
        if (self.onepass) |*op| op.deinit(gpa);
        self.saved_pcs.deinit(gpa);
        self.next_pcs.deinit(gpa);
        self.closed_pcs.deinit(gpa);
        self.dfs_stack.deinit(gpa);
        gpa.free(self.visited);
        self.rev.deinit(gpa);
        self.fwd.deinit(gpa);
        self.nfa.deinit(gpa);
        gpa.destroy(self);
    }

    /// Total transient bytes currently held by this DFA and its capture engines
    /// (used by `RegexCache` to enforce its 2 MiB cross-program transient cap).
    pub fn transientBytes(self: *const LazyDfa) usize {
        const op_bytes: usize = if (self.onepass) |*op| op.memoryUsage() else 0;
        return self.nfa.mem_bytes + self.fwd.allocBytes() + self.rev.allocBytes() +
            op_bytes + self.backtrack_cache.memoryUsage() +
            self.visited.len * @sizeOf(u32);
    }

    /// Drop transient DFA/capture tables (keeping `nfa` and reusable scratch) to
    /// reclaim memory when `RegexCache` exceeds its transient cap.
    pub fn clearTransientTables(self: *LazyDfa) void {
        self.fwd.releaseMemory(self.gpa);
        self.rev.releaseMemory(self.gpa);
        self.backtrack_cache.releaseMemory(self.gpa);
        if (self.onepass) |*op| {
            op.deinit(self.gpa);
            self.onepass = null;
        }
        self.onepass_tried = false;
    }

    /// Lazily build and return the one-pass DFA if eligible (matches
    /// `OnePassEngine::new` in `regex-automata/src/meta/wrappers.rs`: only built
    /// when the pattern has at least one explicit capturing group).
    pub fn ensureOnePass(self: *LazyDfa, prog: *const CompiledProgram) error{OutOfMemory}!?*const onepass_mod.Dfa {
        if (self.onepass) |*op| return op;
        if (self.onepass_tried) return null;
        self.onepass_tried = true;
        if (prog.group_count == 0) return null;
        const limit = @min(self.max_cache_bytes, onepass_mod.default_size_limit);
        const built = onepass_mod.Dfa.build(self.gpa, &self.nfa, prog.group_count, limit) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotOnePass, error.TooManyStates, error.ExceededSizeLimit => return null,
        };
        self.onepass = built;
        return &self.onepass.?;
    }

    pub fn backtrackCapacityBytes(self: *const LazyDfa) usize {
        return @min(self.max_cache_bytes, backtrack_mod.default_visited_capacity);
    }

    pub fn maxBacktrackLen(self: *const LazyDfa) usize {
        return backtrack_mod.maxHaystackLen(self.nfa.fwd.len, self.backtrackCapacityBytes());
    }

    fn nextGen(self: *LazyDfa) u32 {
        if (self.gen == std.math.maxInt(u32)) {
            @memset(self.visited, 0);
            self.gen = 1;
        } else {
            self.gen += 1;
        }
        return self.gen;
    }

    // ------------------------------------------------------------------------
    // Forward leftmost-first epsilon closure & transition
    // ------------------------------------------------------------------------

    fn fwdClose(
        self: *LazyDfa,
        pcs: []const u32,
        inject_start: bool,
        lb: LookBehind,
        la: LookAhead,
    ) error{OutOfMemory}!bool {
        self.closed_pcs.clearRetainingCapacity();
        const g = self.nextGen();
        const fwd_insts = self.nfa.fwd;

        var matched = false;
        for (pcs) |start_pc| {
            if (try self.fwdDfsOne(fwd_insts, start_pc, g, lb, la)) {
                matched = true;
                break;
            }
        }
        if (!matched and inject_start and !la.is_utf8_cont) {
            if (try self.fwdDfsOne(fwd_insts, self.nfa.fwd_start, g, lb, la)) {
                matched = true;
            }
        }
        return matched;
    }

    fn fwdDfsOne(
        self: *LazyDfa,
        fwd_insts: []const utf8_nfa.FwdInst,
        root_pc: u32,
        g: u32,
        lb: LookBehind,
        la: LookAhead,
    ) error{OutOfMemory}!bool {
        self.dfs_stack.clearRetainingCapacity();
        try self.dfs_stack.append(self.gpa, root_pc);
        while (self.dfs_stack.items.len > 0) {
            const pc = self.dfs_stack.pop().?;
            if (self.visited[pc] == g) continue;
            self.visited[pc] = g;
            switch (fwd_insts[pc]) {
                .match => return true,
                .jmp => |t| try self.dfs_stack.append(self.gpa, t),
                .save => |sv| try self.dfs_stack.append(self.gpa, sv.next),
                .split => |sp| {
                    try self.dfs_stack.append(self.gpa, sp.second);
                    try self.dfs_stack.append(self.gpa, sp.first);
                },
                .assert => |a| {
                    if (evalAssertCtx(a.kind, lb, la)) {
                        try self.dfs_stack.append(self.gpa, a.next);
                    }
                },
                .byte_range => {
                    try self.closed_pcs.append(self.gpa, pc);
                },
            }
        }
        return false;
    }

    fn fwdStartState(
        self: *LazyDfa,
        lb: LookBehind,
        anchored: bool,
    ) error{ OutOfMemory, CacheFull }!u32 {
        try self.fwd.ensureReserved(self.gpa);
        const slot = @intFromEnum(lb);
        if (anchored) {
            const cached = self.fwd.start_anchored[slot];
            if (cached != 0) return cached;
            const flags = StateMeta.packFlags(lb, false, false);
            const pcs = [_]u32{self.nfa.fwd_start};
            const sid = try self.fwd.internState(
                self.gpa,
                flags,
                &pcs,
                self.rev.approxBytes(),
                self.max_cache_bytes,
            );
            self.fwd.start_anchored[slot] = sid;
            return sid;
        } else {
            const cached = self.fwd.start_unanchored[slot];
            if (cached != 0) return cached;
            const flags = StateMeta.packFlags(lb, false, true);
            const sid = try self.fwd.internState(
                self.gpa,
                flags,
                &.{},
                self.rev.approxBytes(),
                self.max_cache_bytes,
            );
            self.fwd.start_unanchored[slot] = sid;
            return sid;
        }
    }

    fn fwdComputeTransition(
        self: *LazyDfa,
        state_idx: u32,
        cls: u16,
    ) error{ OutOfMemory, CacheFull }!u32 {
        const meta = self.fwd.states.items[state_idx];
        const lb = meta.lookBehind();
        const unanchored_open = meta.unanchoredOpen();
        const la = LookAhead.fromClass(&self.nfa.byte_classes, cls);
        const pcs = self.fwd.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len];

        const matched_here = try self.fwdClose(pcs, unanchored_open, lb, la);

        // Advance surviving byte_range instructions on representative byte of `cls`.
        const rep = self.nfa.byte_classes.rep_byte[cls];
        self.next_pcs.clearRetainingCapacity();
        const g_adv = self.nextGen();
        const fwd_insts = self.nfa.fwd;
        for (self.closed_pcs.items) |pc| {
            const br = fwd_insts[pc].byte_range;
            if (rep >= br.lo and rep <= br.hi) {
                if (self.visited[br.next] != g_adv) {
                    self.visited[br.next] = g_adv;
                    try self.next_pcs.append(self.gpa, br.next);
                }
            }
        }

        const next_lb = LookBehind.fromClass(&self.nfa.byte_classes, cls);
        const next_unanchored = unanchored_open and !matched_here;
        const next_flags = StateMeta.packFlags(next_lb, matched_here, next_unanchored);

        const next_sid = try self.fwd.internState(
            self.gpa,
            next_flags,
            self.next_pcs.items,
            self.rev.approxBytes(),
            self.max_cache_bytes,
        );
        self.fwd.trans.items[@as(usize, state_idx) * self.fwd.stride + cls] = next_sid;
        return next_sid;
    }

    fn fwdEvalEoi(self: *LazyDfa, state_idx: u32) error{OutOfMemory}!bool {
        const meta = &self.fwd.states.items[state_idx];
        if (meta.eoi_match != 0) return meta.eoi_match == 2;
        const pcs = self.fwd.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len];
        const hit = try self.fwdClose(pcs, meta.unanchoredOpen(), meta.lookBehind(), LookAhead.eoi);
        meta.eoi_match = if (hit) 2 else 1;
        return hit;
    }

    // ------------------------------------------------------------------------
    // Reverse anchored epsilon closure & transition (All / longest match)
    // ------------------------------------------------------------------------

    fn revClose(
        self: *LazyDfa,
        pcs: []const u32,
        lb: LookBehind,
        la: LookAhead,
    ) error{OutOfMemory}!bool {
        self.closed_pcs.clearRetainingCapacity();
        const g = self.nextGen();
        const rev_offsets = self.nfa.rev_offsets;
        const rev_edges = self.nfa.rev_edges;
        const rev_match = self.nfa.fwd_start;

        var matched = false;
        self.dfs_stack.clearRetainingCapacity();
        for (pcs) |pc| {
            if (self.visited[pc] != g) {
                self.visited[pc] = g;
                try self.dfs_stack.append(self.gpa, pc);
            }
        }
        while (self.dfs_stack.items.len > 0) {
            const pc = self.dfs_stack.pop().?;
            if (pc == rev_match) {
                // Reverse DFA wants the smallest (furthest-back) match_start,
                // so record match and keep exploring for longer reverse paths.
                matched = true;
            }
            const edges = rev_edges[rev_offsets[pc]..rev_offsets[pc + 1]];
            var has_byte_edge = false;
            for (edges) |e| {
                switch (e) {
                    .epsilon => |t| {
                        if (self.visited[t] != g) {
                            self.visited[t] = g;
                            try self.dfs_stack.append(self.gpa, t);
                        }
                    },
                    .assert => |a| {
                        if (evalAssertCtx(a.kind, lb, la)) {
                            if (self.visited[a.next] != g) {
                                self.visited[a.next] = g;
                                try self.dfs_stack.append(self.gpa, a.next);
                            }
                        }
                    },
                    .byte_range => {
                        has_byte_edge = true;
                    },
                }
            }
            if (has_byte_edge) {
                try self.closed_pcs.append(self.gpa, pc);
            }
        }
        return matched;
    }

    fn revStartState(self: *LazyDfa, lb: LookBehind) error{ OutOfMemory, CacheFull }!u32 {
        try self.rev.ensureReserved(self.gpa);
        const slot = @intFromEnum(lb);
        const cached = self.rev.start_anchored[slot];
        if (cached != 0) return cached;
        const flags = StateMeta.packFlags(lb, false, false);
        const pcs = [_]u32{self.nfa.fwd_match};
        const sid = try self.rev.internState(
            self.gpa,
            flags,
            &pcs,
            self.fwd.approxBytes(),
            self.max_cache_bytes,
        );
        self.rev.start_anchored[slot] = sid;
        return sid;
    }

    fn revComputeTransition(
        self: *LazyDfa,
        state_idx: u32,
        cls: u16,
    ) error{ OutOfMemory, CacheFull }!u32 {
        const meta = self.rev.states.items[state_idx];
        const lb = meta.lookBehind();
        const la = LookAhead.fromClass(&self.nfa.byte_classes, cls);
        const pcs = self.rev.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len];

        const matched_here = try self.revClose(pcs, lb, la);

        const rep = self.nfa.byte_classes.rep_byte[cls];
        self.next_pcs.clearRetainingCapacity();
        const g_adv = self.nextGen();
        const rev_offsets = self.nfa.rev_offsets;
        const rev_edges = self.nfa.rev_edges;
        for (self.closed_pcs.items) |pc| {
            const edges = rev_edges[rev_offsets[pc]..rev_offsets[pc + 1]];
            for (edges) |e| {
                switch (e) {
                    .byte_range => |br| {
                        if (rep >= br.lo and rep <= br.hi) {
                            if (self.visited[br.next] != g_adv) {
                                self.visited[br.next] = g_adv;
                                try self.next_pcs.append(self.gpa, br.next);
                            }
                        }
                    },
                    else => {},
                }
            }
        }
        // Canonicalize reverse state sets by sorting PCs ascending.
        if (self.next_pcs.items.len > 1) {
            std.mem.sort(u32, self.next_pcs.items, {}, std.sort.asc(u32));
        }

        const next_lb = LookBehind.fromClass(&self.nfa.byte_classes, cls);
        const next_flags = StateMeta.packFlags(next_lb, matched_here, false);
        const next_sid = try self.rev.internState(
            self.gpa,
            next_flags,
            self.next_pcs.items,
            self.fwd.approxBytes(),
            self.max_cache_bytes,
        );
        self.rev.trans.items[@as(usize, state_idx) * self.rev.stride + cls] = next_sid;
        return next_sid;
    }

    fn revEvalEoi(self: *LazyDfa, state_idx: u32) error{OutOfMemory}!bool {
        const meta = &self.rev.states.items[state_idx];
        if (meta.eoi_match != 0) return meta.eoi_match == 2;
        const pcs = self.rev.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len];
        const hit = try self.revClose(pcs, meta.lookBehind(), LookAhead.eoi);
        meta.eoi_match = if (hit) 2 else 1;
        return hit;
    }

    /// Flush both forward and reverse state tables in place, re-interning the
    /// live state `(saved_flags, saved_pcs)` into `target_table` so the active
    /// scan resumes right at `pos` with zero rescanning.
    fn flushAndReintern(
        self: *LazyDfa,
        target_is_fwd: bool,
        live_state_idx: u32,
    ) error{ OutOfMemory, CacheFull }!u32 {
        const table = if (target_is_fwd) &self.fwd else &self.rev;
        const meta = table.states.items[live_state_idx];
        const saved_flags = meta.flags;
        self.saved_pcs.clearRetainingCapacity();
        try self.saved_pcs.appendSlice(
            self.gpa,
            table.state_pcs.items[meta.pcs_offset .. meta.pcs_offset + meta.pcs_len],
        );

        try self.fwd.clear(self.gpa);
        try self.rev.clear(self.gpa);
        self.flush_count += 1;

        const other_bytes = if (target_is_fwd) self.rev.approxBytes() else self.fwd.approxBytes();
        const sid = try table.internState(
            self.gpa,
            saved_flags,
            self.saved_pcs.items,
            other_bytes,
            self.max_cache_bytes,
        );
        return sid & SID_MASK;
    }

    // ------------------------------------------------------------------------
    // Public search entry points
    // ------------------------------------------------------------------------

    /// Forward leftmost-first search returning `match_end`, or `null` if no
    /// match exists starting at or after `start_byte`.
    /// When `stop_at_first_match` is true (`isMatch`), returns immediately on
    /// the first match encountered.
    pub fn findForwardEnd(
        self: *LazyDfa,
        prog: *const CompiledProgram,
        subject: []const u8,
        start_byte: usize,
        end_byte: usize,
        anchored_req: bool,
        stop_at_first_match: bool,
        poll: ?PollHook,
        stats: ?*Stats,
        flushed: *bool,
    ) DfaError!?usize {
        if (prog.anchored_start and start_byte > 0) return null;
        const anchored = anchored_req or (prog.anchored_start and start_byte == 0);

        if (anchored and prog.literal_prefix.len > 0) {
            if (!std.mem.startsWith(u8, subject[start_byte..end_byte], prog.literal_prefix)) {
                return null;
            }
        }

        var pos = start_byte;
        const prefix = prog.literal_prefix;
        if (!anchored and prefix.len > 0) {
            if (std.mem.indexOfPos(u8, subject[0..end_byte], pos, prefix)) |found| {
                pos = found;
            } else {
                return null;
            }
        }

        const lb0 = LookBehind.fromForwardPos(subject, pos);
        var state_idx = (self.fwdStartState(lb0, anchored) catch |e| switch (e) {
            error.CacheFull => blk: {
                if (flushed.*) return error.CacheFull;
                try self.fwd.clear(self.gpa);
                try self.rev.clear(self.gpa);
                self.flush_count += 1;
                flushed.* = true;
                break :blk try self.fwdStartState(lb0, anchored);
            },
            else => |other| return other,
        }) & SID_MASK;
        if (state_idx == SID_DEAD) return null;

        const class_of = &self.nfa.byte_classes.class_of;
        const stride = self.fwd.stride;
        var last_match: ?usize = null;
        var poll_rem: u32 = Limits.poll_interval;
        var scanned_bytes: u64 = 0;
        defer if (stats) |st| {
            st.dfa_bytes += scanned_bytes;
        };

        while (pos < end_byte) {
            // Unanchored literal-prefix prefilter jump whenever we return to an
            // empty unanchored start state with no match yet.
            if (!anchored and last_match == null and prefix.len > 0) {
                const m = self.fwd.states.items[state_idx];
                if (m.pcs_len == 0 and m.unanchoredOpen()) {
                    if (std.mem.indexOfPos(u8, subject[0..end_byte], pos, prefix)) |found| {
                        if (found > pos) {
                            pos = found;
                            const lb_new = LookBehind.fromForwardPos(subject, pos);
                            state_idx = (self.fwdStartState(lb_new, false) catch |e| switch (e) {
                                error.CacheFull => blk: {
                                    if (flushed.*) return error.CacheFull;
                                    try self.fwd.clear(self.gpa);
                                    try self.rev.clear(self.gpa);
                                    self.flush_count += 1;
                                    flushed.* = true;
                                    break :blk try self.fwdStartState(lb_new, false);
                                },
                                else => |other| return other,
                            }) & SID_MASK;
                        }
                    } else {
                        return null;
                    }
                }
            }

            // Tight inner hot loop: up to `poll_rem` bytes with 1 table lookup per byte!
            const chunk_end = @min(end_byte, pos + poll_rem);
            const trans = self.fwd.trans.items;
            var row_off = @as(usize, state_idx) * stride;
            const start_chunk_pos = pos;
            var special_sid: u32 = SID_UNKNOWN;
            var hit_special = false;

            while (pos < chunk_end) {
                const c = class_of[subject[pos]];
                const nsid = trans[row_off + c];
                if (nsid >= 2 and (nsid & MATCH_BIT) == 0) {
                    state_idx = nsid;
                    row_off = @as(usize, state_idx) * stride;
                    pos += 1;
                    // If we returned to an unanchored start state and have a prefix,
                    // yield back to outer loop to invoke indexOfPos prefilter.
                    if (!anchored and last_match == null and prefix.len > 0) {
                        const m = self.fwd.states.items[state_idx];
                        if (m.pcs_len == 0 and m.unanchoredOpen()) break;
                    }
                    continue;
                }
                special_sid = nsid;
                hit_special = true;
                break;
            }

            const delta: u32 = @intCast(pos - start_chunk_pos);
            scanned_bytes += delta;
            poll_rem -= delta;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }

            if (!hit_special) continue;

            // Slow path: UNKNOWN (compute lazily), MATCH_BIT, or DEAD.
            var nsid = special_sid;
            if (nsid == SID_UNKNOWN) {
                const c = class_of[subject[pos]];
                nsid = self.fwdComputeTransition(state_idx, c) catch |e| switch (e) {
                    error.CacheFull => blk: {
                        if (flushed.*) return error.CacheFull;
                        state_idx = try self.flushAndReintern(true, state_idx);
                        flushed.* = true;
                        break :blk try self.fwdComputeTransition(state_idx, c);
                    },
                    else => |other| return other,
                };
            }

            if ((nsid & MATCH_BIT) != 0) {
                // 1-byte delayed match ended at `pos` (before consuming `subject[pos]`).
                last_match = pos;
                if (stop_at_first_match) return pos;
            }
            const next_idx = nsid & SID_MASK;
            if (next_idx == SID_DEAD) {
                return last_match;
            }
            state_idx = next_idx;
            pos += 1;
            scanned_bytes += 1;
            poll_rem -= 1;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }
        }

        // End of search window `pos == end_byte`: evaluate EOI or true next byte.
        if (end_byte == subject.len) {
            if (try self.fwdEvalEoi(state_idx)) {
                last_match = end_byte;
            }
        } else {
            const c = class_of[subject[end_byte]];
            var nsid = self.fwd.trans.items[@as(usize, state_idx) * stride + c];
            if (nsid == SID_UNKNOWN) {
                nsid = self.fwdComputeTransition(state_idx, c) catch |e| switch (e) {
                    error.CacheFull => blk: {
                        if (flushed.*) return error.CacheFull;
                        state_idx = try self.flushAndReintern(true, state_idx);
                        flushed.* = true;
                        break :blk try self.fwdComputeTransition(state_idx, c);
                    },
                    else => |other| return other,
                };
            }
            if ((nsid & MATCH_BIT) != 0) {
                last_match = end_byte;
            }
        }
        return last_match;
    }

    /// Anchored reverse search starting at `match_end` and scanning backward
    /// down to `search_start`, returning the smallest (furthest-back)
    /// `match_start >= search_start`.
    pub fn findReverseStart(
        self: *LazyDfa,
        subject: []const u8,
        search_start: usize,
        match_end: usize,
        poll: ?PollHook,
        stats: ?*Stats,
        flushed: *bool,
    ) DfaError!usize {
        const lb0 = LookBehind.fromReversePos(subject, match_end);
        var state_idx = (self.revStartState(lb0) catch |e| switch (e) {
            error.CacheFull => blk: {
                if (flushed.*) return error.CacheFull;
                try self.fwd.clear(self.gpa);
                try self.rev.clear(self.gpa);
                self.flush_count += 1;
                flushed.* = true;
                break :blk try self.revStartState(lb0);
            },
            else => |other| return other,
        }) & SID_MASK;

        const class_of = &self.nfa.byte_classes.class_of;
        const stride = self.rev.stride;
        var pos = match_end;
        var best_start: ?usize = null;
        var poll_rem: u32 = Limits.poll_interval;
        var scanned_bytes: u64 = 0;
        defer if (stats) |st| {
            st.dfa_bytes += scanned_bytes;
        };

        while (pos > search_start) {
            const avail = pos - search_start;
            const step_limit = @min(avail, poll_rem);
            const chunk_target = pos - step_limit;
            const trans = self.rev.trans.items;
            var row_off = @as(usize, state_idx) * stride;
            const start_chunk_pos = pos;
            var special_sid: u32 = SID_UNKNOWN;
            var hit_special = false;

            while (pos > chunk_target) {
                const b = subject[pos - 1];
                const c = class_of[b];
                const nsid = trans[row_off + c];
                if (nsid >= 2 and (nsid & MATCH_BIT) == 0) {
                    state_idx = nsid;
                    row_off = @as(usize, state_idx) * stride;
                    pos -= 1;
                    continue;
                }
                special_sid = nsid;
                hit_special = true;
                break;
            }

            const delta: u32 = @intCast(start_chunk_pos - pos);
            scanned_bytes += delta;
            poll_rem -= delta;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }

            if (!hit_special) continue;

            var nsid = special_sid;
            if (nsid == SID_UNKNOWN) {
                const c = class_of[subject[pos - 1]];
                nsid = self.revComputeTransition(state_idx, c) catch |e| switch (e) {
                    error.CacheFull => blk: {
                        if (flushed.*) return error.CacheFull;
                        state_idx = try self.flushAndReintern(false, state_idx);
                        flushed.* = true;
                        break :blk try self.revComputeTransition(state_idx, c);
                    },
                    else => |other| return other,
                };
            }

            if ((nsid & MATCH_BIT) != 0) {
                // Delayed match ended at forward offset `pos` (before consuming `subject[pos - 1]`).
                best_start = pos;
            }
            const next_idx = nsid & SID_MASK;
            if (next_idx == SID_DEAD) {
                if (std.debug.runtime_safety) std.debug.assert(best_start != null);
                return best_start.?;
            }
            state_idx = next_idx;
            pos -= 1;
            scanned_bytes += 1;
            poll_rem -= 1;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }
        }

        // Reached `pos == search_start`: evaluate EOI (if 0) or true byte `subject[search_start - 1]`.
        if (search_start == 0) {
            if (try self.revEvalEoi(state_idx)) {
                best_start = 0;
            }
        } else {
            const c = class_of[subject[search_start - 1]];
            var nsid = self.rev.trans.items[@as(usize, state_idx) * stride + c];
            if (nsid == SID_UNKNOWN) {
                nsid = self.revComputeTransition(state_idx, c) catch |e| switch (e) {
                    error.CacheFull => blk: {
                        if (flushed.*) return error.CacheFull;
                        state_idx = try self.flushAndReintern(false, state_idx);
                        flushed.* = true;
                        break :blk try self.revComputeTransition(state_idx, c);
                    },
                    else => |other| return other,
                };
            }
            if ((nsid & MATCH_BIT) != 0) {
                best_start = search_start;
            }
        }
        if (std.debug.runtime_safety) std.debug.assert(best_start != null);
        return best_start.?;
    }

    /// Full two-pass DFA search: returns `{match_start, match_end}` or `null`.
    /// Returns `error.CacheFull` if the cache filled twice in one search.
    pub fn findSpan(
        self: *LazyDfa,
        prog: *const CompiledProgram,
        subject: []const u8,
        start_byte: usize,
        end_byte: usize,
        anchored: bool,
        poll: ?PollHook,
        stats: ?*Stats,
    ) DfaError!?types.Span {
        var flushed = false;
        const match_end = (try self.findForwardEnd(
            prog,
            subject,
            start_byte,
            end_byte,
            anchored,
            false,
            poll,
            stats,
            &flushed,
        )) orelse return null;

        if (anchored or (prog.anchored_start and start_byte == 0)) {
            return .{ .start = start_byte, .end = match_end };
        }
        const match_start = try self.findReverseStart(
            subject,
            start_byte,
            match_end,
            poll,
            stats,
            &flushed,
        );
        return .{ .start = match_start, .end = match_end };
    }

    /// Forward-only existence test (`isMatch`), returning `error.CacheFull` on
    /// second cache fill.
    pub fn isMatchDfa(
        self: *LazyDfa,
        prog: *const CompiledProgram,
        subject: []const u8,
        start_byte: usize,
        end_byte: usize,
        poll: ?PollHook,
        stats: ?*Stats,
    ) DfaError!bool {
        var flushed = false;
        const hit = try self.findForwardEnd(
            prog,
            subject,
            start_byte,
            end_byte,
            false,
            true,
            poll,
            stats,
            &flushed,
        );
        return hit != null;
    }
};
