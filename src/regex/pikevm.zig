//! Lockstep Thompson NFA / PikeVM executor (the semantic oracle).
//!
//! Guarantees:
//! - Strictly `O(N * M)` time per single search (no backtracking).
//! - Always receives the FULL `subject` slice plus `(start, end, anchored)` bounds
//!   (never a subslice) so `\b`, `\B`, `^`, `$`, `\A`, `\z` read true context
//!   outside `[start, end]`.
//! - Exact Perl / RE2 leftmost-first semantics with iterative DFS epsilon closure
//!   (zero native recursion; safe at `M = 16,384` and on wasm).
//! - Periodic `PollHook` check every `Limits.poll_interval` (4,096) NFA steps.
//!
//! The `FollowEpsilon` / `epsilonClosure` / `epsilonClosureExplore` stack handling
//! is ported from `rust-lang/regex` (`regex-automata/src/nfa/thompson/pikevm.rs`),
//! licensed under the MIT License:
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
const compiler = @import("compiler.zig");

const CompiledProgram = compiler.CompiledProgram;
const Inst = types.Inst;
const Limits = types.Limits;
const PollHook = types.PollHook;
const SearchError = types.SearchError;
const Stats = types.Stats;

pub const unset_slot: usize = std.math.maxInt(usize);

pub const SearchBounds = struct {
    /// Full subject string (must be valid UTF-8). NEVER pass a subslice!
    subject: []const u8,
    /// Inclusive UTF-8 byte boundary where search starts (`0 <= start <= end <= subject.len`).
    start: usize,
    /// Exclusive UTF-8 byte boundary where search ends (`start <= end <= subject.len`).
    end: usize,
    /// If true, only matches starting at `bounds.start` are considered.
    anchored: bool,
};

/// Epsilon-closure DFS stack frame, matching `FollowEpsilon` in
/// `regex-automata/src/nfa/thompson/pikevm.rs`.
const FollowEpsilon = union(enum) {
    explore: u32,
    restore_capture: struct { slot: u16, offset: usize },
};

const ThreadList = struct {
    /// Active PCs in strict leftmost-first priority order (preallocated to `M`).
    dense: std.ArrayList(u32) = .empty,
    /// Flat capture-slot storage: entry `i` owns `slots[i * num_slots .. (i + 1) * num_slots]`.
    slots: std.ArrayList(usize) = .empty,
    /// Generation-stamped visited array indexed by PC (`visited.len == M`).
    visited: []u32 = &.{},
    gen: u32 = 0,

    fn deinit(self: *ThreadList, gpa: std.mem.Allocator) void {
        self.dense.deinit(gpa);
        self.slots.deinit(gpa);
        if (self.visited.len > 0) gpa.free(self.visited);
    }

    fn prepare(self: *ThreadList, gpa: std.mem.Allocator, m: usize) error{OutOfMemory}!void {
        if (self.visited.len != m) {
            if (self.visited.len > 0) gpa.free(self.visited);
            self.visited = try gpa.alloc(u32, m);
            @memset(self.visited, 0);
            self.gen = 0;
        }
        try self.dense.ensureTotalCapacity(gpa, m);
    }

    fn clear(self: *ThreadList) void {
        self.dense.clearRetainingCapacity();
        self.slots.clearRetainingCapacity();
        if (self.gen == std.math.maxInt(u32)) {
            @memset(self.visited, 0);
            self.gen = 1;
        } else {
            self.gen += 1;
        }
    }

    inline fn appendThread(
        self: *ThreadList,
        gpa: std.mem.Allocator,
        pc: u32,
        cur_slots: []const usize,
    ) error{OutOfMemory}!void {
        // Each PC in `0..M` is visited at most once per generation, so `dense`
        // preallocated to `M` never overflows.
        self.dense.appendAssumeCapacity(pc);
        try self.slots.appendSlice(gpa, cur_slots);
    }
};

