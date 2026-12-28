//! Pure, host-free regex types, limits, flags, and instruction representation.
//!
//! No `Vm`, no `std.Io`, wasm32-freestanding clean (doc 96 §1.3).

const std = @import("std");

/// Hard compile & match limits (doc 96 §1.3).
pub const Limits = struct {
    /// Maximum pattern source length in bytes.
    pub const max_pattern_bytes: usize = 64 * 1024;
    /// Maximum parenthesis / alternation nesting depth.
    pub const max_nesting_depth: u32 = 128;
    /// Maximum upper bound for `{n}` / `{n,}` / `{n,m}` quantifiers.
    pub const max_quantifier: u32 = 1000;
    /// Maximum compiled NFA instructions (`M`).
    pub const max_instructions: usize = 16_384;
    /// Maximum capturing groups (`C`, excluding group 0).
    pub const max_captures: u16 = 64;
    /// Maximum PikeVM capture-slot budget `M * (C + 1)`.
    pub const max_capture_budget: usize = 262_144;
    /// Maximum total character-class ranges in one compiled program.
    pub const max_ranges: usize = 65_536;
    /// Maximum fixed literal prefix length extracted for prefiltering.
    pub const max_literal_prefix: usize = 64;
    /// Default per-program transient lazy DFA cache budget (shared across fwd + rev).
    pub const default_dfa_cache_bytes: usize = 256 * 1024;
    /// Interrupt poll interval (NFA steps in PikeVM; input bytes in lazy DFA).
    pub const poll_interval: u32 = 4096;
};

/// Regex compilation flags (packed `u8` for deterministic wire/cache keys).
pub const Flags = packed struct(u8) {
    case_insensitive: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    _pad: u5 = 0,

    pub fn parse(s: []const u8) error{InvalidFlag}!Flags {
        var f: Flags = .{};
        for (s) |c| {
            switch (c) {
                'i' => f.case_insensitive = true,
                'm' => f.multiline = true,
                's' => f.dot_all = true,
                else => return error.InvalidFlag,
            }
        }
        return f;
    }

    pub fn toByte(self: Flags) u8 {
        return @bitCast(self);
    }

    pub fn fromByte(b: u8) error{InvalidFlag}!Flags {
        if (b & ~@as(u8, 0x07) != 0) return error.InvalidFlag;
        return @bitCast(b);
    }

    /// Canonical sorted flags string (e.g. `"im"`, `"ims"`, `""`).
    pub fn toCanonical(self: Flags, buf: *[3]u8) []const u8 {
        var n: usize = 0;
        if (self.case_insensitive) {
            buf[n] = 'i';
            n += 1;
        }
        if (self.multiline) {
            buf[n] = 'm';
            n += 1;
        }
        if (self.dot_all) {
            buf[n] = 's';
            n += 1;
        }
        return buf[0..n];
    }
};

/// Errors that `PollHook` can surface from inside long-running matches.
pub const PollError = error{
    Interrupted,
    DebugTerminated,
};

/// Host-free periodic interrupt hook checked every `Limits.poll_interval`
/// NFA steps (PikeVM) or input bytes (DFA).
pub const PollHook = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque) PollError!void,
};

/// Compilation errors (all catchable in mahina; never OOM-crash or stack-overflow).
pub const CompileError = error{
    OutOfMemory,
    PatternTooLong,
    SyntaxError,
    UnsupportedConstruct,
    NestingTooDeep,
    QuantifierTooLarge,
    ProgramTooLarge,
    TooManyCaptures,
    CaptureBudgetExceeded,
    DuplicateGroupName,
    InvalidGroupName,
    InvalidFlag,
};

/// Runtime search errors (OOM on scratch allocation or interrupt from `PollHook`).
pub const SearchError = PollError || error{OutOfMemory};

/// Diagnostic buffer carrying the exact compile error message and byte offset.
pub const CompileDiag = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,
    offset: usize = 0,

    pub fn message(self: *const CompileDiag) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *CompileDiag, offset: usize, comptime fmt: []const u8, args: anytype) void {
        self.offset = offset;
        const written = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            const prefix = "regex compile error";
            @memcpy(self.buf[0..prefix.len], prefix);
            break :blk self.buf[0..prefix.len];
        };
        self.len = written.len;
    }
};

/// Half-open byte span `[start, end)` inside the subject.
pub const Span = struct {
    start: usize,
    end: usize,
};

/// Inclusive Unicode scalar-value range `[lo, hi]` (never spans surrogates).
pub const Range = struct {
    lo: u21,
    hi: u21,
};

/// Zero-width assertion kinds.
pub const AssertKind = enum(u8) {
    start_text,
    end_text,
    start_line,
    end_line,
    word_boundary,
    not_word_boundary,
};

