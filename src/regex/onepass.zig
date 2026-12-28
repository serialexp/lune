//! One-pass DFA for anchored capture-group resolution.
//!
//! Ported closely from `rust-lang/regex`:
//!   `regex-automata/src/dfa/onepass.rs`
//!
//! Adapted for mahina's host-free pure Zig runtime: explicit `std.mem.Allocator`
//! injection, periodic `PollHook` checks every `Limits.poll_interval` bytes,
//! `wasm32-freestanding` compatibility, and mahina's `ByteNfa` / `ByteClasses`.
//!
//! Upstream copyright and license (MIT):
//!
//!   Copyright (c) 2014 The Rust Project Developers
//!
//!   Permission is hereby granted, free of charge, to any
//!   person obtaining a copy of this software and associated
//!   documentation files (the "Software"), to deal in the
//!   Software without restriction, including without
//!   limitation the rights to use, copy, modify, merge,
//!   publish, distribute, sublicense, and/or sell copies of
//!   the Software, and to permit persons to whom the Software
//!   is furnished to do so, subject to the following
//!   conditions:
//!
//!   The above copyright notice and this permission notice
//!   shall be included in all copies or substantial portions
//!   of the Software.
//!
//!   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
//!   ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
//!   TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
//!   PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
//!   SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
//!   CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
//!   OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
//!   IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
//!   DEALINGS IN THE SOFTWARE.

const std = @import("std");
const types = @import("types.zig");
const utf8_nfa = @import("utf8_nfa.zig");
const pikevm = @import("pikevm.zig");

const AssertKind = types.AssertKind;
const Limits = types.Limits;
const PollHook = types.PollHook;
const SearchError = types.SearchError;
const Stats = types.Stats;
const ByteNfa = utf8_nfa.ByteNfa;
const ByteClasses = utf8_nfa.ByteClasses;
const unset_slot = pikevm.unset_slot;

pub const DEAD: u32 = 0;

/// Default size limit matching `regex-automata/src/meta/regex.rs` (1 MiB),
/// further bounded by `CompiledProgram.max_dfa_cache_bytes` in mahina.
pub const default_size_limit: usize = 1 * 1024 * 1024;

pub const BuildError = error{
    OutOfMemory,
    NotOnePass,
    TooManyStates,
    ExceededSizeLimit,
};

/// Bitset of zero-width look-around assertions (fits in low 10 bits of
/// `Epsilons`, matching `LookSet` in `regex-automata`).
const LookSet = struct {
    bits: u32 = 0,

    const empty: LookSet = .{ .bits = 0 };

    inline fn bitOf(kind: AssertKind) u32 {
        return @as(u32, 1) << @as(u5, @intCast(@intFromEnum(kind)));
    }

    inline fn insert(self: LookSet, kind: AssertKind) LookSet {
        return .{ .bits = self.bits | bitOf(kind) };
    }

    inline fn isEmpty(self: LookSet) bool {
        return self.bits == 0;
    }

    inline fn matches(self: LookSet, subject: []const u8, at: usize) bool {
        var b = self.bits;
        while (b != 0) {
            const idx: u5 = @intCast(@ctz(b));
            b &= b - 1;
            const kind: AssertKind = @enumFromInt(idx);
            if (!types.evalAssert(kind, subject, at)) return false;
        }
        return true;
    }
};

/// Explicit capture slot bitset (`Slots(u32)` in `onepass.rs`).
/// Supports up to 32 explicit slots (16 explicit capturing groups); implicit
/// group 0 slots (`0` and `1`) are handled directly by `searchImp` / `findMatch`.
const Slots = struct {
    raw: u32 = 0,

    pub const LIMIT: usize = 32;
    const empty: Slots = .{ .raw = 0 };

    inline fn insert(self: Slots, slot: usize) Slots {
        if (std.debug.runtime_safety) std.debug.assert(slot < LIMIT);
        return .{ .raw = self.raw | (@as(u32, 1) << @intCast(slot)) };
    }

    inline fn isEmpty(self: Slots) bool {
        return self.raw == 0;
    }

    inline fn apply(self: Slots, at: usize, explicit_slots: []usize) void {
        if (self.isEmpty()) return;
        var bits = self.raw;
        while (bits != 0) {
            const slot: usize = @ctz(bits);
            bits &= bits - 1;
            if (slot >= explicit_slots.len) break;
            explicit_slots[slot] = at;
        }
    }
};