/// Reusable PikeVM scratch buffers (zero per-call heap allocations when held
/// across repeated calls, e.g. DFA -> PikeVM capture narrowing inside `matches`).
pub const Scratch = struct {
    curr: ThreadList = .{},
    next: ThreadList = .{},
    stack: std.ArrayList(FollowEpsilon) = .empty,
    work_slots: []usize = &.{},
    empty_slots: []usize = &.{},

    pub fn deinit(self: *Scratch, gpa: std.mem.Allocator) void {
        self.curr.deinit(gpa);
        self.next.deinit(gpa);
        self.stack.deinit(gpa);
        if (self.work_slots.len > 0) gpa.free(self.work_slots);
        if (self.empty_slots.len > 0) gpa.free(self.empty_slots);
        self.* = .{};
    }

    pub fn memoryUsage(self: *const Scratch) usize {
        return self.curr.dense.capacity * @sizeOf(u32) +
            self.curr.slots.capacity * @sizeOf(usize) +
            self.curr.visited.len * @sizeOf(u32) +
            self.next.dense.capacity * @sizeOf(u32) +
            self.next.slots.capacity * @sizeOf(usize) +
            self.next.visited.len * @sizeOf(u32) +
            self.stack.capacity * @sizeOf(FollowEpsilon) +
            self.work_slots.len * @sizeOf(usize) +
            self.empty_slots.len * @sizeOf(usize);
    }

    fn prepare(self: *Scratch, gpa: std.mem.Allocator, m: usize, num_slots: usize) error{OutOfMemory}!void {
        try self.curr.prepare(gpa, m);
        try self.next.prepare(gpa, m);
        // Upper bound on frames pushed during one epsilon closure:
        // 1 initial `explore(start_pc)` + at most 1 push per visited instruction
        // (`split` pushes `second`; `save` pushes `restore_capture`; `jmp` and
        // `assert` tail-loop in place without pushing). Thus `m + 1` is exact.
        try self.stack.ensureTotalCapacity(gpa, m + 1);
        if (self.work_slots.len < num_slots) {
            if (self.work_slots.len > 0) gpa.free(self.work_slots);
            self.work_slots = try gpa.alloc(usize, num_slots);
        }
        if (self.empty_slots.len < num_slots) {
            if (self.empty_slots.len > 0) gpa.free(self.empty_slots);
            self.empty_slots = try gpa.alloc(usize, num_slots);
        }
        @memset(self.empty_slots[0..num_slots], unset_slot);
    }
};

/// Execute PikeVM over `bounds` using a one-shot scratch buffer.
pub fn execute(
    gpa: std.mem.Allocator,
    prog: *const CompiledProgram,
    bounds: SearchBounds,
    out_slots: []usize,
    poll: ?PollHook,
    stats: ?*Stats,
) SearchError!bool {
    var scratch = Scratch{};
    defer scratch.deinit(gpa);
    return executeWithScratch(gpa, prog, bounds, out_slots, poll, stats, &scratch);
}

