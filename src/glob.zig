//! Pure, polynomial-time (`O(|pat| · |text|)` worst-case) glob matcher for `fs.glob` (doc 93 §2.2, §6.4).
//!
//! Supported syntax (`literal_separator` — wildcards never cross `/`):
//! - `*`          — any sequence of code points except `/`
//! - `?`          — any single UTF-8 code point except `/`
//! - `**`         — zero or more path segments (must occupy an entire segment)
//! - `[abc]`, `[a-z]`, `[!a-z]` — character class (never matches `/`)
//! - `{a,b,c}`    — single-level brace alternation (max 64 expanded branches;
//!                  nested braces rejected)
//!
//! Zero OS / `std.Io` imports — `wasm32-freestanding` clean (Rule Z-2).
//! Both segment-level (`**`) and intra-segment (`*`) matching use the
//! two-pointer iterative algorithm (Krauss / Cox) with zero recursion and zero
//! heap allocations during `match`: worst-case `O(|pat| · |text|)` (bounded in
//! practice by `max_pattern_bytes = 4096` and OS filename/path lengths), never
//! exponential on pathological patterns like `a*a*a*...*b` or `*a^n b`.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const max_pattern_bytes: usize = 4096;
pub const max_brace_alternatives: usize = 64;

pub const CompileError = error{
    PatternTooLong,
    InvalidUtf8,
    EmbeddedNul,
    NestedBraces,
    UnmatchedBrace,
    TooManyAlternatives,
    InvalidCharClass,
    InvalidGlobstar,
    OutOfMemory,
};

pub fn errorMessage(err: CompileError) []const u8 {
    return switch (err) {
        error.PatternTooLong => "glob pattern exceeds 4096 bytes",
        error.InvalidUtf8 => "glob pattern is not valid UTF-8",
        error.EmbeddedNul => "glob pattern contains a NUL byte",
        error.NestedBraces => "nested braces are not supported in glob pattern",
        error.UnmatchedBrace => "unmatched brace in glob pattern",
        error.TooManyAlternatives => "glob pattern exceeds 64 brace alternatives",
        error.InvalidCharClass => "invalid character class in glob pattern",
        error.InvalidGlobstar => "'**' must occupy an entire path segment",
        error.OutOfMemory => "out of memory",
    };
}

const Segment = struct {
    off: u32,
    len: u32,
    is_globstar: bool,
    is_literal: bool,
};

const Branch = struct {
    seg_start: u32,
    seg_len: u32,
};

pub const LiteralPrefix = struct {
    /// Directory prefix relative to `root` using `/` separators (e.g. `"tools/fuzz"`),
    /// or `""` when no common literal directory prefix exists.
    path: []const u8,
    /// Number of path segments in `path`.
    depth: u16,
};

pub const Pattern = struct {
    gpa: Allocator,
    buf: []u8,
    segs: []Segment,
    branches: []Branch,
    /// Common leading literal directory segments across all branches (strictly
    /// before the last segment of every branch, never `.` or `..`).
    prefix_buf: []u8,
    prefix_segs: u16,
    /// Byte length of the portion of `prefix_buf` before the first `.`-prefixed
    /// segment (used when `skip_hidden = true` so hidden directories are not
    /// entered directly via the prefix optimization).
    non_hidden_prefix_len: usize,
    non_hidden_prefix_segs: u16,
    /// Maximum path depth any branch can match, or `null` if any branch contains `**`.
    static_max_depth: ?u16,

    pub fn deinit(self: *Pattern) void {
        self.gpa.free(self.buf);
        self.gpa.free(self.segs);
        self.gpa.free(self.branches);
        self.gpa.free(self.prefix_buf);
        self.* = undefined;
    }

    pub fn literalPrefix(self: *const Pattern, skip_hidden: bool) LiteralPrefix {
        if (skip_hidden) {
            return .{
                .path = self.prefix_buf[0..self.non_hidden_prefix_len],
                .depth = self.non_hidden_prefix_segs,
            };
        }
        return .{
            .path = self.prefix_buf,
            .depth = self.prefix_segs,
        };
    }

    /// Match a `/`-separated relative path (without leading `./`) against this
    /// compiled glob pattern. Zero allocations.
    pub fn match(self: *const Pattern, rel_path: []const u8) bool {
        return self.matchWithSteps(rel_path, null);
    }

    /// Like `match`, optionally accumulating the number of inner-loop steps into
    /// `steps` for bounded-work verification tests (Rule #22).
    pub fn matchWithSteps(self: *const Pattern, rel_path: []const u8, steps: ?*usize) bool {
        if (rel_path.len == 0 or self.branches.len == 0) return false;
        for (self.branches) |b| {
            const bsegs = self.segs[b.seg_start..][0..b.seg_len];
            if (matchBranch(self.buf, bsegs, rel_path, steps)) return true;
        }
        return false;
    }
};

