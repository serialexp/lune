//! Bounded backtracking Thompson NFA executor for leftmost-first captures.
//!
//! Ported closely from `rust-lang/regex`:
//!   `regex-automata/src/nfa/thompson/backtrack.rs`
//!
//! Runs over the lowered UTF-8 `ByteNfa` with a bounded `(StateID, offset)`
//! `Visited` bitset so worst-case time is strictly `O(N * M)` (never exponential),
//! while maintaining a single in-place `slots` array with `RestoreCapture` frames
//! (zero per-state slot copying).
//!
//! Adapted for mahina's host-free pure Zig runtime: explicit `std.mem.Allocator`
//! injection, periodic `PollHook` checks every `Limits.poll_interval` steps,
//! and `wasm32-freestanding` compatibility.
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

const Limits = types.Limits;
const PollHook = types.PollHook;
const SearchError = types.SearchError;
const Stats = types.Stats;
const ByteNfa = utf8_nfa.ByteNfa;
const unset_slot = pikevm.unset_slot;

/// Default visited bitset capacity in bytes (`DEFAULT = 256 * (1 << 10)` in
/// `regex-automata/src/nfa/thompson/backtrack.rs`).
pub const default_visited_capacity: usize = 256 * 1024;

pub const BacktrackError = SearchError || error{HaystackTooLong};

/// Explicit DFS stack frame (`Frame` in `backtrack.rs`).
const Frame = union(enum) {
    step: struct { sid: u32, at: usize },
    restore_capture: struct { slot: u16, offset: usize },
};

/// Bounded `(StateID, offset)` bitset (`Visited` in `backtrack.rs`).
const Visited = struct {
    const BLOCK_SIZE: usize = @bitSizeOf(usize);

    bitset: std.ArrayList(usize) = .empty,
    stride: usize = 0,

    fn deinit(self: *Visited, gpa: std.mem.Allocator) void {
        self.bitset.deinit(gpa);
        self.stride = 0;
    }

    fn releaseMemory(self: *Visited, gpa: std.mem.Allocator) void {
        self.bitset.clearAndFree(gpa);
        self.stride = 0;
    }

    fn memoryUsage(self: *const Visited) usize {
        return self.bitset.capacity * @sizeOf(usize);
    }

    inline fn insert(self: *Visited, sid: u32, rel_at: usize) bool {
        const table_index = @as(usize, sid) * self.stride + rel_at;
        const block_index = table_index / BLOCK_SIZE;
        const bit: std.math.Log2Int(usize) = @intCast(table_index % BLOCK_SIZE);
        const mask = @as(usize, 1) << bit;
        if ((self.bitset.items[block_index] & mask) != 0) return false;
        self.bitset.items[block_index] |= mask;
        return true;
    }

    fn setupSearch(
        self: *Visited,
        gpa: std.mem.Allocator,
        nfa_states: usize,
        haylen: usize,
        visited_capacity_bytes: usize,
    ) error{ OutOfMemory, HaystackTooLong }!void {
        self.stride = std.math.add(usize, haylen, 1) catch return error.HaystackTooLong;
        const needed_capacity = std.math.mul(usize, nfa_states, self.stride) catch return error.HaystackTooLong;
        const max_capacity = std.math.mul(usize, 8, visited_capacity_bytes) catch std.math.maxInt(usize);
        if (needed_capacity > max_capacity) {
            return error.HaystackTooLong;
        }
        const needed_blocks = divCeil(needed_capacity, BLOCK_SIZE);
        if (needed_blocks > self.bitset.items.len) {
            const old_len = self.bitset.items.len;
            try self.bitset.resize(gpa, needed_blocks);
            @memset(self.bitset.items[0..old_len], 0);
            @memset(self.bitset.items[old_len..needed_blocks], 0);
        } else {
            self.bitset.shrinkRetainingCapacity(needed_blocks);
            @memset(self.bitset.items[0..needed_blocks], 0);
        }
    }
};

/// Reusable scratch state for `BoundedBacktracker` (`backtrack::Cache` in
/// `backtrack.rs`).
pub const Cache = struct {
    stack: std.ArrayList(Frame) = .empty,
    visited: Visited = .{},

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        self.stack.deinit(gpa);
        self.visited.deinit(gpa);
    }

    pub fn releaseMemory(self: *Cache, gpa: std.mem.Allocator) void {
        self.stack.clearAndFree(gpa);
        self.visited.releaseMemory(gpa);
    }

    pub fn memoryUsage(self: *const Cache) usize {
        return self.stack.capacity * @sizeOf(Frame) + self.visited.memoryUsage();
    }

    fn setupSearch(
        self: *Cache,
        gpa: std.mem.Allocator,
        nfa_states: usize,
        haylen: usize,
        visited_capacity_bytes: usize,
    ) error{ OutOfMemory, HaystackTooLong }!void {
        self.stack.clearRetainingCapacity();
        try self.visited.setupSearch(gpa, nfa_states, haylen, visited_capacity_bytes);
    }
};

/// Maximum haystack window length supported by `BoundedBacktracker` for an NFA
/// with `nfa_states` states and `visited_capacity_bytes` byte budget.
///
/// Ported directly from `BoundedBacktracker::max_haystack_len` in
/// `regex-automata/src/nfa/thompson/backtrack.rs`.
pub fn maxHaystackLen(nfa_states: usize, visited_capacity_bytes: usize) usize {
    if (nfa_states == 0) return 0;
    // Match `Visited.setupSearch`'s `max_capacity = 8 * visited_capacity_bytes`
    // exactly (do not round up to a BLOCK_SIZE multiple, which can exceed
    // `max_capacity` when `visited_capacity_bytes` is not a multiple of 8).
    const capacity = std.math.mul(usize, 8, visited_capacity_bytes) catch std.math.maxInt(usize);
    return (capacity / nfa_states) -| 1;
}