/// Execute PikeVM over `bounds`, writing capture byte offsets into `out_slots`
/// (length must be `2` for full-match-only, or `2 * (prog.group_count + 1)` for
/// all capturing groups). Reuses `scratch` to avoid per-call heap allocations.
pub fn executeWithScratch(
    gpa: std.mem.Allocator,
    prog: *const CompiledProgram,
    bounds: SearchBounds,
    out_slots: []usize,
    poll: ?PollHook,
    stats: ?*Stats,
    scratch: *Scratch,
) SearchError!bool {
    const m = prog.insts.len;
    if (std.debug.runtime_safety) {
        std.debug.assert(bounds.start <= bounds.end and bounds.end <= bounds.subject.len);
        std.debug.assert(out_slots.len >= 2);
        std.debug.assert(m > 0);
    }

    if (stats) |st| st.pikevm_calls += 1;

    const num_slots = out_slots.len;
    try scratch.prepare(gpa, m, num_slots);

    const curr = &scratch.curr;
    const next = &scratch.next;
    const stack = &scratch.stack;
    const work_slots = scratch.work_slots[0..num_slots];
    const empty_slots = scratch.empty_slots[0..num_slots];

    var best_matched = false;
    @memset(out_slots, unset_slot);

    const anchored = bounds.anchored or (prog.anchored_start and bounds.start == 0);
    // If pattern requires `\A` (byte 0) and search starts after byte 0, no match is possible.
    if (prog.anchored_start and bounds.start > 0) return false;

    var poll_rem: u32 = Limits.poll_interval;
    var step_count: u64 = 0;
    defer if (stats) |st| {
        st.nfa_steps += step_count;
    };

    curr.clear();

    var pos = bounds.start;
    while (true) {
        // Unanchored fast-skip when no threads are active and we have a fixed literal prefix.
        if (!anchored and !best_matched and curr.dense.items.len == 0 and prog.literal_prefix.len > 0) {
            if (pos > bounds.end) break;
            if (std.mem.indexOfPos(u8, bounds.subject[0..bounds.end], pos, prog.literal_prefix)) |found| {
                pos = found;
            } else {
                break;
            }
        }

        // Inject a fresh start thread at `pos` (strictly lower priority than any
        // thread already in `curr` from earlier start positions).
        if (!best_matched and (!anchored or pos == bounds.start)) {
            @memcpy(work_slots, empty_slots);
            try epsilonClosure(
                gpa,
                prog,
                curr,
                stack,
                0,
                work_slots,
                bounds.subject,
                pos,
                poll,
                &poll_rem,
                &step_count,
            );
        }

        if (curr.dense.items.len == 0) {
            if (best_matched or anchored or pos >= bounds.end) break;
            pos += utf8StepLen(bounds.subject, pos);
            curr.clear();
            continue;
        }

        const at_end = pos >= bounds.end;
        const decoded: ?DecodedUtf8 = if (at_end) null else decodeUtf8Strict(bounds.subject[0..bounds.end], pos);
        const cp_len: usize = if (at_end) 0 else if (decoded) |d| d.len else 1;
        const next_pos = pos + cp_len;

        next.clear();

        // Step active threads in strict priority order.
        for (curr.dense.items, 0..) |pc, idx| {
            step_count += 1;
            poll_rem -= 1;
            if (poll_rem == 0) {
                poll_rem = Limits.poll_interval;
                if (poll) |hook| try hook.check(hook.ctx);
            }

            const thread_slots = curr.slots.items[idx * num_slots .. (idx + 1) * num_slots];
            switch (prog.insts[pc]) {
                .match => {
                    // Highest-priority match at this position; drop all lower-priority threads.
                    @memcpy(out_slots, thread_slots);
                    best_matched = true;
                    break;
                },
                .char => |expected| {
                    if (decoded) |d| if (d.cp == expected) {
                        @memcpy(work_slots, thread_slots);
                        try epsilonClosure(
                            gpa,
                            prog,
                            next,
                            stack,
                            pc + 1,
                            work_slots,
                            bounds.subject,
                            next_pos,
                            poll,
                            &poll_rem,
                            &step_count,
                        );
                    };
                },
                .char_class => |cc| {
                    if (decoded) |d| if (types.rangesContain(prog.ranges[cc.start .. cc.start + cc.len], d.cp)) {
                        @memcpy(work_slots, thread_slots);
                        try epsilonClosure(
                            gpa,
                            prog,
                            next,
                            stack,
                            pc + 1,
                            work_slots,
                            bounds.subject,
                            next_pos,
                            poll,
                            &poll_rem,
                            &step_count,
                        );
                    };
                },
                .any_char => {
                    if (decoded != null) {
                        @memcpy(work_slots, thread_slots);
                        try epsilonClosure(
                            gpa,
                            prog,
                            next,
                            stack,
                            pc + 1,
                            work_slots,
                            bounds.subject,
                            next_pos,
                            poll,
                            &poll_rem,
                            &step_count,
                        );
                    }
                },
                .any_char_not_nl => {
                    if (decoded) |d| if (d.cp != '\n') {
                        @memcpy(work_slots, thread_slots);
                        try epsilonClosure(
                            gpa,
                            prog,
                            next,
                            stack,
                            pc + 1,
                            work_slots,
                            bounds.subject,
                            next_pos,
                            poll,
                            &poll_rem,
                            &step_count,
                        );
                    };
                },
                // Epsilon instructions are already resolved by `epsilonClosure`.
                .assert, .jmp, .split, .save => unreachable,
            }
        }

        if (at_end) break;

        // Swap `curr` and `next` and advance by one Unicode scalar value.
        std.mem.swap(ThreadList, curr, next);
        pos = next_pos;

        // If we already found a match and no higher-priority threads survived, stop now.
        if (best_matched and curr.dense.items.len == 0) break;
    }

    return best_matched;
}

