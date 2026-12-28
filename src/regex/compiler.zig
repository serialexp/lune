//! Compiles a parsed regex AST into a ref-counted Thompson NFA `CompiledProgram`.
//!
//! Enforces `Limits.max_instructions` (16,384), `Limits.max_capture_budget`
//! (`M * (C + 1) <= 262,144`), and `Limits.max_ranges` (65,536). Computes a
//! deterministic `program_bytes` excluding any transient DFA cache (doc 96 §1.6).

const std = @import("std");
const types = @import("types.zig");
const parser = @import("parser.zig");
const dfa_mod = @import("dfa.zig");

const Node = parser.Node;
const Inst = types.Inst;
const Range = types.Range;
const Flags = types.Flags;
const Limits = types.Limits;
const CompileError = types.CompileError;
const CompileDiag = types.CompileDiag;

pub const CompiledProgram = struct {
    gpa: std.mem.Allocator,
    ref_count: usize,
    flags: Flags,
    insts: []Inst,
    ranges: []Range,
    group_count: u16,
    named_group_count: u16,
    /// Length `group_count`; `group_names[g - 1]` is the slice into `names_buf`
    /// for 1-based capture group `g`, or `null` if unnamed.
    group_names: []?[]const u8,
    names_buf: []u8,
    /// Fixed case-exact literal bytes that MUST appear at `match_start`.
    literal_prefix: []u8,
    /// True if every match must start at byte offset 0 (`\A` or non-multiline `^`).
    anchored_start: bool,
    /// True if `i` was enabled via top-level flags or any inline `(?i)` switch.
    uses_case_folding: bool,
    /// Deterministic byte count of the immutable compiled representation (excludes
    /// any transient DFA cache), used for GC pacing (`gc.stringUnits`).
    program_bytes: usize,
    /// Lazily built transient UTF-8 DFA + reusable scratch (never serialized,
    /// excluded from `program_bytes` and GC pacing).
    dfa: ?*dfa_mod.LazyDfa = null,
    /// Set if the lowered UTF-8 byte NFA exceeded `utf8_nfa.max_byte_insts`.
    dfa_disabled: bool = false,
    /// Per-program transient DFA cache cap (defaults to 256 KiB; overridable in tests).
    max_dfa_cache_bytes: usize = Limits.default_dfa_cache_bytes,

    pub fn retain(self: *CompiledProgram) void {
        self.ref_count += 1;
    }

    pub fn release(self: *CompiledProgram) void {
        if (std.debug.runtime_safety) std.debug.assert(self.ref_count > 0);
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            const gpa = self.gpa;
            if (self.dfa) |d| d.destroy();
            gpa.free(self.insts);
            gpa.free(self.ranges);
            gpa.free(self.group_names);
            gpa.free(self.names_buf);
            gpa.free(self.literal_prefix);
            gpa.destroy(self);
        }
    }

    /// Return or lazily create the transient `LazyDfa` for this program.
    /// Returns `null` if the byte NFA exceeded its cap (`dfa_disabled`).
    pub fn ensureDfa(self: *CompiledProgram) error{OutOfMemory}!?*dfa_mod.LazyDfa {
        if (self.dfa) |d| return d;
        if (self.dfa_disabled) return null;
        const d = dfa_mod.LazyDfa.create(self.gpa, self, self.max_dfa_cache_bytes) catch |e| switch (e) {
            error.ByteNfaTooLarge => {
                self.dfa_disabled = true;
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.dfa = d;
        return d;
    }

    /// Current transient DFA memory owned by this program (0 if unbuilt).
    pub fn transientDfaBytes(self: *const CompiledProgram) usize {
        return if (self.dfa) |d| d.transientBytes() else 0;
    }

    /// Release transient DFA transition tables while keeping compiled NFA intact.
    pub fn clearDfaCache(self: *CompiledProgram) void {
        if (self.dfa) |d| d.clearTransientTables();
    }

    /// Look up 1-based capture group index by name, or `null` if absent.
    pub fn findGroupByName(self: *const CompiledProgram, name: []const u8) ?u16 {
        for (self.group_names, 0..) |maybe_n, idx| {
            if (maybe_n) |n| {
                if (std.mem.eql(u8, n, name)) return @intCast(idx + 1);
            }
        }
        return null;
    }
};

pub fn compile(
    gpa: std.mem.Allocator,
    pattern: []const u8,
    flags: Flags,
    diag: ?*CompileDiag,
) CompileError!*CompiledProgram {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try parser.parse(arena, pattern, flags, diag);

    var c = Compiler{
        .gpa = gpa,
        .arena = arena,
        .insts = .empty,
        .ranges = .empty,
        .range_dedup = .empty,
        .diag = diag,
    };
    defer c.insts.deinit(gpa);
    defer c.ranges.deinit(gpa);

    // Group 0 open, pattern body, group 0 close, match.
    try c.emit(.{ .save = 0 });
    try c.compileNode(parsed.root);
    try c.emit(.{ .save = 1 });
    try c.emit(.match);

    // Check capture-slot budget M * (C + 1) <= max_capture_budget.
    const m = c.insts.items.len;
    const budget = m * (@as(usize, parsed.group_count) + 1);
    if (budget > Limits.max_capture_budget) {
        if (diag) |d| d.set(
            0,
            "compiled regex exceeds capture-slot budget ({d} * {d} = {d} > {d})",
            .{ m, parsed.group_count + 1, budget, Limits.max_capture_budget },
        );
        return error.CaptureBudgetExceeded;
    }

    // Extract fixed literal prefix and anchored_start property.
    var prefix_buf: [Limits.max_literal_prefix]u8 = undefined;
    var prefix_len: usize = 0;
    _ = extractLiteralPrefix(parsed.root, &prefix_buf, &prefix_len);
    const anchored_start = startsWithStartText(parsed.root);

    // Materialize owned slices on `gpa`.
    const insts = try c.insts.toOwnedSlice(gpa);
    errdefer gpa.free(insts);

    const ranges = try c.ranges.toOwnedSlice(gpa);
    errdefer gpa.free(ranges);

    // Pack group names into one contiguous buffer on `gpa`.
    var total_name_bytes: usize = 0;
    var named_count: u16 = 0;
    for (parsed.group_names) |maybe_n| {
        if (maybe_n) |n| {
            total_name_bytes += n.len;
            named_count += 1;
        }
    }
    const names_buf = try gpa.alloc(u8, total_name_bytes);
    errdefer gpa.free(names_buf);

    const group_names = try gpa.alloc(?[]const u8, parsed.group_names.len);
    errdefer gpa.free(group_names);

    var cursor: usize = 0;
    for (parsed.group_names, 0..) |maybe_n, idx| {
        if (maybe_n) |n| {
            @memcpy(names_buf[cursor .. cursor + n.len], n);
            group_names[idx] = names_buf[cursor .. cursor + n.len];
            cursor += n.len;
        } else {
            group_names[idx] = null;
        }
    }

    const literal_prefix = try gpa.dupe(u8, prefix_buf[0..prefix_len]);
    errdefer gpa.free(literal_prefix);

    const prog = try gpa.create(CompiledProgram);
    const program_bytes: usize = @sizeOf(CompiledProgram) +
        insts.len * @sizeOf(Inst) +
        ranges.len * @sizeOf(Range) +
        group_names.len * @sizeOf(?[]const u8) +
        names_buf.len +
        literal_prefix.len;

    prog.* = .{
        .gpa = gpa,
        .ref_count = 1,
        .flags = flags,
        .insts = insts,
        .ranges = ranges,
        .group_count = parsed.group_count,
        .named_group_count = named_count,
        .group_names = group_names,
        .names_buf = names_buf,
        .literal_prefix = literal_prefix,
        .anchored_start = anchored_start,
        .uses_case_folding = parsed.uses_case_folding,
        .program_bytes = program_bytes,
    };
    return prog;
}

const RangeRef = struct { start: u32, len: u16 };

const Compiler = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    insts: std.ArrayList(Inst),
    ranges: std.ArrayList(Range),
    /// Deduplicates arena `char_class` slice pointers across `{n,m}` repetitions.
    range_dedup: std.AutoHashMapUnmanaged(SliceKey, RangeRef),
    diag: ?*CompileDiag,

    const SliceKey = struct { ptr: usize, len: usize };

    fn emit(self: *Compiler, inst: Inst) CompileError!void {
        if (self.insts.items.len >= Limits.max_instructions) {
            if (self.diag) |d| d.set(0, "compiled regex exceeds limit of {d} NFA instructions", .{Limits.max_instructions});
            return error.ProgramTooLarge;
        }
        try self.insts.append(self.gpa, inst);
    }

    fn here(self: *const Compiler) u32 {
        return @intCast(self.insts.items.len);
    }

    fn internRanges(self: *Compiler, slice: []const Range) CompileError!RangeRef {
        const key: SliceKey = .{ .ptr = @intFromPtr(slice.ptr), .len = slice.len };
        if (slice.len > 0) {
            if (self.range_dedup.get(key)) |ref| {
                if (ref.len == slice.len) {
                    const existing = self.ranges.items[ref.start .. ref.start + ref.len];
                    if (std.mem.eql(u8, std.mem.sliceAsBytes(existing), std.mem.sliceAsBytes(slice))) {
                        return ref;
                    }
                }
            }
        }
        if (self.ranges.items.len + slice.len > Limits.max_ranges or slice.len > std.math.maxInt(u16)) {
            if (self.diag) |d| d.set(0, "compiled regex exceeds character-class range limit ({d})", .{Limits.max_ranges});
            return error.ProgramTooLarge;
        }
        const start: u32 = @intCast(self.ranges.items.len);
        try self.ranges.appendSlice(self.gpa, slice);
        const ref = RangeRef{ .start = start, .len = @intCast(slice.len) };
        if (slice.len > 0) {
            try self.range_dedup.put(self.arena, key, ref);
        }
        return ref;
    }

    fn compileNode(self: *Compiler, node: *const Node) CompileError!void {
        switch (node.*) {
            .empty => {},
            .char => |cp| try self.emit(.{ .char = cp }),
            .char_class => |rs| {
                const ref = try self.internRanges(rs);
                try self.emit(.{ .char_class = .{ .start = ref.start, .len = ref.len } });
            },
            .any_char => try self.emit(.any_char),
            .any_char_not_nl => try self.emit(.any_char_not_nl),
            .assert => |a| try self.emit(.{ .assert = a }),
            .concat => |items| {
                for (items) |child| {
                    try self.compileNode(child);
                }
            },
            .capture => |cap| {
                try self.emit(.{ .save = cap.index * 2 });
                try self.compileNode(cap.child);
                try self.emit(.{ .save = cap.index * 2 + 1 });
            },
            .alt => |branches| {
                if (branches.len == 0) return;
                if (branches.len == 1) {
                    try self.compileNode(branches[0]);
                    return;
                }
                var jmps: std.ArrayList(u32) = .empty;
                for (branches[0 .. branches.len - 1]) |branch| {
                    const split_pc = self.here();
                    try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                    const b_start = self.here();
                    try self.compileNode(branch);
                    const jmp_pc = self.here();
                    try self.emit(.{ .jmp = 0 });
                    try jmps.append(self.arena, jmp_pc);
                    const next_pc = self.here();
                    self.insts.items[split_pc] = .{ .split = .{ .first = b_start, .second = next_pc } };
                }
                try self.compileNode(branches[branches.len - 1]);
                const end_pc = self.here();
                for (jmps.items) |jpc| {
                    self.insts.items[jpc] = .{ .jmp = end_pc };
                }
            },
            .repeat => |rep| {
                try self.compileRepeat(rep.child, rep.min, rep.max, rep.greedy);
            },
        }
    }

    fn compileRepeat(
        self: *Compiler,
        child: *const Node,
        min: u32,
        max: ?u32,
        greedy: bool,
    ) CompileError!void {
        if (max) |hi| {
            // Bounded: `min` required copies, then `hi - min` optional copies
            // sharing a single exit (`c_bounded` in `regex-automata`).
            var i: u32 = 0;
            while (i < min) : (i += 1) {
                try self.compileNode(child);
            }
            if (min == hi) return;
            var splits: std.ArrayList(struct { split_pc: u32, body_pc: u32 }) = .empty;
            defer splits.deinit(self.gpa);
            var j: u32 = min;
            while (j < hi) : (j += 1) {
                const split_pc = self.here();
                try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                const body_pc = self.here();
                try splits.append(self.gpa, .{ .split_pc = split_pc, .body_pc = body_pc });
                try self.compileNode(child);
            }
            const after_pc = self.here();
            for (splits.items) |sp| {
                self.insts.items[sp.split_pc] = if (greedy)
                    .{ .split = .{ .first = sp.body_pc, .second = after_pc } }
                else
                    .{ .split = .{ .first = after_pc, .second = sp.body_pc } };
            }
        } else {
            // Unbounded: `{min,}` (`c_at_least` in `regex-automata`).
            if (min == 0) {
                if (!canMatchEmpty(child)) {
                    // Body always consumes >= 1 byte: compact single-split loop.
                    const loop_pc = self.here();
                    try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                    const body_pc = self.here();
                    try self.compileNode(child);
                    try self.emit(.{ .jmp = loop_pc });
                    const after_pc = self.here();
                    self.insts.items[loop_pc] = if (greedy)
                        .{ .split = .{ .first = body_pc, .second = after_pc } }
                    else
                        .{ .split = .{ .first = after_pc, .second = body_pc } };
                } else {
                    // Body can match empty: compile `x*` as `(x+)?` / `x*?` as `(x+?)??`
                    // so an empty match inside `x` still visits capture saves and
                    // preserves Rust/leftmost-first semantics (rust-lang/regex#779).
                    const q_pc = self.here();
                    try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                    const body_pc = self.here();
                    try self.compileNode(child);
                    const plus_pc = self.here();
                    try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                    const after_pc = self.here();
                    self.insts.items[q_pc] = if (greedy)
                        .{ .split = .{ .first = body_pc, .second = after_pc } }
                    else
                        .{ .split = .{ .first = after_pc, .second = body_pc } };
                    self.insts.items[plus_pc] = if (greedy)
                        .{ .split = .{ .first = body_pc, .second = after_pc } }
                    else
                        .{ .split = .{ .first = after_pc, .second = body_pc } };
                }
            } else {
                // `(min - 1)` required copies followed by `child+` / `child+?`.
                var i: u32 = 0;
                while (i + 1 < min) : (i += 1) {
                    try self.compileNode(child);
                }
                const body_pc = self.here();
                try self.compileNode(child);
                const split_pc = self.here();
                try self.emit(.{ .split = .{ .first = 0, .second = 0 } });
                const after_pc = self.here();
                self.insts.items[split_pc] = if (greedy)
                    .{ .split = .{ .first = body_pc, .second = after_pc } }
                else
                    .{ .split = .{ .first = after_pc, .second = body_pc } };
            }
        }
    }
};