const BraceSpan = struct {
    start: usize, // index of '{'
    end: usize, // index of '}'
    alt_start: usize, // index in `alts`
    alt_count: usize,
};

const AltSlice = struct {
    start: usize,
    len: usize,
};

fn stripLeadingDotSlash(s: []const u8) []const u8 {
    var cur = s;
    while (std.mem.startsWith(u8, cur, "./")) {
        cur = cur[2..];
    }
    return cur;
}

/// Compile a glob pattern into an allocation-free matcher with precomputed
/// literal prefix and static depth bound.
pub fn compile(gpa: Allocator, raw: []const u8) CompileError!Pattern {
    if (raw.len > max_pattern_bytes) return error.PatternTooLong;
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.EmbeddedNul;
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;

    const pat = stripLeadingDotSlash(raw);

    // 1. Find top-level `{a,b,c}` brace groups (ignoring braces inside `[...]`).
    var groups: std.ArrayList(BraceSpan) = .empty;
    defer groups.deinit(gpa);
    var alts: std.ArrayList(AltSlice) = .empty;
    defer alts.deinit(gpa);

    var total_branches: usize = 1;
    var in_class = false;
    var class_start: usize = 0;
    var in_brace = false;
    var brace_start: usize = 0;
    var cur_alt_start: usize = 0;
    var group_alt_start: usize = 0;
    var group_alt_count: usize = 0;

    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        const c = pat[i];
        if (in_class) {
            if (c == ']') {
                // Check non-empty (`[]` or `[!]` are invalid; closed immediately).
                const inner = pat[class_start + 1 .. i];
                if (inner.len == 0 or (inner.len == 1 and inner[0] == '!')) {
                    return error.InvalidCharClass;
                }
                in_class = false;
            }
            continue;
        }
        switch (c) {
            '[' => {
                in_class = true;
                class_start = i;
            },
            '{' => {
                if (in_brace) return error.NestedBraces;
                in_brace = true;
                brace_start = i;
                cur_alt_start = i + 1;
                group_alt_start = alts.items.len;
                group_alt_count = 0;
            },
            ',' => {
                if (in_brace) {
                    group_alt_count += 1;
                    if (group_alt_count >= max_brace_alternatives) return error.TooManyAlternatives;
                    try alts.append(gpa, .{ .start = cur_alt_start, .len = i - cur_alt_start });
                    cur_alt_start = i + 1;
                }
            },
            '}' => {
                if (!in_brace) return error.UnmatchedBrace;
                group_alt_count += 1;
                if (group_alt_count > max_brace_alternatives) return error.TooManyAlternatives;
                try alts.append(gpa, .{ .start = cur_alt_start, .len = i - cur_alt_start });
                try groups.append(gpa, .{
                    .start = brace_start,
                    .end = i,
                    .alt_start = group_alt_start,
                    .alt_count = group_alt_count,
                });
                const prod = @mulWithOverflow(total_branches, group_alt_count);
                if (prod[1] != 0 or prod[0] > max_brace_alternatives) return error.TooManyAlternatives;
                total_branches = prod[0];
                in_brace = false;
            },
            else => {},
        }
    }
    if (in_class) return error.InvalidCharClass;
    if (in_brace) return error.UnmatchedBrace;

    // 2. Expand Cartesian product of brace groups into a flat byte buffer and
    //    parse/validate each expanded branch into segments.
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var segs: std.ArrayList(Segment) = .empty;
    errdefer segs.deinit(gpa);
    var branches: std.ArrayList(Branch) = .empty;
    errdefer branches.deinit(gpa);

    if (pat.len > 0) {
        const choice = try gpa.alloc(usize, groups.items.len);
        defer gpa.free(choice);
        @memset(choice, 0);

        var branch_tmp: std.ArrayList(u8) = .empty;
        defer branch_tmp.deinit(gpa);

        var b_idx: usize = 0;
        while (b_idx < total_branches) : (b_idx += 1) {
            branch_tmp.clearRetainingCapacity();
            var pos: usize = 0;
            for (groups.items, 0..) |g, gi| {
                try branch_tmp.appendSlice(gpa, pat[pos..g.start]);
                const alt = alts.items[g.alt_start + choice[gi]];
                try branch_tmp.appendSlice(gpa, pat[alt.start..][0..alt.len]);
                pos = g.end + 1;
            }
            try branch_tmp.appendSlice(gpa, pat[pos..]);

            const expanded = stripLeadingDotSlash(branch_tmp.items);
            if (expanded.len > 0) {
                const seg_start: u32 = @intCast(segs.items.len);
                var seg_it = std.mem.splitScalar(u8, expanded, '/');
                while (seg_it.next()) |seg_raw| {
                    const v = try validateSegment(seg_raw);
                    // Collapse consecutive `**` segments into one.
                    if (v.is_globstar and segs.items.len > seg_start and segs.items[segs.items.len - 1].is_globstar) {
                        continue;
                    }
                    const off: u32 = @intCast(buf.items.len);
                    try buf.appendSlice(gpa, seg_raw);
                    try segs.append(gpa, .{
                        .off = off,
                        .len = @intCast(seg_raw.len),
                        .is_globstar = v.is_globstar,
                        .is_literal = v.is_literal,
                    });
                }
                const seg_len: u32 = @intCast(segs.items.len - seg_start);
                if (seg_len > 0) {
                    try branches.append(gpa, .{ .seg_start = seg_start, .seg_len = seg_len });
                }
            }

            // Increment mixed-radix odometer for next brace combination.
            var gi: usize = groups.items.len;
            while (gi > 0) {
                gi -= 1;
                choice[gi] += 1;
                if (choice[gi] < groups.items[gi].alt_count) break;
                choice[gi] = 0;
            }
        }
    }

    // 3. Compute static max depth (null if any branch contains `**`).
    var static_max_depth: ?u16 = 0;
    if (branches.items.len > 0) {
        var max_d: u16 = 0;
        var has_globstar = false;
        for (branches.items) |b| {
            const bsegs = segs.items[b.seg_start..][0..b.seg_len];
            for (bsegs) |s| {
                if (s.is_globstar) {
                    has_globstar = true;
                    break;
                }
            }
            if (has_globstar) break;
            const d: u16 = std.math.cast(u16, b.seg_len) orelse std.math.maxInt(u16);
            if (d > max_d) max_d = d;
        }
        static_max_depth = if (has_globstar) null else max_d;
    }

    // 4. Compute longest common literal directory prefix across all branches
    //    (strictly before the last segment so a file target like `foo/bar` walks
    //    `foo` rather than trying `openDir("foo/bar")`).
    var prefix_segs: u16 = 0;
    var prefix_buf: std.ArrayList(u8) = .empty;
    errdefer prefix_buf.deinit(gpa);
    var non_hidden_prefix_len: usize = 0;
    var non_hidden_prefix_segs: u16 = 0;

    if (branches.items.len > 0) {
        var min_dir_segs: usize = std.math.maxInt(usize);
        for (branches.items) |b| {
            const dir_segs = if (b.seg_len > 0) b.seg_len - 1 else 0;
            if (dir_segs < min_dir_segs) min_dir_segs = dir_segs;
        }
        // Cap prefix depth below the default built-in depth ceiling.
        if (min_dir_segs > 200) min_dir_segs = 200;

        var seen_hidden = false;
        var k: usize = 0;
        while (k < min_dir_segs) : (k += 1) {
            const s0 = segs.items[branches.items[0].seg_start + k];
            if (!s0.is_literal) break;
            const t0 = buf.items[s0.off..][0..s0.len];
            if (t0.len == 0 or std.mem.eql(u8, t0, ".") or std.mem.eql(u8, t0, "..") or
                std.mem.indexOfAny(u8, t0, ":\\") != null) break;

            var all_same = true;
            for (branches.items[1..]) |b| {
                const sb = segs.items[b.seg_start + k];
                if (!sb.is_literal or !std.mem.eql(u8, buf.items[sb.off..][0..sb.len], t0)) {
                    all_same = false;
                    break;
                }
            }
            if (!all_same) break;

            if (t0[0] == '.') seen_hidden = true;
            if (prefix_buf.items.len > 0) try prefix_buf.append(gpa, '/');
            try prefix_buf.appendSlice(gpa, t0);
            prefix_segs += 1;
            if (!seen_hidden) {
                non_hidden_prefix_len = prefix_buf.items.len;
                non_hidden_prefix_segs = prefix_segs;
            }
        }
    }

    const out_buf = try buf.toOwnedSlice(gpa);
    errdefer gpa.free(out_buf);
    const out_segs = try segs.toOwnedSlice(gpa);
    errdefer gpa.free(out_segs);
    const out_branches = try branches.toOwnedSlice(gpa);
    errdefer gpa.free(out_branches);
    const out_prefix = try prefix_buf.toOwnedSlice(gpa);
    errdefer gpa.free(out_prefix);

    return .{
        .gpa = gpa,
        .buf = out_buf,
        .segs = out_segs,
        .branches = out_branches,
        .prefix_buf = out_prefix,
        .prefix_segs = prefix_segs,
        .non_hidden_prefix_len = non_hidden_prefix_len,
        .non_hidden_prefix_segs = non_hidden_prefix_segs,
        .static_max_depth = static_max_depth,
    };
}