/// Packed slot saves (32 bits) + look-around assertions (10 bits) = low 42 bits
/// (`Epsilons(u64)` in `onepass.rs`).
const Epsilons = struct {
    raw: u64 = 0,

    const SLOT_SHIFT: u6 = 10;
    const SLOT_MASK: u64 = 0x0000_03FF_FFFF_FC00;
    const LOOK_MASK: u64 = 0x0000_0000_0000_03FF;

    const empty: Epsilons = .{ .raw = 0 };

    inline fn slots(self: Epsilons) Slots {
        return .{ .raw = @truncate(self.raw >> SLOT_SHIFT) };
    }

    inline fn setSlots(self: Epsilons, s: Slots) Epsilons {
        return .{ .raw = (@as(u64, s.raw) << SLOT_SHIFT) | (self.raw & LOOK_MASK) };
    }

    inline fn looks(self: Epsilons) LookSet {
        return .{ .bits = @truncate(self.raw & LOOK_MASK) };
    }

    inline fn setLooks(self: Epsilons, ls: LookSet) Epsilons {
        return .{ .raw = (self.raw & SLOT_MASK) | (@as(u64, ls.bits) & LOOK_MASK) };
    }
};

/// Single transition in a one-pass DFA (`Transition(u64)` in `onepass.rs`):
/// - High 21 bits: next `StateID`
/// - Bit 42: `match_wins` flag (leftmost-first non-greedy stop)
/// - Low 42 bits: `Epsilons` (explicit `Slots` + `LookSet`)
const Transition = struct {
    raw: u64 = 0,

    const STATE_ID_BITS: comptime_int = 21;
    const STATE_ID_SHIFT: u6 = 64 - STATE_ID_BITS; // 43
    const STATE_ID_LIMIT: u64 = @as(u64, 1) << STATE_ID_BITS;
    const MATCH_WINS_SHIFT: u6 = 64 - (STATE_ID_BITS + 1); // 42
    const INFO_MASK: u64 = 0x0000_03FF_FFFF_FFFF;

    const dead: Transition = .{ .raw = 0 };

    inline fn init(match_wins: bool, sid: u32, eps: Epsilons) Transition {
        const mw: u64 = if (match_wins) (@as(u64, 1) << MATCH_WINS_SHIFT) else 0;
        const s: u64 = @as(u64, sid) << STATE_ID_SHIFT;
        return .{ .raw = s | mw | eps.raw };
    }

    inline fn matchWins(self: Transition) bool {
        return ((self.raw >> MATCH_WINS_SHIFT) & 1) == 1;
    }

    inline fn stateId(self: Transition) u32 {
        return @intCast(self.raw >> STATE_ID_SHIFT);
    }

    inline fn setStateId(self: *Transition, sid: u32) void {
        self.* = Transition.init(self.matchWins(), sid, self.epsilons());
    }

    inline fn epsilons(self: Transition) Epsilons {
        return .{ .raw = self.raw & INFO_MASK };
    }
};

/// Match-state pattern ID + match-time `Epsilons` (`PatternEpsilons(u64)` in
/// `onepass.rs`), stored in the trailing slot `pateps_offset` of each state's
/// transition table row.
const PatternEpsilons = struct {
    raw: u64,

    const PATTERN_ID_BITS: comptime_int = 22;
    const PATTERN_ID_SHIFT: u6 = 64 - PATTERN_ID_BITS; // 42
    const PATTERN_ID_NONE: u64 = 0x0000_0000_003F_FFFF;
    const EPSILONS_MASK: u64 = 0x0000_03FF_FFFF_FFFF;

    const empty: PatternEpsilons = .{ .raw = PATTERN_ID_NONE << PATTERN_ID_SHIFT };

    inline fn match(eps: Epsilons) PatternEpsilons {
        // Single-pattern ID 0 in upper 22 bits, epsilons in lower 42 bits.
        return .{ .raw = eps.raw & EPSILONS_MASK };
    }

    inline fn isMatch(self: PatternEpsilons) bool {
        return (self.raw >> PATTERN_ID_SHIFT) != PATTERN_ID_NONE;
    }

    inline fn epsilons(self: PatternEpsilons) Epsilons {
        return .{ .raw = self.raw & EPSILONS_MASK };
    }
};