/// Ported from `PikeVM::epsilon_closure` in
/// `regex-automata/src/nfa/thompson/pikevm.rs`.
///
/// Computes the epsilon closure from `start_pc` into `list` in exact
/// leftmost-first priority order, mutating `cur_slots` in place and restoring
/// them before returning. Uses `stack` preallocated to `M + 1` (zero capacity
/// checks in the hot loop).
inline fn epsilonClosure(
    gpa: std.mem.Allocator,
    prog: *const CompiledProgram,
    list: *ThreadList,
    stack: *std.ArrayList(FollowEpsilon),
    start_pc: u32,
    cur_slots: []usize,
    subject: []const u8,
    pos: usize,
    poll: ?PollHook,
    poll_rem: *u32,
    step_count: *u64,
) SearchError!void {
    stack.clearRetainingCapacity();
    stack.appendAssumeCapacity(.{ .explore = start_pc });
    while (stack.pop()) |frame| {
        switch (frame) {
            .restore_capture => |rc| {
                cur_slots[rc.slot] = rc.offset;
            },
            .explore => |sid| {
                try epsilonClosureExplore(
                    gpa,
                    prog,
                    list,
                    stack,
                    sid,
                    cur_slots,
                    subject,
                    pos,
                    poll,
                    poll_rem,
                    step_count,
                );
            },
        }
    }
}

/// Ported from `PikeVM::epsilon_closure_explore` in
/// `regex-automata/src/nfa/thompson/pikevm.rs`.
///
/// Tail-loops through single-successor epsilon transitions (`jmp`, `assert`,
/// `save`, and `split.first`) directly in a local register to avoid pushing
/// frames that would immediately be popped.
inline fn epsilonClosureExplore(
    gpa: std.mem.Allocator,
    prog: *const CompiledProgram,
    list: *ThreadList,
    stack: *std.ArrayList(FollowEpsilon),
    start_sid: u32,
    cur_slots: []usize,
    subject: []const u8,
    pos: usize,
    poll: ?PollHook,
    poll_rem: *u32,
    step_count: *u64,
) SearchError!void {
    var sid = start_sid;
    while (true) {
        if (list.visited[sid] == list.gen) return;
        list.visited[sid] = list.gen;

        step_count.* += 1;
        poll_rem.* -= 1;
        if (poll_rem.* == 0) {
            poll_rem.* = Limits.poll_interval;
            if (poll) |hook| try hook.check(hook.ctx);
        }

        switch (prog.insts[sid]) {
            .char, .char_class, .any_char, .any_char_not_nl, .match => {
                try list.appendThread(gpa, sid, cur_slots);
                return;
            },
            .jmp => |target| {
                sid = target;
            },
            .assert => |kind| {
                if (!types.evalAssert(kind, subject, pos)) return;
                sid = sid + 1;
            },
            .split => |sp| {
                stack.appendAssumeCapacity(.{ .explore = sp.second });
                sid = sp.first;
            },
            .save => |slot| {
                if (slot < cur_slots.len) {
                    stack.appendAssumeCapacity(.{ .restore_capture = .{
                        .slot = slot,
                        .offset = cur_slots[slot],
                    } });
                    cur_slots[slot] = pos;
                }
                sid = sid + 1;
            },
        }
    }
}

const DecodedUtf8 = struct {
    cp: u21,
    len: usize,
};

/// Strictly decode one UTF-8 scalar value at `s[pos..]`. Returns `null` for
/// invalid UTF-8 bytes, truncated sequences, overlong encodings, or surrogates
/// — matching `utf8_nfa.zig` and Rust's `regex::bytes::Regex` (unicode mode).
inline fn decodeUtf8Strict(s: []const u8, pos: usize) ?DecodedUtf8 {
    if (pos >= s.len) return null;
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b0) catch return null;
    if (pos + n > s.len) return null;
    const cp = std.unicode.utf8Decode(s[pos .. pos + n]) catch return null;
    return .{ .cp = cp, .len = n };
}

pub inline fn utf8StepLen(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return 0;
    if (s[pos] < 0x80) return 1;
    return if (decodeUtf8Strict(s, pos)) |d| d.len else 1;
}