const SegCheck = struct {
    is_globstar: bool,
    is_literal: bool,
};

fn validateSegment(seg: []const u8) CompileError!SegCheck {
    if (std.mem.eql(u8, seg, "**")) {
        return .{ .is_globstar = true, .is_literal = false };
    }
    var is_literal = true;
    var i: usize = 0;
    while (i < seg.len) {
        const c = seg[i];
        if (c == '*') {
            if (i + 1 < seg.len and seg[i + 1] == '*') return error.InvalidGlobstar;
            is_literal = false;
            i += 1;
        } else if (c == '?') {
            is_literal = false;
            i += 1;
        } else if (c == '[') {
            is_literal = false;
            i = try validateCharClass(seg, i);
        } else {
            const clen = std.unicode.utf8ByteSequenceLength(c) catch return error.InvalidUtf8;
            i += clen;
        }
    }
    return .{ .is_globstar = false, .is_literal = is_literal };
}

/// Validate `[...]` starting at `seg[start] == '['` and return index just past `']'`.
fn validateCharClass(seg: []const u8, start: usize) CompileError!usize {
    var i = start + 1;
    if (i < seg.len and seg[i] == '!') i += 1;
    const body_start = i;
    var count: usize = 0;
    while (i < seg.len and seg[i] != ']') {
        const cp1 = decodeAt(seg, &i);
        count += 1;
        if (i + 1 < seg.len and seg[i] == '-' and seg[i + 1] != ']') {
            i += 1; // skip '-'
            const cp2 = decodeAt(seg, &i);
            if (cp1 > cp2) return error.InvalidCharClass;
        }
    }
    if (i >= seg.len or seg[i] != ']' or i == body_start or count == 0) {
        return error.InvalidCharClass;
    }
    return i + 1;
}