/// Reusable scratch buffer for `Dfa.searchSlots` (`onepass::Cache` in
/// `onepass.rs`). Holds up to `Slots.LIMIT` (32) explicit slot values.
pub const Cache = struct {
    explicit_slots: [Slots.LIMIT]usize = @splat(unset_slot),
    explicit_slot_len: usize = 0,

    pub inline fn explicitSlots(self: *Cache) []usize {
        return self.explicit_slots[0..self.explicit_slot_len];
    }

    pub inline fn setupSearch(self: *Cache, explicit_slot_len: usize) void {
        self.explicit_slot_len = explicit_slot_len;
    }
};

/// Compiled one-pass DFA (`onepass::DFA` in `onepass.rs`).
pub const Dfa = struct {
    table: []Transition,
    start_id: u32,
    /// All state IDs `>= min_match_id` are match states (`shuffleStates`).
    /// Equal to `std.math.maxInt(u32)` when no match states exist.
    min_match_id: u32,
    alphabet_len: usize,
    stride2: u5,
    pateps_offset: usize,
    /// Number of explicit capture slots in the compiled pattern (`2 * group_count`).
    explicit_slot_count: usize,

    const explicit_slot_start: usize = 2;

    pub fn deinit(self: *Dfa, gpa: std.mem.Allocator) void {
        gpa.free(self.table);
        self.* = undefined;
    }

    pub fn memoryUsage(self: *const Dfa) usize {
        return self.table.len * @sizeOf(Transition);
    }

    inline fn stride(self: *const Dfa) usize {
        return @as(usize, 1) << self.stride2;
    }

    inline fn stateLen(self: *const Dfa) usize {
        return self.table.len >> self.stride2;
    }

    inline fn transition(self: *const Dfa, classes: *const ByteClasses, sid: u32, byte: u8) Transition {
        const offset = @as(usize, sid) << self.stride2;
        const cls: usize = classes.class_of[byte];
        return self.table[offset + cls];
    }

    inline fn patternEpsilons(self: *const Dfa, sid: u32) PatternEpsilons {
        const offset = @as(usize, sid) << self.stride2;
        return .{ .raw = self.table[offset + self.pateps_offset].raw };
    }

    /// Build a one-pass DFA from `nfa` (`InternalBuilder::build` in `onepass.rs`).
    /// Returns `error.NotOnePass` / `error.ExceededSizeLimit` / `error.TooManyStates`
    /// if the NFA is not one-pass or exceeds limits.
    pub fn build(
        gpa: std.mem.Allocator,
        nfa: *const ByteNfa,
        group_count: u16,
        size_limit: usize,
    ) BuildError!Dfa {
        const explicit_slot_count: usize = @as(usize, group_count) * 2;
        if (explicit_slot_count > Slots.LIMIT) {
            return error.NotOnePass;
        }
        if (nfa.fwd.len == 0) return error.NotOnePass;

        var builder = try InternalBuilder.init(gpa, nfa, explicit_slot_count, size_limit);
        defer builder.deinit();
        return try builder.build();
    }

    /// Anchored leftmost-first search over `subject[start..end]` (using the
    /// FULL `subject` slice for look-around assertions outside `[start, end]`),
    /// writing capture byte offsets into `out_slots`.
    ///
    /// Ported directly from `DFA::search_imp` and `DFA::find_match` in
    /// `regex-automata/src/dfa/onepass.rs`, with mahina `PollHook` checks every
    /// `Limits.poll_interval` bytes.
    pub fn searchSlots(
        self: *const Dfa,
        classes: *const ByteClasses,
        cache: *Cache,
        subject: []const u8,
        start: usize,
        end: usize,
        out_slots: []usize,
        poll: ?PollHook,
        stats: ?*Stats,
    ) SearchError!bool {
        if (std.debug.runtime_safety) {
            std.debug.assert(start <= end and end <= subject.len);
            std.debug.assert(out_slots.len >= 2);
        }

        if (stats) |st| st.onepass_calls += 1;

        const explicit_slots_len = @min(
            Slots.LIMIT,
            @min(out_slots.len -| explicit_slot_start, self.explicit_slot_count),
        );
        cache.setupSearch(explicit_slots_len);
        @memset(cache.explicitSlots(), unset_slot);
        @memset(out_slots, unset_slot);
        out_slots[0] = start;

        var matched = false;
        var next_sid = self.start_id;
        var poll_rem: u32 = Limits.poll_interval;
        var scanned_bytes: u64 = 0;
        defer if (stats) |st| {
            st.dfa_bytes += scanned_bytes;
        };

        var at = start;
        while (at < end) : (at += 1) {
            poll_rem -= 1;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }
            scanned_bytes += 1;

            const sid = next_sid;
            const trans = self.transition(classes, sid, subject[at]);
            next_sid = trans.stateId();
            const epsilons = trans.epsilons();

            if (sid >= self.min_match_id) {
                if (self.findMatch(cache, subject, at, sid, out_slots, &matched)) {
                    if (trans.matchWins()) {
                        return true;
                    }
                }
            }
            if (sid == DEAD or (!epsilons.looks().isEmpty() and !epsilons.looks().matches(subject, at))) {
                return matched;
            }
            epsilons.slots().apply(at, cache.explicitSlots());
        }

        if (next_sid >= self.min_match_id) {
            _ = self.findMatch(cache, subject, end, next_sid, out_slots, &matched);
        }
        return matched;
    }

    /// Ported from `DFA::find_match` in `regex-automata/src/dfa/onepass.rs`.
    inline fn findMatch(
        self: *const Dfa,
        cache: *Cache,
        subject: []const u8,
        at: usize,
        sid: u32,
        out_slots: []usize,
        matched: *bool,
    ) bool {
        if (std.debug.runtime_safety) std.debug.assert(sid >= self.min_match_id);
        const pateps = self.patternEpsilons(sid);
        const epsilons = pateps.epsilons();
        if (!epsilons.looks().isEmpty() and !epsilons.looks().matches(subject, at)) {
            return false;
        }
        out_slots[1] = at;
        if (explicit_slot_start < out_slots.len) {
            const cache_slots = cache.explicitSlots();
            const dest = out_slots[explicit_slot_start..];
            @memcpy(dest[0..cache_slots.len], cache_slots);
            epsilons.slots().apply(at, dest);
        }
        matched.* = true;
        return true;
    }
};