/// Thompson NFA bytecode instruction.
pub const Inst = union(enum(u8)) {
    /// Exact Unicode scalar value (case-sensitive).
    char: u21,
    /// Sorted, disjoint, surrogate-free scalar-value ranges in `Program.ranges`.
    char_class: struct { start: u32, len: u16 },
    /// Any Unicode scalar value (`.` under `s`).
    any_char: void,
    /// Any Unicode scalar value except `\n` (`.` without `s`).
    any_char_not_nl: void,
    /// Zero-width assertion evaluated against the full subject.
    assert: AssertKind,
    /// Unconditional jump.
    jmp: u32,
    /// Ordered priority split: `first` has strictly higher priority than `second`.
    split: struct { first: u32, second: u32 },
    /// Record current byte position in capture slot `slot` (`2*g` start, `2*g+1` end).
    save: u16,
    /// Accepting state.
    match: void,
};

/// Countable instrumentation counters for linear/quadratic step-bound tests (Rule #22).
pub const Stats = struct {
    nfa_steps: u64 = 0,
    dfa_bytes: u64 = 0,
    onepass_calls: u64 = 0,
    backtrack_calls: u64 = 0,
    pikevm_calls: u64 = 0,
};

/// ASCII `\w` predicate (`[A-Za-z0-9_]`), Q2 = A.
pub inline fn isAsciiWord(b: u8) bool {
    return (b >= 'a' and b <= 'z') or
        (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or
        b == '_';
}

/// Evaluate a zero-width assertion at byte offset `pos` against the FULL `subject`.
pub inline fn evalAssert(kind: AssertKind, subject: []const u8, pos: usize) bool {
    return switch (kind) {
        .start_text => pos == 0,
        .end_text => pos == subject.len,
        .start_line => pos == 0 or subject[pos - 1] == '\n',
        .end_line => pos == subject.len or subject[pos] == '\n',
        .word_boundary => blk: {
            const before = pos > 0 and isAsciiWord(subject[pos - 1]);
            const after = pos < subject.len and isAsciiWord(subject[pos]);
            break :blk before != after;
        },
        .not_word_boundary => blk: {
            const before = pos > 0 and isAsciiWord(subject[pos - 1]);
            const after = pos < subject.len and isAsciiWord(subject[pos]);
            break :blk before == after;
        },
    };
}

/// Binary search `cp` in sorted, disjoint `ranges`.
pub fn rangesContain(ranges: []const Range, cp: u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Normalize (sort, coalesce overlapping/adjacent, and strip surrogate gap) a list of ranges.
pub fn normalizeRanges(gpa: std.mem.Allocator, list: *std.ArrayList(Range)) error{OutOfMemory}!void {
    if (list.items.len == 0) return;

    // First split any range that straddles the surrogate range U+D800..U+DFFF.
    var i: usize = 0;
    while (i < list.items.len) {
        const r = list.items[i];
        if (r.lo > r.hi) {
            _ = list.swapRemove(i);
            continue;
        }
        if (r.lo <= 0xDFFF and r.hi >= 0xD800) {
            if (r.lo < 0xD800 and r.hi > 0xDFFF) {
                list.items[i] = .{ .lo = r.lo, .hi = 0xD7FF };
                try list.append(gpa, .{ .lo = 0xE000, .hi = r.hi });
                i += 1;
            } else if (r.lo < 0xD800) {
                list.items[i] = .{ .lo = r.lo, .hi = 0xD7FF };
                i += 1;
            } else if (r.hi > 0xDFFF) {
                list.items[i] = .{ .lo = 0xE000, .hi = r.hi };
                i += 1;
            } else {
                _ = list.swapRemove(i);
            }
        } else {
            i += 1;
        }
    }
    if (list.items.len <= 1) return;

    std.mem.sort(Range, list.items, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            if (a.lo != b.lo) return a.lo < b.lo;
            return a.hi < b.hi;
        }
    }.lessThan);

    var write: usize = 0;
    for (list.items[1..]) |r| {
        const cur = &list.items[write];
        // Merge if overlapping or immediately adjacent (avoiding merging across U+D7FF/U+E000).
        if (r.lo <= cur.hi or (cur.hi < 0x10FFFF and cur.hi + 1 == r.lo and cur.hi != 0xD7FF)) {
            if (r.hi > cur.hi) cur.hi = r.hi;
        } else {
            write += 1;
            list.items[write] = r;
        }
    }
    list.items.len = write + 1;
}

/// Complement a normalized (sorted, disjoint, surrogate-free) slice of ranges
/// over all Unicode scalar values `[0x0000..0xD7FF, 0xE000..0x10FFFF]`.
pub fn complementRanges(gpa: std.mem.Allocator, sorted: []const Range) error{OutOfMemory}!std.ArrayList(Range) {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(gpa);

    // Emit complement over each valid scalar interval separately.
    const intervals = [_]Range{
        .{ .lo = 0x0000, .hi = 0xD7FF },
        .{ .lo = 0xE000, .hi = 0x10FFFF },
    };
    for (intervals) |iv| {
        var cur: u32 = iv.lo;
        for (sorted) |r| {
            if (r.hi < iv.lo) continue;
            if (r.lo > iv.hi) break;
            if (r.lo > cur) {
                try out.append(gpa, .{ .lo = @intCast(cur), .hi = @intCast(r.lo - 1) });
            }
            cur = @as(u32, r.hi) + 1;
            if (cur > iv.hi) break;
        }
        if (cur <= iv.hi) {
            try out.append(gpa, .{ .lo = @intCast(cur), .hi = iv.hi });
        }
    }
    return out;
}