inline fn decodeAt(s: []const u8, pos: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(s[pos.*]) catch unreachable;
    const cp = std.unicode.utf8Decode(s[pos.*..][0..len]) catch unreachable;
    pos.* += len;
    return cp;
}

/// Extract the `/`-delimited segment starting at `byte_pos` in `rel_path`, and
/// return its slice plus the byte offset of the next segment (or `rel_path.len + 1`
/// when this was the final segment).
inline fn nextPathSeg(rel_path: []const u8, byte_pos: usize) struct { seg: []const u8, next_pos: usize } {
    const rem = rel_path[byte_pos..];
    if (std.mem.indexOfScalar(u8, rem, '/')) |slash| {
        return .{ .seg = rem[0..slash], .next_pos = byte_pos + slash + 1 };
    }
    return .{ .seg = rem, .next_pos = rel_path.len + 1 };
}

/// Iterative two-pointer segment matcher over `**`.
fn matchBranch(buf: []const u8, bsegs: []const Segment, rel_path: []const u8, steps: ?*usize) bool {
    var si: usize = 0;
    var ti_pos: usize = 0; // byte offset in `rel_path`; `> rel_path.len` means exhausted
    var dstar_si: ?usize = null;
    var dstar_ti_pos: usize = 0;

    while (ti_pos <= rel_path.len) {
        if (steps) |st| st.* += 1;
        if (si < bsegs.len and bsegs[si].is_globstar) {
            dstar_si = si + 1;
            dstar_ti_pos = ti_pos;
            si += 1;
            continue;
        }
        const cur = nextPathSeg(rel_path, ti_pos);
        if (si < bsegs.len) {
            const pat_seg = buf[bsegs[si].off..][0..bsegs[si].len];
            if (matchSegment(pat_seg, cur.seg, steps)) {
                si += 1;
                ti_pos = cur.next_pos;
                continue;
            }
        }
        if (dstar_si) |ds| {
            // Advance the `**` match by one path segment.
            const adv = nextPathSeg(rel_path, dstar_ti_pos);
            dstar_ti_pos = adv.next_pos;
            ti_pos = dstar_ti_pos;
            si = ds;
            continue;
        }
        return false;
    }

    return si == bsegs.len;
}