/// Internal one-pass DFA builder (`InternalBuilder` in
/// `regex-automata/src/dfa/onepass.rs`).
const InternalBuilder = struct {
    gpa: std.mem.Allocator,
    nfa: *const ByteNfa,
    size_limit: usize,
    explicit_slot_count: usize,
    alphabet_len: usize,
    stride2: u5,
    pateps_offset: usize,

    table: std.ArrayList(Transition) = .empty,
    uncompiled_nfa_ids: std.ArrayList(u32) = .empty,
    nfa_to_dfa_id: []u32,
    stack: std.ArrayList(StackEntry) = .empty,
    seen: []u32,
    seen_gen: u32 = 0,
    matched: bool = false,
    start_id: u32 = DEAD,
    min_match_id: u32 = std.math.maxInt(u32),

    const StackEntry = struct {
        nfa_id: u32,
        epsilons: Epsilons,
    };

    fn init(
        gpa: std.mem.Allocator,
        nfa: *const ByteNfa,
        explicit_slot_count: usize,
        size_limit: usize,
    ) error{OutOfMemory}!InternalBuilder {
        const alphabet_len: usize = nfa.byte_classes.num_classes;
        const pateps_offset: usize = alphabet_len;
        const stride2: u5 = @intCast(std.math.log2_int_ceil(usize, alphabet_len + 1));

        const nfa_to_dfa_id = try gpa.alloc(u32, nfa.fwd.len);
        errdefer gpa.free(nfa_to_dfa_id);
        @memset(nfa_to_dfa_id, DEAD);

        const seen = try gpa.alloc(u32, nfa.fwd.len);
        errdefer gpa.free(seen);
        @memset(seen, 0);

        return .{
            .gpa = gpa,
            .nfa = nfa,
            .size_limit = size_limit,
            .explicit_slot_count = explicit_slot_count,
            .alphabet_len = alphabet_len,
            .stride2 = stride2,
            .pateps_offset = pateps_offset,
            .nfa_to_dfa_id = nfa_to_dfa_id,
            .seen = seen,
        };
    }

    fn deinit(self: *InternalBuilder) void {
        self.table.deinit(self.gpa);
        self.uncompiled_nfa_ids.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.gpa.free(self.nfa_to_dfa_id);
        self.gpa.free(self.seen);
    }

    inline fn stride(self: *const InternalBuilder) usize {
        return @as(usize, 1) << self.stride2;
    }

    inline fn stateLen(self: *const InternalBuilder) usize {
        return self.table.items.len >> self.stride2;
    }

    inline fn getTransition(self: *const InternalBuilder, sid: u32, cls: usize) Transition {
        return self.table.items[(@as(usize, sid) << self.stride2) + cls];
    }

    inline fn setTransition(self: *InternalBuilder, sid: u32, cls: usize, t: Transition) void {
        self.table.items[(@as(usize, sid) << self.stride2) + cls] = t;
    }

    inline fn getPatternEpsilons(self: *const InternalBuilder, sid: u32) PatternEpsilons {
        return .{ .raw = self.table.items[(@as(usize, sid) << self.stride2) + self.pateps_offset].raw };
    }

    inline fn setPatternEpsilons(self: *InternalBuilder, sid: u32, pe: PatternEpsilons) void {
        self.table.items[(@as(usize, sid) << self.stride2) + self.pateps_offset] = .{ .raw = pe.raw };
    }

    fn clearSeen(self: *InternalBuilder) void {
        if (self.seen_gen == std.math.maxInt(u32)) {
            @memset(self.seen, 0);
            self.seen_gen = 1;
        } else {
            self.seen_gen += 1;
        }
    }

    fn build(self: *InternalBuilder) BuildError!Dfa {
        const dead_id = try self.addEmptyState();
        if (std.debug.runtime_safety) std.debug.assert(dead_id == DEAD);

        self.start_id = try self.addDfaStateForNfaState(self.nfa.fwd_start);

        while (self.uncompiled_nfa_ids.pop()) |nfa_id| {
            const dfa_id = self.nfa_to_dfa_id[nfa_id];
            self.matched = false;
            self.clearSeen();
            self.stack.clearRetainingCapacity();

            try self.stackPush(nfa_id, Epsilons.empty);
            while (self.stack.pop()) |entry| {
                const eps = entry.epsilons;
                switch (self.nfa.fwd[entry.nfa_id]) {
                    .byte_range => |br| {
                        try self.compileTransition(dfa_id, br.lo, br.hi, br.next, eps);
                    },
                    .assert => |a| {
                        const looks = eps.looks().insert(a.kind);
                        try self.stackPush(a.next, eps.setLooks(looks));
                    },
                    .jmp => |target| {
                        try self.stackPush(target, eps);
                    },
                    .split => |sp| {
                        try self.stackPush(sp.second, eps);
                        try self.stackPush(sp.first, eps);
                    },
                    .save => |sv| {
                        const next_eps = if (sv.slot < Dfa.explicit_slot_start)
                            eps
                        else blk: {
                            const off = sv.slot - Dfa.explicit_slot_start;
                            if (off >= Slots.LIMIT) return error.NotOnePass;
                            break :blk eps.setSlots(eps.slots().insert(off));
                        };
                        try self.stackPush(sv.next, next_eps);
                    },
                    .match => {
                        if (self.matched) {
                            return error.NotOnePass;
                        }
                        self.matched = true;
                        self.setPatternEpsilons(dfa_id, PatternEpsilons.match(eps));
                    },
                }
            }
        }

        try self.shuffleStates();

        const owned_table = try self.table.toOwnedSlice(self.gpa);
        return .{
            .table = owned_table,
            .start_id = self.start_id,
            .min_match_id = self.min_match_id,
            .alphabet_len = self.alphabet_len,
            .stride2 = self.stride2,
            .pateps_offset = self.pateps_offset,
            .explicit_slot_count = self.explicit_slot_count,
        };
    }

    fn addDfaStateForNfaState(self: *InternalBuilder, nfa_id: u32) BuildError!u32 {
        const existing = self.nfa_to_dfa_id[nfa_id];
        if (existing != DEAD) return existing;
        const dfa_id = try self.addEmptyState();
        self.nfa_to_dfa_id[nfa_id] = dfa_id;
        try self.uncompiled_nfa_ids.append(self.gpa, nfa_id);
        return dfa_id;
    }

    fn addEmptyState(self: *InternalBuilder) BuildError!u32 {
        const next_id = self.stateLen();
        if (next_id > Transition.STATE_ID_LIMIT) {
            return error.TooManyStates;
        }
        const st = self.stride();
        const new_len = self.table.items.len + st;
        if (new_len * @sizeOf(Transition) > self.size_limit) {
            return error.ExceededSizeLimit;
        }
        const old_len = self.table.items.len;
        try self.table.resize(self.gpa, new_len);
        @memset(self.table.items[old_len..new_len], Transition.dead);
        const id: u32 = @intCast(next_id);
        self.setPatternEpsilons(id, PatternEpsilons.empty);
        return id;
    }

    fn stackPush(self: *InternalBuilder, nfa_id: u32, epsilons: Epsilons) BuildError!void {
        if (self.seen[nfa_id] == self.seen_gen) {
            return error.NotOnePass;
        }
        self.seen[nfa_id] = self.seen_gen;
        try self.stack.append(self.gpa, .{ .nfa_id = nfa_id, .epsilons = epsilons });
    }

    fn compileTransition(
        self: *InternalBuilder,
        dfa_id: u32,
        lo: u8,
        hi: u8,
        next_nfa: u32,
        epsilons: Epsilons,
    ) BuildError!void {
        // Empty byte class (e.g. `[^\u{0}-\u{10FFFF}]` represented as `lo = 1, hi = 0`).
        if (lo > hi) return;
        const next_dfa_id = try self.addDfaStateForNfaState(next_nfa);
        const classes = &self.nfa.byte_classes;
        const cls_lo: usize = classes.class_of[lo];
        const cls_hi: usize = classes.class_of[hi];
        const newtrans = Transition.init(self.matched, next_dfa_id, epsilons);
        var cls = cls_lo;
        while (cls <= cls_hi) : (cls += 1) {
            const oldtrans = self.getTransition(dfa_id, cls);
            if (oldtrans.stateId() == DEAD) {
                self.setTransition(dfa_id, cls, newtrans);
            } else if (oldtrans.raw != newtrans.raw) {
                return error.NotOnePass;
            }
        }
    }

    /// Shuffle all match states to the end of `table` and set `min_match_id`
    /// (`InternalBuilder::shuffle_states` in `onepass.rs`).
    fn shuffleStates(self: *InternalBuilder) error{OutOfMemory}!void {
        const n = self.stateLen();
        if (n <= 1) return;

        const old_to_new = try self.gpa.alloc(u32, n);
        defer self.gpa.free(old_to_new);
        const new_to_old = try self.gpa.alloc(u32, n);
        defer self.gpa.free(new_to_old);
        for (0..n) |i| {
            const id: u32 = @intCast(i);
            old_to_new[i] = id;
            new_to_old[i] = id;
        }

        const st = self.stride();
        var next_dest: u32 = @intCast(n - 1);
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const id: u32 = @intCast(i);
            if (!self.getPatternEpsilons(id).isMatch()) continue;
            if (id != next_dest) {
                const row_a = self.table.items[@as(usize, next_dest) * st .. (@as(usize, next_dest) + 1) * st];
                const row_b = self.table.items[@as(usize, id) * st .. (@as(usize, id) + 1) * st];
                for (row_a, row_b) |*a, *b| {
                    std.mem.swap(Transition, a, b);
                }
                const orig_a = new_to_old[next_dest];
                const orig_b = new_to_old[id];
                new_to_old[next_dest] = orig_b;
                new_to_old[id] = orig_a;
                old_to_new[orig_a] = id;
                old_to_new[orig_b] = next_dest;
            }
            self.min_match_id = next_dest;
            if (next_dest > 0) next_dest -= 1;
        }

        if (self.min_match_id == std.math.maxInt(u32)) return;

        self.start_id = old_to_new[self.start_id];
        for (0..n) |s| {
            const base = s << self.stride2;
            for (0..self.alphabet_len) |c| {
                var t = self.table.items[base + c];
                const target = t.stateId();
                if (target != DEAD) {
                    t.setStateId(old_to_new[target]);
                    self.table.items[base + c] = t;
                }
            }
        }
    }
};