/// Returns true when `node` can match the empty string (i.e. its minimum match
/// length is 0). Conservative on unknown/empty constructs: returning true
/// selects the general `(x+)?` lowering, which is always semantically exact.
fn canMatchEmpty(node: *const Node) bool {
    return switch (node.*) {
        .empty, .assert => true,
        .char, .any_char, .any_char_not_nl, .char_class => false,
        .capture => |cap| canMatchEmpty(cap.child),
        .concat => |items| blk: {
            for (items) |child| {
                if (!canMatchEmpty(child)) break :blk false;
            }
            break :blk true;
        },
        .alt => |items| blk: {
            for (items) |child| {
                if (canMatchEmpty(child)) break :blk true;
            }
            break :blk false;
        },
        .repeat => |rep| rep.min == 0 or canMatchEmpty(rep.child),
    };
}

/// Returns true if extraction may continue past `node` (i.e. `node` was fully
/// consumed as exact leading literal bytes or zero-width assertions).
fn extractLiteralPrefix(node: *const Node, buf: *[Limits.max_literal_prefix]u8, len: *usize) bool {
    switch (node.*) {
        .empty, .assert => return true,
        .char => |cp| {
            var tmp: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &tmp) catch return false;
            if (len.* + n > buf.len) return false;
            @memcpy(buf[len.* .. len.* + n], tmp[0..n]);
            len.* += n;
            return true;
        },
        .capture => |cap| return extractLiteralPrefix(cap.child, buf, len),
        .concat => |items| {
            for (items) |child| {
                if (!extractLiteralPrefix(child, buf, len)) return false;
            }
            return true;
        },
        .repeat => |rep| {
            if (rep.min == 0) return false;
            // Only extract guaranteed leading copies; if max != min, stop after min copies.
            var i: u32 = 0;
            while (i < rep.min) : (i += 1) {
                if (!extractLiteralPrefix(rep.child, buf, len)) return false;
            }
            return rep.max != null and rep.max.? == rep.min;
        },
        .char_class, .any_char, .any_char_not_nl, .alt => return false,
    }
}

fn startsWithStartText(node: *const Node) bool {
    return switch (node.*) {
        .assert => |a| a == .start_text,
        .capture => |cap| startsWithStartText(cap.child),
        .concat => |items| if (items.len > 0) startsWithStartText(items[0]) else false,
        .alt => |branches| blk: {
            if (branches.len == 0) break :blk false;
            for (branches) |b| {
                if (!startsWithStartText(b)) break :blk false;
            }
            break :blk true;
        },
        .repeat => |rep| rep.min > 0 and startsWithStartText(rep.child),
        else => false,
    };
}