/// Iterative two-pointer intra-segment matcher over `*`, `?`, `[...]`, and UTF-8
/// literals (Krauss / Cox algorithm — zero recursion, no exponential blowup).
fn matchSegment(pat: []const u8, text: []const u8, steps: ?*usize) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (steps) |st| st.* += 1;
        if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi + 1;
            star_ti = ti;
            pi += 1;
            continue;
        }
        if (pi < pat.len) {
            var next_ti = ti;
            const cp = decodeAt(text, &next_ti);
            if (pat[pi] == '?') {
                pi += 1;
                ti = next_ti;
                continue;
            }
            if (pat[pi] == '[') {
                const cc = matchCharClass(pat, pi, cp);
                if (cc.matched) {
                    pi = cc.next_pi;
                    ti = next_ti;
                    continue;
                }
            } else {
                var next_pi = pi;
                const pcp = decodeAt(pat, &next_pi);
                if (pcp == cp) {
                    pi = next_pi;
                    ti = next_ti;
                    continue;
                }
            }
        }
        if (star_pi) |sp| {
            // Advance `*` by one UTF-8 code point in `text`.
            _ = decodeAt(text, &star_ti);
            ti = star_ti;
            pi = sp;
            continue;
        }
        return false;
    }

    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

fn matchCharClass(pat: []const u8, start: usize, cp: u21) struct { matched: bool, next_pi: usize } {
    var i = start + 1;
    var negated = false;
    if (i < pat.len and pat[i] == '!') {
        negated = true;
        i += 1;
    }
    var found = false;
    while (i < pat.len and pat[i] != ']') {
        const cp1 = decodeAt(pat, &i);
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            i += 1; // skip '-'
            const cp2 = decodeAt(pat, &i);
            if (cp >= cp1 and cp <= cp2) found = true;
        } else {
            if (cp == cp1) found = true;
        }
    }
    // `validateCharClass` guarantees `pat[i] == ']'`.
    const matched = (cp != '/') and (if (negated) !found else found);
    return .{ .matched = matched, .next_pi = i + 1 };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "doc 93: glob basic wildcards, ?, char classes, UTF-8, and leading ./ strip" {
    const gpa = testing.allocator;

    var p1 = try compile(gpa, "./tools/fuzz/*.mah");
    defer p1.deinit();
    try testing.expectEqualStrings("tools/fuzz", p1.literalPrefix(false).path);
    try testing.expectEqual(@as(u16, 2), p1.literalPrefix(false).depth);
    try testing.expectEqual(@as(?u16, 3), p1.static_max_depth);
    try testing.expect(p1.match("tools/fuzz/configs.mah"));
    try testing.expect(!p1.match("tools/fuzz/sub/configs.mah"));
    try testing.expect(!p1.match("tools/fuzz/configs.lua"));

    // `?` matches one UTF-8 code point, never `/`.
    var p2 = try compile(gpa, "dir/?");
    defer p2.deinit();
    try testing.expect(p2.match("dir/a"));
    try testing.expect(p2.match("dir/é"));
    try testing.expect(p2.match("dir/🦀"));
    try testing.expect(!p2.match("dir/ab"));
    try testing.expect(!p2.match("dir/a/b"));

    // Character classes `[abc]`, `[a-z]`, `[!a-z]` and never matching `/`.
    var p3 = try compile(gpa, "f[0-9][!a-z].txt");
    defer p3.deinit();
    try testing.expect(p3.match("f3X.txt"));
    try testing.expect(p3.match("f9_.txt"));
    try testing.expect(!p3.match("f3a.txt"));
    try testing.expect(!p3.match("faX.txt"));
    try testing.expect(!p3.match("f3/.txt"));
}