/// Execute bounded backtracking over `subject[start..end]` (using the FULL
/// `subject` slice for look-around assertions outside `[start, end]`).
///
/// Ported from `BoundedBacktracker::try_search_imp`, `backtrack`, and `step` in
/// `regex-automata/src/nfa/thompson/backtrack.rs`, with mahina `PollHook` checks
/// every `Limits.poll_interval` steps.
pub fn trySearchSlots(
    gpa: std.mem.Allocator,
    nfa: *const ByteNfa,
    anchored_start: bool,
    literal_prefix: []const u8,
    visited_capacity_bytes: usize,
    cache: *Cache,
    subject: []const u8,
    start: usize,
    end: usize,
    anchored_req: bool,
    out_slots: []usize,
    poll: ?PollHook,
    stats: ?*Stats,
) BacktrackError!bool {
    if (std.debug.runtime_safety) {
        std.debug.assert(start <= end and end <= subject.len);
        std.debug.assert(out_slots.len >= 2);
    }

    const haylen = end - start;
    try cache.setupSearch(gpa, nfa.fwd.len, haylen, visited_capacity_bytes);

    if (stats) |st| st.backtrack_calls += 1;

    @memset(out_slots, unset_slot);

    if (anchored_start and start > 0) return false;
    const anchored = anchored_req or (anchored_start and start == 0);

    var poll_rem: u32 = Limits.poll_interval;
    var step_count: u64 = 0;
    defer if (stats) |st| {
        st.nfa_steps += step_count;
    };

    if (anchored) {
        if (literal_prefix.len > 0 and !std.mem.startsWith(u8, subject[start..end], literal_prefix)) {
            return false;
        }
        return try backtrack(
            gpa,
            nfa,
            cache,
            subject,
            start,
            end,
            start,
            nfa.fwd_start,
            out_slots,
            poll,
            &poll_rem,
            &step_count,
        );
    }

    var at = start;
    while (true) {
        if (literal_prefix.len > 0) {
            if (std.mem.indexOfPos(u8, subject[0..end], at, literal_prefix)) |found| {
                at = found;
            } else {
                return false;
            }
        }
        if (try backtrack(
            gpa,
            nfa,
            cache,
            subject,
            start,
            end,
            at,
            nfa.fwd_start,
            out_slots,
            poll,
            &poll_rem,
            &step_count,
        )) {
            return true;
        }
        if (at >= end) return false;
        // Advance only on UTF-8 code-point boundaries.
        at += pikevm.utf8StepLen(subject, at);
    }
}

/// Ported from `BoundedBacktracker::backtrack` in `backtrack.rs`.
inline fn backtrack(
    gpa: std.mem.Allocator,
    nfa: *const ByteNfa,
    cache: *Cache,
    subject: []const u8,
    span_start: usize,
    span_end: usize,
    at_start: usize,
    start_id: u32,
    slots: []usize,
    poll: ?PollHook,
    poll_rem: *u32,
    step_count: *u64,
) SearchError!bool {
    cache.stack.clearRetainingCapacity();
    try cache.stack.append(gpa, .{ .step = .{ .sid = start_id, .at = at_start } });
    while (cache.stack.pop()) |frame| {
        switch (frame) {
            .step => |st| {
                if (try step(
                    gpa,
                    nfa,
                    cache,
                    subject,
                    span_start,
                    span_end,
                    st.sid,
                    st.at,
                    slots,
                    poll,
                    poll_rem,
                    step_count,
                )) {
                    return true;
                }
            },
            .restore_capture => |rc| {
                slots[rc.slot] = rc.offset;
            },
        }
    }
    return false;
}

/// Ported from `BoundedBacktracker::step` in `backtrack.rs`.
inline fn step(
    gpa: std.mem.Allocator,
    nfa: *const ByteNfa,
    cache: *Cache,
    subject: []const u8,
    span_start: usize,
    span_end: usize,
    start_sid: u32,
    start_at: usize,
    slots: []usize,
    poll: ?PollHook,
    poll_rem: *u32,
    step_count: *u64,
) SearchError!bool {
    var sid = start_sid;
    var at = start_at;
    const insts = nfa.fwd;

    while (true) {
        if (!cache.visited.insert(sid, at - span_start)) {
            return false;
        }

        step_count.* += 1;
        poll_rem.* -= 1;
        if (poll_rem.* == 0) {
            poll_rem.* = Limits.poll_interval;
            if (poll) |hook| try hook.check(hook.ctx);
        }

        switch (insts[sid]) {
            .byte_range => |br| {
                if (at >= span_end) return false;
                const b = subject[at];
                if (b < br.lo or b > br.hi) return false;
                sid = br.next;
                at += 1;
            },
            .assert => |a| {
                if (!types.evalAssert(a.kind, subject, at)) return false;
                sid = a.next;
            },
            .jmp => |target| {
                sid = target;
            },
            .split => |sp| {
                try cache.stack.append(gpa, .{ .step = .{ .sid = sp.second, .at = at } });
                sid = sp.first;
            },
            .save => |sv| {
                if (sv.slot < slots.len) {
                    try cache.stack.append(gpa, .{ .restore_capture = .{
                        .slot = sv.slot,
                        .offset = slots[sv.slot],
                    } });
                    slots[sv.slot] = at;
                }
                sid = sv.next;
            },
            .match => return true,
        }
    }
}

inline fn divCeil(lhs: usize, rhs: usize) usize {
    if (lhs % rhs == 0) return lhs / rhs;
    return (lhs / rhs) + 1;
}