test "doc 93: glob ** leading, middle, trailing, and brace alternation" {
    const gpa = testing.allocator;

    var p_lead = try compile(gpa, "**/*.mah");
    defer p_lead.deinit();
    try testing.expectEqualStrings("", p_lead.literalPrefix(false).path);
    try testing.expectEqual(@as(?u16, null), p_lead.static_max_depth);
    try testing.expect(p_lead.match("top.mah"));
    try testing.expect(p_lead.match("a/b/c.mah"));
    try testing.expect(!p_lead.match("a/b/c.lua"));

    var p_mid = try compile(gpa, "a/**/b");
    defer p_mid.deinit();
    try testing.expectEqualStrings("a", p_mid.literalPrefix(false).path);
    try testing.expect(p_mid.match("a/b"));
    try testing.expect(p_mid.match("a/x/b"));
    try testing.expect(p_mid.match("a/b/c/b"));
    try testing.expect(!p_mid.match("a/b/c"));

    var p_trail = try compile(gpa, "a/**");
    defer p_trail.deinit();
    try testing.expectEqualStrings("a", p_trail.literalPrefix(false).path);
    try testing.expect(p_trail.match("a/x"));
    try testing.expect(p_trail.match("a/x/y/z"));
    try testing.expect(!p_trail.match("a"));

    var p_brace = try compile(gpa, "bench/**/*.{mah,lua}");
    defer p_brace.deinit();
    try testing.expectEqualStrings("bench", p_brace.literalPrefix(false).path);
    try testing.expect(p_brace.match("bench/run.mah"));
    try testing.expect(p_brace.match("bench/sub/deep/test.lua"));
    try testing.expect(!p_brace.match("bench/run.zig"));

    // Hidden prefix handling: skipped when `skip_hidden = true`, kept when `false`.
    var p_hid = try compile(gpa, "a/.hidden/sub/*.mah");
    defer p_hid.deinit();
    try testing.expectEqualStrings("a/.hidden/sub", p_hid.literalPrefix(false).path);
    try testing.expectEqual(@as(u16, 3), p_hid.literalPrefix(false).depth);
    try testing.expectEqualStrings("a", p_hid.literalPrefix(true).path);
    try testing.expectEqual(@as(u16, 1), p_hid.literalPrefix(true).depth);
}

test "doc 93: glob rejects invalid syntax and limits" {
    const gpa = testing.allocator;
    try testing.expectError(error.NestedBraces, compile(gpa, "{a,{b,c}}"));
    try testing.expectError(error.UnmatchedBrace, compile(gpa, "{a,b"));
    try testing.expectError(error.UnmatchedBrace, compile(gpa, "a,b}"));
    try testing.expectError(error.InvalidCharClass, compile(gpa, "[]"));
    try testing.expectError(error.InvalidCharClass, compile(gpa, "[!]"));
    try testing.expectError(error.InvalidCharClass, compile(gpa, "[a-z"));
    try testing.expectError(error.InvalidCharClass, compile(gpa, "[z-a]"));
    try testing.expectError(error.InvalidGlobstar, compile(gpa, "a**b"));
    try testing.expectError(error.InvalidGlobstar, compile(gpa, "***"));
    try testing.expectError(error.EmbeddedNul, compile(gpa, "a\x00b"));

    // Pattern > 4096 bytes rejected.
    var long_buf: [max_pattern_bytes + 1]u8 = undefined;
    @memset(&long_buf, 'a');
    try testing.expectError(error.PatternTooLong, compile(gpa, &long_buf));

    // > 64 brace alternatives rejected (single group or Cartesian product).
    try testing.expectError(
        error.TooManyAlternatives,
        compile(gpa, "{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}{a,b}"), // 128 > 64
    );
}

test "doc 93: glob pathological patterns stay within O(|pat|*|text|) bound (Rule #22)" {
    const gpa = testing.allocator;
    // 1. 24 `*`s in one segment — exponential backtracker would take > 2^24 steps.
    var p = try compile(gpa, "a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b");
    defer p.deinit();

    var hay: [120]u8 = undefined;
    @memset(&hay, 'a');

    var steps: usize = 0;
    try testing.expect(!p.matchWithSteps(&hay, &steps));
    try testing.expect(steps < 1000);

    // 2. Worst-case Krauss two-pointer input: `*` + n*'a' + 'b' vs (2n-1)*'a'.
    //    Guaranteed polynomial <= (|pat| + 1) * (|text| + 1) (never exponential).
    for ([_]usize{ 32, 64, 128 }) |n| {
        const pat_s = try gpa.alloc(u8, n + 2);
        defer gpa.free(pat_s);
        pat_s[0] = '*';
        @memset(pat_s[1 .. n + 1], 'a');
        pat_s[n + 1] = 'b';

        const txt_s = try gpa.alloc(u8, 2 * n - 1);
        defer gpa.free(txt_s);
        @memset(txt_s, 'a');

        var pn = try compile(gpa, pat_s);
        defer pn.deinit();
        var s: usize = 0;
        try testing.expect(!pn.matchWithSteps(txt_s, &s));
        try testing.expect(s <= (pat_s.len + 1) * (txt_s.len + 1));
    }

    // 3. Pathological `**` segment chains (both `a/**/a/**/...` and `**/a/.../a/b`).
    var p2 = try compile(gpa, "a/**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/b");
    defer p2.deinit();
    var steps2: usize = 0;
    try testing.expect(!p2.matchWithSteps("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a", &steps2));
    try testing.expect(steps2 < 1000);

    var p3 = try compile(gpa, "**/a/a/a/a/a/a/a/a/b");
    defer p3.deinit();
    var steps3: usize = 0;
    try testing.expect(!p3.matchWithSteps("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a", &steps3));
    try testing.expect(steps3 <= 2000);

    // 4. Segments containing `:` or `\` are excluded from `literalPrefix` (Windows drive/sep safety).
    var p_drive = try compile(gpa, "C:/foo/*.txt");
    defer p_drive.deinit();
    try testing.expectEqualStrings("", p_drive.literalPrefix(false).path);
    var p_bs = try compile(gpa, "dir\\sub/*.txt");
    defer p_bs.deinit();
    try testing.expectEqualStrings("", p_bs.literalPrefix(false).path);
}

test "doc 93: glob.compile has zero leaks under all allocation failures" {
    const TestFn = struct {
        fn run(gpa: Allocator) !void {
            var p = try compile(gpa, "src/sub/{a,b,c}/**/*.{mah,lua}");
            defer p.deinit();
            try testing.expect(p.match("src/sub/b/deep/x.mah"));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, TestFn.run, .{});
}
