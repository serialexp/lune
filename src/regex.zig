//! Pure, host-free regular expression engine for mahina (doc 96 §1).
//!
//! No `Vm`, no `std.Io`, wasm32-freestanding clean.
//! Phase 1 ships the full parser, Thompson NFA compiler, Unicode 16.0.0
//! `CaseFolding.txt` (`C + S`) case-folding closure, lockstep PikeVM, literal
//! prefix extraction, interrupt `PollHook`, and `escape`. Phase 3 adds the
//! UTF-8 lazy DFA and anchored reverse DFA transparently behind this API.

const std = @import("std");
pub const types = @import("regex/types.zig");
pub const parser = @import("regex/parser.zig");
pub const compiler = @import("regex/compiler.zig");
pub const pikevm = @import("regex/pikevm.zig");
pub const utf8_nfa = @import("regex/utf8_nfa.zig");
pub const dfa = @import("regex/dfa.zig");
pub const onepass = @import("regex/onepass.zig");
pub const backtrack = @import("regex/backtrack.zig");

test {
    _ = utf8_nfa;
    _ = dfa;
    _ = onepass;
    _ = backtrack;
}

pub const Limits = types.Limits;
pub const Flags = types.Flags;
pub const PollError = types.PollError;
pub const PollHook = types.PollHook;
pub const CompileError = types.CompileError;
pub const SearchError = types.SearchError;
pub const CompileDiag = types.CompileDiag;
pub const Span = types.Span;
pub const Stats = types.Stats;
pub const CompiledProgram = compiler.CompiledProgram;
pub const unset_slot = pikevm.unset_slot;

pub const SearchOptions = struct {
    poll: ?PollHook = null,
    stats: ?*Stats = null,
};

/// Compile `pattern` with `flags` into a ref-counted `CompiledProgram` owned by `gpa`.
pub fn compile(
    gpa: std.mem.Allocator,
    pattern: []const u8,
    flags: Flags,
    diag: ?*CompileDiag,
) CompileError!*CompiledProgram {
    return compiler.compile(gpa, pattern, flags, diag);
}

/// Escape all regex metacharacters in `input` so the resulting pattern matches
/// `input` literally. Caller owns the returned slice on `gpa`.
pub fn escape(gpa: std.mem.Allocator, input: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len);
    for (input) |b| {
        if (isMetaChar(b)) {
            try out.append(gpa, '\\');
        }
        try out.append(gpa, b);
    }
    return try out.toOwnedSlice(gpa);
}

fn isMetaChar(b: u8) bool {
    return switch (b) {
        '\\', '.', '+', '*', '?', '(', ')', '|', '[', ']', '{', '}', '^', '$' => true,
        else => false,
    };
}

/// Return true if `prog` matches anywhere in `subject` starting at or after
/// `start_byte` (UTF-8 boundary in `0..=subject.len`).
pub fn isMatch(
    gpa: std.mem.Allocator,
    prog: *CompiledProgram,
    subject: []const u8,
    start_byte: usize,
    opts: SearchOptions,
) SearchError!bool {
    if (try prog.ensureDfa()) |d| {
        if (d.isMatchDfa(prog, subject, start_byte, subject.len, opts.poll, opts.stats)) |hit| {
            return hit;
        } else |e| switch (e) {
            error.CacheFull => {
                d.fallback_count += 1;
                var slots: [2]usize = undefined;
                return pikevm.executeWithScratch(
                    gpa,
                    prog,
                    .{
                        .subject = subject,
                        .start = start_byte,
                        .end = subject.len,
                        .anchored = false,
                    },
                    &slots,
                    opts.poll,
                    opts.stats,
                    &d.pike_scratch,
                );
            },
            else => |other| return other,
        }
    }

    var slots: [2]usize = undefined;
    return pikevm.execute(
        gpa,
        prog,
        .{
            .subject = subject,
            .start = start_byte,
            .end = subject.len,
            .anchored = false,
        },
        &slots,
        opts.poll,
        opts.stats,
    );
}

/// Meta capture-engine selection ported from `rust-lang/regex`
/// (`regex-automata/src/meta/strategy.rs` `Core::search_slots_nofail` and
/// `regex-automata/src/meta/wrappers.rs` `OnePass::get` / `BoundedBacktracker::get`,
/// MIT License, Copyright (c) 2014 The Rust Project Developers):
///
/// 1. `OnePass` DFA if available and search is anchored (O(window_len), zero stack).
/// 2. `BoundedBacktracker` if `window_len < maxBacktrackLen()` (O(window_len * M),
///    single in-place slot buffer, no per-state slot copies).
/// 3. `PikeVM` fallback (guaranteed O(N * M) for any window size).
fn searchSlotsNofail(
    gpa: std.mem.Allocator,
    prog: *CompiledProgram,
    d: *dfa.LazyDfa,
    subject: []const u8,
    start: usize,
    end: usize,
    anchored: bool,
    out_slots: []usize,
    opts: SearchOptions,
) SearchError!bool {
    const is_anchored = anchored or (prog.anchored_start and start == 0);
    if (is_anchored) {
        if (try d.ensureOnePass(prog)) |op| {
            return op.searchSlots(
                &d.nfa.byte_classes,
                &d.onepass_cache,
                subject,
                start,
                end,
                out_slots,
                opts.poll,
                opts.stats,
            );
        }
    }
    const haylen = end - start;
    if (haylen <= d.maxBacktrackLen()) {
        if (backtrack.trySearchSlots(
            gpa,
            &d.nfa,
            prog.anchored_start,
            prog.literal_prefix,
            d.backtrackCapacityBytes(),
            &d.backtrack_cache,
            subject,
            start,
            end,
            anchored,
            out_slots,
            opts.poll,
            opts.stats,
        )) |matched| {
            return matched;
        } else |e| switch (e) {
            error.HaystackTooLong => {},
            else => |other| return other,
        }
    }
    return pikevm.executeWithScratch(
        gpa,
        prog,
        .{
            .subject = subject,
            .start = start,
            .end = end,
            .anchored = anchored,
        },
        out_slots,
        opts.poll,
        opts.stats,
        &d.pike_scratch,
    );
}

/// Find the leftmost-first match in `subject` starting at or after `start_byte`.
/// `out_slots` must have length `2` (full match only) or `2 * (prog.group_count + 1)`.
///
/// Engine selection follows `Core::search_slots` in `rust-lang/regex`
/// (`regex-automata/src/meta/strategy.rs`):
/// - If only group 0 is requested (`out_slots.len == 2`), lazy forward+reverse
///   DFA resolves the span directly without a capture pass.
/// - If the search is already anchored and a `OnePass` DFA is available, run
///   `OnePass` directly without the lazy DFA pre-scan.
/// - Otherwise run the lazy DFA to narrow the match to `[span.start, span.end]`
///   and resolve captures via `searchSlotsNofail` (`OnePass` -> `BoundedBacktracker`
///   -> `PikeVM`), ALWAYS passing the full `subject` slice so look-around
///   assertions inspect true context outside `[span.start, span.end]`.
pub fn findSlots(
    gpa: std.mem.Allocator,
    prog: *CompiledProgram,
    subject: []const u8,
    start_byte: usize,
    out_slots: []usize,
    opts: SearchOptions,
) SearchError!bool {
    if (try prog.ensureDfa()) |d| {
        const need_captures = out_slots.len > 2 and prog.group_count > 0;
        if (need_captures and prog.anchored_start and start_byte == 0) {
            if (try d.ensureOnePass(prog)) |_| {
                return searchSlotsNofail(gpa, prog, d, subject, start_byte, subject.len, true, out_slots, opts);
            }
        }
        if (d.findSpan(prog, subject, start_byte, subject.len, false, opts.poll, opts.stats)) |maybe_span| {
            const span = maybe_span orelse return false;
            if (!need_captures) {
                @memset(out_slots, unset_slot);
                out_slots[0] = span.start;
                out_slots[1] = span.end;
                return true;
            }
            const ok = try searchSlotsNofail(
                gpa,
                prog,
                d,
                subject,
                span.start,
                span.end,
                true,
                out_slots,
                opts,
            );
            if (std.debug.runtime_safety) {
                std.debug.assert(ok and out_slots[0] == span.start and out_slots[1] == span.end);
            }
            return ok;
        } else |e| switch (e) {
            error.CacheFull => {
                d.fallback_count += 1;
                return searchSlotsNofail(
                    gpa,
                    prog,
                    d,
                    subject,
                    start_byte,
                    subject.len,
                    false,
                    out_slots,
                    opts,
                );
            },
            else => |other| return other,
        }
    }

    return pikevm.execute(
        gpa,
        prog,
        .{
            .subject = subject,
            .start = start_byte,
            .end = subject.len,
            .anchored = false,
        },
        out_slots,
        opts.poll,
        opts.stats,
    );
}

/// Find the leftmost-first match of `prog` within `subject`, honoring the global
/// iteration empty-match suppression rule (doc 96 §1.7 rule 5):
///
/// If `prev_nonempty_end` equals the current `search_pos` and a match `[p, p)`
/// is found right at `search_pos`, suppress that empty match, advance one whole
/// UTF-8 code point, and search again.
pub const IterCursor = struct {
    next_byte: usize,
    /// `std.math.maxInt(usize)` when the previous match was empty or none yet;
    /// otherwise the end byte of the last non-empty match (suppresses an empty
    /// match immediately at that same byte offset).
    prev_nonempty_end: usize = std.math.maxInt(usize),
    done: bool = false,

    pub fn init(start_byte: usize) IterCursor {
        return .{ .next_byte = start_byte };
    }
};

/// Advance `cursor` to the next global match, filling `out_slots` if found.
pub fn findNext(
    gpa: std.mem.Allocator,
    prog: *CompiledProgram,
    subject: []const u8,
    cursor: *IterCursor,
    out_slots: []usize,
    opts: SearchOptions,
) SearchError!bool {
    if (cursor.done or cursor.next_byte > subject.len) {
        cursor.done = true;
        return false;
    }

    while (true) {
        const matched = try findSlots(gpa, prog, subject, cursor.next_byte, out_slots, opts);
        if (!matched) {
            cursor.done = true;
            return false;
        }
        const m_start = out_slots[0];
        const m_end = out_slots[1];
        if (m_start == m_end and m_start == cursor.prev_nonempty_end) {
            // Suppress empty match immediately after a non-empty match.
            if (m_end >= subject.len) {
                cursor.done = true;
                return false;
            }
            cursor.next_byte = m_end + pikevm.utf8StepLen(subject, m_end);
            cursor.prev_nonempty_end = std.math.maxInt(usize);
            continue;
        }

        if (m_start == m_end) {
            // Empty match: advance by one UTF-8 code point (or finish if at end).
            cursor.prev_nonempty_end = std.math.maxInt(usize);
            if (m_end >= subject.len) {
                cursor.done = true;
            } else {
                cursor.next_byte = m_end + pikevm.utf8StepLen(subject, m_end);
            }
        } else {
            // Non-empty match: next search begins at `m_end`, suppressing empty at `m_end`.
            cursor.next_byte = m_end;
            cursor.prev_nonempty_end = m_end;
        }
        return true;
    }
}

// ============================================================================
// Unit tests (Phase 1)
// ============================================================================

const testing = std.testing;

fn testFind(pat: []const u8, flags_str: []const u8, subject: []const u8, out_slots: []usize) !bool {
    const flags = try Flags.parse(flags_str);
    var diag = CompileDiag{};
    const prog = try compile(testing.allocator, pat, flags, &diag);
    defer prog.release();
    return try findSlots(testing.allocator, prog, subject, 0, out_slots, .{});
}

test "regex: leftmost-first and greedy/lazy table (doc 96 §1.7)" {
    var slots: [16]usize = undefined;

    // a|ab on "ab" -> "a" (0..1)
    try testing.expect(try testFind("a|ab", "", "ab", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 1), slots[1]);

    // ab|a on "ab" -> "ab" (0..2)
    try testing.expect(try testFind("ab|a", "", "ab", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 2), slots[1]);

    // a|b on "ba" -> "b" (0..1)
    try testing.expect(try testFind("a|b", "", "ba", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 1), slots[1]);

    // a.*b on "axbxb" -> "axbxb" (0..5)
    try testing.expect(try testFind("a.*b", "", "axbxb", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 5), slots[1]);

    // a.*?b on "axbxb" -> "axb" (0..3)
    try testing.expect(try testFind("a.*?b", "", "axbxb", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 3), slots[1]);

    // a.*?b on "aaxb" -> "aaxb" (0..4) leftmost start beats shorter later match
    try testing.expect(try testFind("a.*?b", "", "aaxb", slots[0..2]));
    try testing.expectEqual(@as(usize, 0), slots[0]);
    try testing.expectEqual(@as(usize, 4), slots[1]);

    // (a|b)+ on "ab" -> full="ab", group1="b"
    try testing.expect(try testFind("(a|b)+", "", "ab", slots[0..4]));
    try testing.expectEqualStrings("ab", "ab"[slots[0]..slots[1]]);
    try testing.expectEqualStrings("b", "ab"[slots[2]..slots[3]]);

    // (\w+)=(?:"([^"]*)"|(\S+)) on `k="v 1"` -> group1="k", group2="v 1", group3=unset
    const s = "k=\"v 1\"";
    try testing.expect(try testFind("(\\w+)=(?:\"([^\"]*)\"|(\\S+))", "", s, slots[0..8]));
    try testing.expectEqualStrings("k", s[slots[2]..slots[3]]);
    try testing.expectEqualStrings("v 1", s[slots[4]..slots[5]]);
    try testing.expectEqual(unset_slot, slots[6]);
    try testing.expectEqual(unset_slot, slots[7]);

    // (?m)^b$ on "a\nb\nc" -> "b" (2..3)
    try testing.expect(try testFind("(?m)^b$", "", "a\nb\nc", slots[0..2]));
    try testing.expectEqual(@as(usize, 2), slots[0]);
    try testing.expectEqual(@as(usize, 3), slots[1]);

    // (?m)\Ab\z on "a\nb\nc" -> no match
    try testing.expect(!try testFind("(?m)\\Ab\\z", "", "a\nb\nc", slots[0..2]));

    // \bfoo\b on "foobar foo" -> "foo" (7..10)
    try testing.expect(try testFind("\\bfoo\\b", "", "foobar foo", slots[0..2]));
    try testing.expectEqual(@as(usize, 7), slots[0]);
    try testing.expectEqual(@as(usize, 10), slots[1]);
}

test "regex: global iteration empty-match rule (doc 96 §1.7)" {
    // a* on "ab" -> matches: [0,1) "a", [2,2) "" (empty at 1 suppressed!)
    {
        const prog = try compile(testing.allocator, "a*", .{}, null);
        defer prog.release();
        var cur = IterCursor.init(0);
        var slots: [2]usize = undefined;
        try testing.expect(try findNext(testing.allocator, prog, "ab", &cur, &slots, .{}));
        try testing.expectEqual(Span{ .start = 0, .end = 1 }, Span{ .start = slots[0], .end = slots[1] });
        try testing.expect(try findNext(testing.allocator, prog, "ab", &cur, &slots, .{}));
        try testing.expectEqual(Span{ .start = 2, .end = 2 }, Span{ .start = slots[0], .end = slots[1] });
        try testing.expect(!try findNext(testing.allocator, prog, "ab", &cur, &slots, .{}));
    }

    // a* on "bb" -> matches: [0,0), [1,1), [2,2)
    {
        const prog = try compile(testing.allocator, "a*", .{}, null);
        defer prog.release();
        var cur = IterCursor.init(0);
        var slots: [2]usize = undefined;
        try testing.expect(try findNext(testing.allocator, prog, "bb", &cur, &slots, .{}));
        try testing.expectEqual(Span{ .start = 0, .end = 0 }, Span{ .start = slots[0], .end = slots[1] });
        try testing.expect(try findNext(testing.allocator, prog, "bb", &cur, &slots, .{}));
        try testing.expectEqual(Span{ .start = 1, .end = 1 }, Span{ .start = slots[0], .end = slots[1] });
        try testing.expect(try findNext(testing.allocator, prog, "bb", &cur, &slots, .{}));
        try testing.expectEqual(Span{ .start = 2, .end = 2 }, Span{ .start = slots[0], .end = slots[1] });
        try testing.expect(!try findNext(testing.allocator, prog, "bb", &cur, &slots, .{}));
    }

    // "" on UTF-8 "aé" -> advances by whole UTF-8 scalar values (0, 1, 3)
    {
        const prog = try compile(testing.allocator, "", .{}, null);
        defer prog.release();
        const subj = "a\xc3\xa9"; // "aé" (3 bytes: 1 + 2)
        var cur = IterCursor.init(0);
        var slots: [2]usize = undefined;
        try testing.expect(try findNext(testing.allocator, prog, subj, &cur, &slots, .{}));
        try testing.expectEqual(@as(usize, 0), slots[0]);
        try testing.expect(try findNext(testing.allocator, prog, subj, &cur, &slots, .{}));
        try testing.expectEqual(@as(usize, 1), slots[0]);
        try testing.expect(try findNext(testing.allocator, prog, subj, &cur, &slots, .{}));
        try testing.expectEqual(@as(usize, 3), slots[0]);
        try testing.expect(!try findNext(testing.allocator, prog, subj, &cur, &slots, .{}));
    }
}

test "regex: Unicode Simple Case Folding C+S (doc 96 §1.5)" {
    var slots: [2]usize = undefined;

    // 's' / 'S' / 'ſ' (U+017F)
    try testing.expect(try testFind("s", "i", "\xc5\xbf", &slots)); // 'ſ'
    try testing.expect(try testFind("\xc5\xbf", "i", "S", &slots));
    try testing.expect(try testFind("(?i)s", "", "\xc5\xbf", &slots));

    // 'k' / 'K' / 'K' (U+212A Kelvin sign)
    try testing.expect(try testFind("k", "i", "\xe2\x84\xaa", &slots));
    try testing.expect(try testFind("\xe2\x84\xaa", "i", "K", &slots));

    // Greek sigma: σ (U+03C3) / Σ (U+03A3) / ς (U+03C2)
    try testing.expect(try testFind("\xcf\x83", "i", "\xcf\x82", &slots));
    try testing.expect(try testFind("\xce\xa3", "i", "\xcf\x82", &slots));

    // Sharp S: ß (U+00DF) / ẞ (U+1E9E), NOT "ss" (status F excluded)
    try testing.expect(try testFind("\xc3\x9f", "i", "\xe1\xba\x9e", &slots));
    try testing.expect(!try testFind("^\xc3\x9f$", "i", "ss", &slots));

    // (?i)[^s] closes BEFORE complement -> excludes 's', 'S', and 'ſ'
    try testing.expect(!try testFind("(?i)[^s]", "", "s", &slots));
    try testing.expect(!try testFind("(?i)[^s]", "", "S", &slots));
    try testing.expect(!try testFind("(?i)[^s]", "", "\xc5\xbf", &slots));
    try testing.expect(try testFind("(?i)[^s]", "", "a", &slots));

    // (?i)[a-z] includes 'A'-'Z', 'ſ', and 'K'
    try testing.expect(try testFind("(?i)^[a-z]+$", "", "AbZ\xc5\xbf\xe2\x84\xaa", &slots));

    // (?i)\W and (?i)[\W] stay ASCII-consistent and do NOT match 's' or 'S'
    try testing.expect(!try testFind("(?i)\\W", "", "s", &slots));
    try testing.expect(!try testFind("(?i)[\\W]", "", "s", &slots));
    try testing.expect(!try testFind("(?i)[\\W]", "", "S", &slots));
    try testing.expect(try testFind("(?i)[\\W]", "", "\xc5\xbf", &slots));

    // Scoped flags (?i:a)b: 'a' is case-insensitive, 'b' is case-sensitive
    try testing.expect(try testFind("(?i:a)b", "", "Ab", &slots));
    try testing.expect(!try testFind("(?i:a)b", "", "AB", &slots));

    // uses_case_folding tracks both top-level and inline (?i)
    {
        const p1 = try compile(testing.allocator, "abc", .{}, null);
        defer p1.release();
        try testing.expect(!p1.uses_case_folding);

        const p2 = try compile(testing.allocator, "(?i)abc", .{}, null);
        defer p2.release();
        try testing.expect(p2.uses_case_folding);

        const p3 = try compile(testing.allocator, "abc", .{ .case_insensitive = true }, null);
        defer p3.release();
        try testing.expect(p3.uses_case_folding);
    }
}

test "regex: named groups, escapes, quantifiers, and escape()" {
    const prog = try compile(testing.allocator, "(?<k>[a-z]+)=(\\d{2,4})\\u{00E9}\\x21", .{}, null);
    defer prog.release();
    try testing.expectEqual(@as(u16, 2), prog.group_count);
    try testing.expectEqual(@as(u16, 1), prog.named_group_count);
    try testing.expectEqual(@as(?u16, 1), prog.findGroupByName("k"));
    try testing.expectEqual(@as(?u16, null), prog.findGroupByName("nope"));

    const subj = "foo=123\xc3\xa9!";
    var slots: [6]usize = undefined;
    try testing.expect(try findSlots(testing.allocator, prog, subj, 0, &slots, .{}));
    try testing.expectEqualStrings("foo", subj[slots[2]..slots[3]]);
    try testing.expectEqualStrings("123", subj[slots[4]..slots[5]]);

    // regex.escape
    const esc = try escape(testing.allocator, "a.b+c*(d)?[e]{1}^$\\|");
    defer testing.allocator.free(esc);
    const literal_prog = try compile(testing.allocator, esc, .{}, null);
    defer literal_prog.release();
    try testing.expect(try isMatch(testing.allocator, literal_prog, "xxa.b+c*(d)?[e]{1}^$\\|yy", 0, .{}));
    try testing.expect(!try isMatch(testing.allocator, literal_prog, "axb+c*(d)?[e]{1}^$\\|", 0, .{}));
}

test "regex: refused constructs and compile limits fail cleanly" {
    var diag = CompileDiag{};
    const bad_unsupported = [_][]const u8{
        "(a)\\1",
        "(?<x>a)\\k<x>",
        "(?=a)",
        "(?!a)",
        "(?<=a)",
        "(?<!a)",
        "a*+",
        "a++",
        "a?+",
        "(?>a)",
        "(?(1)a|b)",
        "(?R)",
        "a\\Kb",
        "\\Ga",
        "\\p{L}",
        "\\P{Nd}",
        "[[.ch.]]",
        "[[=a=]]",
    };
    for (bad_unsupported) |pat| {
        const res = compile(testing.allocator, pat, .{}, &diag);
        try testing.expectError(error.UnsupportedConstruct, res);
        try testing.expect(diag.message().len > 0);
    }

    const bad_syntax = [_][]const u8{
        "*a",
        "+a",
        "?a",
        "a**",
        "a{,3}",
        "a{5,2}",
        "a{1",
        "a{}",
        "\\q",
        "\\x80",
        "\\u{D800}",
        "\\u{110000}",
        "[z-a]",
        "[\\d-a]",
        "[a-\\d]",
        "[abc",
        "(abc",
        "abc)",
        "\\b+",
        "(?i)*",
        "abc\\",
    };
    for (bad_syntax) |pat| {
        const res = compile(testing.allocator, pat, .{}, &diag);
        try testing.expectError(error.SyntaxError, res);
        try testing.expect(diag.message().len > 0);
    }

    try testing.expectError(error.DuplicateGroupName, compile(testing.allocator, "(?<a>x)(?<a>y)", .{}, &diag));
    try testing.expectError(error.InvalidGroupName, compile(testing.allocator, "(?<1a>x)", .{}, &diag));
    try testing.expectError(error.InvalidGroupName, compile(testing.allocator, "(?<>x)", .{}, &diag));
    try testing.expectError(error.QuantifierTooLarge, compile(testing.allocator, "a{1001}", .{}, &diag));
    try testing.expectError(error.ProgramTooLarge, compile(testing.allocator, "(a{200}){200}", .{}, &diag));

    // Nesting depth > 128 (using non-capturing groups so capture limit isn't hit first)
    var deep: [600]u8 = undefined;
    var di: usize = 0;
    for (0..140) |_| {
        @memcpy(deep[di .. di + 3], "(?:");
        di += 3;
    }
    deep[di] = 'a';
    di += 1;
    @memset(deep[di .. di + 140], ')');
    di += 140;
    try testing.expectError(error.NestingTooDeep, compile(testing.allocator, deep[0..di], .{}, &diag));

    // PatternTooLong (> 64 KiB)
    const huge_pat = try testing.allocator.alloc(u8, Limits.max_pattern_bytes + 1);
    defer testing.allocator.free(huge_pat);
    @memset(huge_pat, 'a');
    try testing.expectError(error.PatternTooLong, compile(testing.allocator, huge_pat, .{}, &diag));

    // CaptureBudgetExceeded (M * (C + 1) > 262,144 while M <= 16,384 and C <= 64)
    var budget_buf: std.ArrayList(u8) = .empty;
    defer budget_buf.deinit(testing.allocator);
    for (0..64) |_| try budget_buf.appendSlice(testing.allocator, "(a)");
    // 64 captures -> C + 1 = 65 -> need M > 4033 instructions (e.g. a{5000} -> 5 * a{1000})
    for (0..5) |_| try budget_buf.appendSlice(testing.allocator, "a{1000}");
    try testing.expectError(error.CaptureBudgetExceeded, compile(testing.allocator, budget_buf.items, .{}, &diag));

    // > 64 capturing groups
    var many_caps: [200]u8 = undefined;
    for (0..65) |i| {
        many_caps[i * 3] = '(';
        many_caps[i * 3 + 1] = 'a';
        many_caps[i * 3 + 2] = ')';
    }
    try testing.expectError(error.TooManyCaptures, compile(testing.allocator, many_caps[0 .. 65 * 3], .{}, &diag));
}

test "regex: PollHook interrupts long match cleanly (DFA and PikeVM)" {
    const Ctx = struct {
        calls: usize = 0,
        limit: usize,
        fn check(raw: *anyopaque) PollError!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls >= self.limit) return error.Interrupted;
        }
    };

    const prog = try compile(testing.allocator, "(a+)+b", .{}, null);
    defer prog.release();

    // 1. DFA fast path: polls every 4,096 input bytes (zero PikeVM steps).
    const long_subj = try testing.allocator.alloc(u8, 12_000);
    defer testing.allocator.free(long_subj);
    @memset(long_subj, 'a');

    var dfa_ctx = Ctx{ .limit = 2 };
    var dfa_stats = Stats{};
    const dfa_res = isMatch(testing.allocator, prog, long_subj, 0, .{
        .poll = .{ .ctx = &dfa_ctx, .check = Ctx.check },
        .stats = &dfa_stats,
    });
    try testing.expectError(error.Interrupted, dfa_res);
    try testing.expectEqual(@as(usize, 2), dfa_ctx.calls);
    try testing.expect(dfa_stats.dfa_bytes >= 8192);
    try testing.expectEqual(@as(u64, 0), dfa_stats.nfa_steps);

    // 2. PikeVM oracle path directly: polls every 4,096 NFA steps.
    var pike_ctx = Ctx{ .limit = 2 };
    var pike_slots: [2]usize = undefined;
    var pike_stats = Stats{};
    const pike_res = pikevm.execute(
        testing.allocator,
        prog,
        .{ .subject = long_subj[0..4000], .start = 0, .end = 4000, .anchored = false },
        &pike_slots,
        .{ .ctx = &pike_ctx, .check = Ctx.check },
        &pike_stats,
    );
    try testing.expectError(error.Interrupted, pike_res);
    try testing.expectEqual(@as(usize, 2), pike_ctx.calls);
    try testing.expect(pike_stats.nfa_steps >= 8192);
}

test "regex: countable linear step bound on catastrophic-backtracking patterns (Rule #22)" {
    const patterns = [_][]const u8{
        "(a+)+b",
        "(a|aa)+b",
        "a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?a?aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };
    const subj = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; // 29 'a's (no match for 30 'a's or trailing 'b')

    for (patterns) |pat| {
        const prog = try compile(testing.allocator, pat, .{}, null);
        defer prog.release();

        // DFA path: at most 1 byte transition per input byte.
        var st_dfa = Stats{};
        const matched_dfa = try isMatch(testing.allocator, prog, subj, 0, .{ .stats = &st_dfa });
        try testing.expect(!matched_dfa);
        try testing.expect(st_dfa.dfa_bytes <= subj.len);
        try testing.expectEqual(@as(u64, 0), st_dfa.nfa_steps);

        // PikeVM oracle path: O(N * M) worst case.
        var st_pike = Stats{};
        var slots: [2]usize = undefined;
        const matched_pike = try pikevm.execute(
            testing.allocator,
            prog,
            .{ .subject = subj, .start = 0, .end = subj.len, .anchored = false },
            &slots,
            null,
            &st_pike,
        );
        try testing.expect(!matched_pike);
        const bound: u64 = 2 * @as(u64, subj.len + 1) * @as(u64, prog.insts.len);
        try testing.expect(st_pike.nfa_steps <= bound);
    }
}

test "regex: countable quadratic global-iteration step count on a.*b|a (doc 96 §1.3)" {
    const prog = try compile(testing.allocator, "a.*b|a", .{}, null);
    defer prog.release();

    var totals: [2]u64 = undefined;
    const lengths = [_]usize{ 64, 128 };
    for (lengths, 0..) |n, idx| {
        const subj = try testing.allocator.alloc(u8, n);
        defer testing.allocator.free(subj);
        @memset(subj, 'a');

        var cur = IterCursor.init(0);
        var slots: [2]usize = undefined;
        var total_work: u64 = 0;
        var count: usize = 0;
        while (true) {
            var st = Stats{};
            const remaining = subj.len - cur.next_byte;
            if (!try findNext(testing.allocator, prog, subj, &cur, &slots, .{ .stats = &st })) break;
            // Every single search scans at most O(remaining) bytes in DFA:
            try testing.expect(st.dfa_bytes <= 2 * @as(u64, remaining + 1));
            total_work += st.dfa_bytes + st.nfa_steps;
            count += 1;
        }
        try testing.expectEqual(n, count);
        totals[idx] = total_work;
    }

    // Doubling N from 64 to 128 scales total work quadratically (~4x, definitely > 3.5x).
    try testing.expect(totals[1] * 10 > totals[0] * 35);
}

test "regex: Phase 3 outside-window assertions (\\b, \\B, ^, $, \\A, \\z) with and without captures" {
    const Case = struct {
        pat: []const u8,
        flags: []const u8,
        subj: []const u8,
        start: usize,
        want_hit: bool,
        want_s: usize = 0,
        want_e: usize = 0,
    };
    const cases = [_]Case{
        // \b and \B with word/non-word immediately before start_byte and after match_end
        .{ .pat = "\\bfoo\\b", .flags = "", .subj = "xfooy", .start = 1, .want_hit = false },
        .{ .pat = "(\\bfoo\\b)", .flags = "", .subj = "xfooy", .start = 1, .want_hit = false },
        .{ .pat = "\\bfoo\\b", .flags = "", .subj = "xfoo foo ", .start = 1, .want_hit = true, .want_s = 5, .want_e = 8 },
        .{ .pat = "(\\bfoo\\b)", .flags = "", .subj = "xfoo foo ", .start = 1, .want_hit = true, .want_s = 5, .want_e = 8 },
        .{ .pat = "\\Bfoo\\B", .flags = "", .subj = "xfooy", .start = 1, .want_hit = true, .want_s = 1, .want_e = 4 },
        .{ .pat = "(\\Bfoo\\B)", .flags = "", .subj = "xfooy", .start = 1, .want_hit = true, .want_s = 1, .want_e = 4 },
        .{ .pat = "\\Bfoo\\B", .flags = "", .subj = " foo ", .start = 1, .want_hit = false },
        // \A never matches when start_byte > 0
        .{ .pat = "\\Afoo", .flags = "", .subj = "xfoo", .start = 1, .want_hit = false },
        .{ .pat = "(\\Afoo)", .flags = "", .subj = "xfoo", .start = 1, .want_hit = false },
        // ^ without m never matches when start_byte > 0
        .{ .pat = "^foo", .flags = "", .subj = "\nfoo", .start = 1, .want_hit = false },
        // ^ with m inspects subject[start_byte - 1] == '\n'!
        .{ .pat = "^foo", .flags = "m", .subj = "\nfoo", .start = 1, .want_hit = true, .want_s = 1, .want_e = 4 },
        .{ .pat = "(^foo)", .flags = "m", .subj = "\nfoo", .start = 1, .want_hit = true, .want_s = 1, .want_e = 4 },
        .{ .pat = "^foo", .flags = "m", .subj = "xfoo", .start = 1, .want_hit = false },
        .{ .pat = "(^foo)", .flags = "m", .subj = "xfoo", .start = 1, .want_hit = false },
        // $ with m inspects subject[match_end] == '\n'
        .{ .pat = "foo$", .flags = "m", .subj = "foox\nfoo\n", .start = 0, .want_hit = true, .want_s = 5, .want_e = 8 },
        .{ .pat = "(foo)$", .flags = "m", .subj = "foox\nfoo\n", .start = 0, .want_hit = true, .want_s = 5, .want_e = 8 },
        // \z only matches true end of subject, never mid-string '\n'
        .{ .pat = "foo\\z", .flags = "m", .subj = "foo\n", .start = 0, .want_hit = false },
        .{ .pat = "(foo)\\z", .flags = "m", .subj = "foo\nfoo", .start = 0, .want_hit = true, .want_s = 4, .want_e = 7 },
        // \B must NEVER match inside a multi-byte UTF-8 character ("aé" = 'a', 0xC3, 0xA9)
        .{ .pat = "\\B", .flags = "", .subj = "a\xc3\xa9", .start = 0, .want_hit = true, .want_s = 3, .want_e = 3 },
        .{ .pat = "(\\B)", .flags = "", .subj = "a\xc3\xa9", .start = 0, .want_hit = true, .want_s = 3, .want_e = 3 },
    };

    for (cases) |c| {
        const flags = try Flags.parse(c.flags);
        const prog = try compile(testing.allocator, c.pat, flags, null);
        defer prog.release();
        var slots: [8]usize = undefined;
        const used = slots[0 .. 2 * (prog.group_count + 1)];
        const hit = try findSlots(testing.allocator, prog, c.subj, c.start, used, .{});
        try testing.expectEqual(c.want_hit, hit);
        if (c.want_hit) {
            try testing.expectEqual(c.want_s, used[0]);
            try testing.expectEqual(c.want_e, used[1]);
        }
        // Cross-check against PikeVM oracle!
        var oracle_slots: [8]usize = undefined;
        const oracle_used = oracle_slots[0 .. 2 * (prog.group_count + 1)];
        const oracle_hit = try pikevm.execute(
            testing.allocator,
            prog,
            .{ .subject = c.subj, .start = c.start, .end = c.subj.len, .anchored = false },
            oracle_used,
            null,
            null,
        );
        try testing.expectEqual(oracle_hit, hit);
        if (oracle_hit) {
            try testing.expectEqualSlices(usize, oracle_used, used);
        }
    }
}

test "regex: Phase 3 DFA cache flush-once and fallback-to-PikeVM produces identical results" {
    // Pattern with exponential DFA state blowup: `a[ab]{10}b` forces many distinct DFA states.
    const prog = try compile(testing.allocator, "a[ab]{8}b", .{}, null);
    defer prog.release();
    // Tiny cache cap forces both a mid-search flush AND a second-fill PikeVM fallback.
    prog.max_dfa_cache_bytes = 512;

    var subj_buf: [256]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE);
    const rng = prng.random();
    for (&subj_buf) |*b| {
        b.* = if (rng.boolean()) 'a' else 'b';
    }

    var dfa_cur = IterCursor.init(0);
    var dfa_slots: [2]usize = undefined;
    var pike_pos: usize = 0;
    var pike_prev_nonempty: usize = std.math.maxInt(usize);
    var pike_slots: [2]usize = undefined;

    while (true) {
        const d_hit = try findNext(testing.allocator, prog, &subj_buf, &dfa_cur, &dfa_slots, .{});
        // Reference PikeVM findNext
        var p_hit = false;
        while (pike_pos <= subj_buf.len) {
            const ok = try pikevm.execute(
                testing.allocator,
                prog,
                .{ .subject = &subj_buf, .start = pike_pos, .end = subj_buf.len, .anchored = false },
                &pike_slots,
                null,
                null,
            );
            if (!ok) break;
            if (pike_slots[0] == pike_slots[1] and pike_slots[0] == pike_prev_nonempty) {
                if (pike_slots[1] >= subj_buf.len) break;
                pike_pos = pike_slots[1] + 1;
                pike_prev_nonempty = std.math.maxInt(usize);
                continue;
            }
            p_hit = true;
            if (pike_slots[0] == pike_slots[1]) {
                pike_prev_nonempty = std.math.maxInt(usize);
                pike_pos = pike_slots[1] + 1;
            } else {
                pike_prev_nonempty = pike_slots[1];
                pike_pos = pike_slots[1];
            }
            break;
        }
        try testing.expectEqual(p_hit, d_hit);
        if (!d_hit) break;
        try testing.expectEqual(pike_slots[0], dfa_slots[0]);
        try testing.expectEqual(pike_slots[1], dfa_slots[1]);
    }

    const d = prog.dfa.?;
    try testing.expect(d.flush_count > 0);
    try testing.expect(d.fallback_count > 0);
}

test "regex: Phase 3 seeded differential fuzz (DFA + prefilter vs PikeVM oracle)" {
    const gpa = testing.allocator;
    const patterns = [_]struct { pat: []const u8, flags: []const u8 }{
        .{ .pat = "a|ab", .flags = "" },
        .{ .pat = "ab|a", .flags = "" },
        .{ .pat = "(?:a|ab)(?:b|bc)", .flags = "" },
        .{ .pat = "(?:a|ab)(?:c|bc)", .flags = "" },
        .{ .pat = "(a|ab)b?", .flags = "" },
        .{ .pat = "a.*?b", .flags = "" },
        .{ .pat = "a.*b", .flags = "" },
        .{ .pat = "a.*b|a", .flags = "" },
        .{ .pat = "c|a.*b", .flags = "" },
        .{ .pat = "a*?b?", .flags = "" },
        .{ .pat = "a*", .flags = "" },
        .{ .pat = "foo\\w+", .flags = "" },
        .{ .pat = "\\b(\\w+)=(\\d+)\\b", .flags = "" },
        .{ .pat = "^[a-z]+$", .flags = "m" },
        .{ .pat = "\\A.*\\z", .flags = "s" },
        .{ .pat = "(?i)caf\\u{e9}|k|s", .flags = "" },
        .{ .pat = "[^\\n]+", .flags = "" },
        .{ .pat = "\\b|\\B", .flags = "" },
        .{ .pat = "(a+)+b", .flags = "" },
        .{ .pat = "a{1,3}b{0,2}c?", .flags = "" },
        .{ .pat = "a{1,3}?b{0,2}?c??", .flags = "" },
        .{ .pat = "(?<w>\\w+)\\s*(?<n>\\d+)?", .flags = "" },
        .{ .pat = "(?:\\w+|\\d+)\\b", .flags = "" },
        .{ .pat = "(?m)^\\s*([^\\n#]+)", .flags = "" },
        .{ .pat = "\\u{03b1}.*?\\u{03c9}", .flags = "is" },
    };

    const alphabet = [_][]const u8{
        "a", "b", "c", "1", "2", "_", " ", "\n", "=", "#", "f", "o",
        "A", "B", "K", "S", "\xc3\xa9", "\xc3\x89", "\xc5\xbf", "\xe2\x84\xaa",
        "\xce\xb1", "\xce\x91", "\xcf\x89", "\xce\xa9", "\xf0\x9f\x98\x80",
    };

    var prng = std.Random.DefaultPrng.init(0xD0C9_6F03);
    const rng = prng.random();

    // Also synthesize 60 random patterns from building blocks.
    const atoms = [_][]const u8{
        "a", "b", "c", ".", "\\d", "\\w", "\\s", "[ab]", "[^a]",
        "^", "$", "\\b", "\\B", "\\A", "\\z", "foo", "\xc3\xa9", "(a|ab)", "(ab|a)",
    };
    const quants = [_][]const u8{ "", "", "", "*", "+", "?", "*?", "+?", "??", "{1,2}" };

    var all_pats: std.ArrayList(struct { pat: []const u8, flags: []const u8, owned: bool }) = .empty;
    defer {
        for (all_pats.items) |p| if (p.owned) gpa.free(p.pat);
        all_pats.deinit(gpa);
    }
    for (patterns) |p| try all_pats.append(gpa, .{ .pat = p.pat, .flags = p.flags, .owned = false });

    var pat_buf: std.ArrayList(u8) = .empty;
    defer pat_buf.deinit(gpa);
    for (0..60) |_| {
        pat_buf.clearRetainingCapacity();
        const branches = 1 + rng.uintLessThan(usize, 3);
        for (0..branches) |bi| {
            if (bi > 0) try pat_buf.append(gpa, '|');
            const terms = 1 + rng.uintLessThan(usize, 4);
            for (0..terms) |_| {
                const atom = atoms[rng.uintLessThan(usize, atoms.len)];
                const is_anchor = std.mem.eql(u8, atom, "^") or std.mem.eql(u8, atom, "$") or
                    std.mem.eql(u8, atom, "\\b") or std.mem.eql(u8, atom, "\\B") or
                    std.mem.eql(u8, atom, "\\A") or std.mem.eql(u8, atom, "\\z");
                const wrap_cap = !is_anchor and rng.uintLessThan(usize, 5) == 0;
                if (wrap_cap) try pat_buf.append(gpa, '(');
                try pat_buf.appendSlice(gpa, atom);
                if (!is_anchor) {
                    const q = quants[rng.uintLessThan(usize, quants.len)];
                    if (!std.mem.eql(u8, atom, "foo") or q.len == 0) {
                        try pat_buf.appendSlice(gpa, q);
                    }
                }
                if (wrap_cap) try pat_buf.append(gpa, ')');
            }
        }
        const f_choices = [_][]const u8{ "", "i", "m", "s", "im", "ms", "ims" };
        const f = f_choices[rng.uintLessThan(usize, f_choices.len)];
        try all_pats.append(gpa, .{ .pat = try gpa.dupe(u8, pat_buf.items), .flags = f, .owned = true });
    }

    var subj_buf: std.ArrayList(u8) = .empty;
    defer subj_buf.deinit(gpa);

    for (all_pats.items) |entry| {
        const flags = try Flags.parse(entry.flags);
        const prog = try compile(gpa, entry.pat, flags, null);
        defer prog.release();

        const num_slots = 2 * (@as(usize, prog.group_count) + 1);
        var dfa_slots: [2 * (Limits.max_captures + 1)]usize = undefined;
        var pike_slots: [2 * (Limits.max_captures + 1)]usize = undefined;
        const ds = dfa_slots[0..num_slots];
        const ps = pike_slots[0..num_slots];

        for (0..8) |_| {
            subj_buf.clearRetainingCapacity();
            const n_tokens = rng.uintLessThan(usize, 18);
            for (0..n_tokens) |_| {
                try subj_buf.appendSlice(gpa, alphabet[rng.uintLessThan(usize, alphabet.len)]);
            }
            const subj = subj_buf.items;

            // 1. Compare isMatch at start_byte = 0
            const d_is = try isMatch(gpa, prog, subj, 0, .{});
            var tmp2: [2]usize = undefined;
            const p_is = try pikevm.execute(
                gpa,
                prog,
                .{ .subject = subj, .start = 0, .end = subj.len, .anchored = false },
                &tmp2,
                null,
                null,
            );
            try testing.expectEqual(p_is, d_is);

            // 2. Compare full global findNext iteration (including captures + empty-match advance!)
            var d_cur = IterCursor.init(0);
            var p_next: usize = 0;
            var p_prev_ne: usize = std.math.maxInt(usize);
            var p_done = false;

            while (true) {
                const d_hit = try findNext(gpa, prog, subj, &d_cur, ds, .{});
                var p_hit = false;
                if (!p_done and p_next <= subj.len) {
                    while (true) {
                        const ok = try pikevm.execute(
                            gpa,
                            prog,
                            .{ .subject = subj, .start = p_next, .end = subj.len, .anchored = false },
                            ps,
                            null,
                            null,
                        );
                        if (!ok) {
                            p_done = true;
                            break;
                        }
                        if (ps[0] == ps[1] and ps[0] == p_prev_ne) {
                            if (ps[1] >= subj.len) {
                                p_done = true;
                                break;
                            }
                            p_next = ps[1] + pikevm.utf8StepLen(subj, ps[1]);
                            p_prev_ne = std.math.maxInt(usize);
                            continue;
                        }
                        p_hit = true;
                        if (ps[0] == ps[1]) {
                            p_prev_ne = std.math.maxInt(usize);
                            if (ps[1] >= subj.len) {
                                p_done = true;
                            } else {
                                p_next = ps[1] + pikevm.utf8StepLen(subj, ps[1]);
                            }
                        } else {
                            p_prev_ne = ps[1];
                            p_next = ps[1];
                        }
                        break;
                    }
                }
                try testing.expectEqual(p_hit, d_hit);
                if (!d_hit) break;
                try testing.expectEqualSlices(usize, ps, ds);
            }
        }
    }
}

test "regex: full-subject boundary assertions with narrowed PikeVM bounds" {
    const prog = try compile(testing.allocator, "\\bfoo\\b", .{}, null);
    defer prog.release();
    var slots: [2]usize = undefined;

    // Inside "xfooy", bytes [1..4] are "foo", but true neighbors 'x' and 'y' are word chars!
    // Narrowed PikeVM receives full subject + bounds [1..4] -> MUST NOT match!
    try testing.expect(!try pikevm.execute(
        testing.allocator,
        prog,
        .{ .subject = "xfooy", .start = 1, .end = 4, .anchored = true },
        &slots,
        null,
        null,
    ));

    // Inside " foo ", bytes [1..4] are "foo" surrounded by spaces -> MUST match!
    try testing.expect(try pikevm.execute(
        testing.allocator,
        prog,
        .{ .subject = " foo ", .start = 1, .end = 4, .anchored = true },
        &slots,
        null,
        null,
    ));
    try testing.expectEqual(@as(usize, 1), slots[0]);
    try testing.expectEqual(@as(usize, 4), slots[1]);
}

test "regex: meta strategy selects OnePass, BoundedBacktracker, and PikeVM appropriately" {
    const gpa = testing.allocator;

    // 1. One-pass pattern: `(\w+)=(\d+)` must select OnePass (0 backtrack, 0 pikevm).
    {
        const prog = try compile(gpa, "(\\w+)=(\\d+)", .{}, null);
        defer prog.release();
        var stats: Stats = .{};
        var slots: [6]usize = undefined;
        const ok = try findSlots(gpa, prog, "foo=123 bar=456", 0, &slots, .{ .stats = &stats });
        try testing.expect(ok);
        try testing.expectEqualSlices(usize, &.{ 0, 7, 0, 3, 4, 7 }, &slots);
        try testing.expectEqual(@as(u64, 1), stats.onepass_calls);
        try testing.expectEqual(@as(u64, 0), stats.backtrack_calls);
        try testing.expectEqual(@as(u64, 0), stats.pikevm_calls);
    }

    // 2. Non-one-pass pattern with short match: `([a-z]+)_(\w+)(\d+)=(\d+)` must select BoundedBacktracker.
    {
        const prog = try compile(gpa, "([a-z]+)_(\\w+)(\\d+)=(\\d+)", .{}, null);
        defer prog.release();
        var stats: Stats = .{};
        var slots: [10]usize = undefined;
        const ok = try findSlots(gpa, prog, "abc_def123=456", 0, &slots, .{ .stats = &stats });
        try testing.expect(ok);
        try testing.expectEqualSlices(usize, &.{ 0, 14, 0, 3, 4, 9, 9, 10, 11, 14 }, &slots);
        try testing.expectEqual(@as(u64, 0), stats.onepass_calls);
        try testing.expectEqual(@as(u64, 1), stats.backtrack_calls);
        try testing.expectEqual(@as(u64, 0), stats.pikevm_calls);
    }

    // 3. Non-one-pass pattern whose match exceeds maxBacktrackLen() must fall back to PikeVM.
    {
        const prog = try compile(gpa, "(\\w+)(\\d+)", .{}, null);
        defer prog.release();
        // Tighten transient cache cap to 16 bytes so maxBacktrackLen() is tiny.
        prog.max_dfa_cache_bytes = 256;
        var buf: [512]u8 = undefined;
        @memset(buf[0..511], 'a');
        buf[511] = '9';
        var stats: Stats = .{};
        var slots: [6]usize = undefined;
        const ok = try findSlots(gpa, prog, &buf, 0, &slots, .{ .stats = &stats });
        try testing.expect(ok);
        try testing.expectEqualSlices(usize, &.{ 0, 512, 0, 511, 511, 512 }, &slots);
        try testing.expectEqual(@as(u64, 0), stats.onepass_calls);
        try testing.expectEqual(@as(u64, 0), stats.backtrack_calls);
        try testing.expectEqual(@as(u64, 1), stats.pikevm_calls);
    }
}

test "regex: OnePass and BoundedBacktracker honor outside-window assertions" {
    const gpa = testing.allocator;

    // One-pass with \b: `(\bfoo\b)`
    {
        const prog = try compile(gpa, "\\b(foo)\\b", .{}, null);
        defer prog.release();
        const d = (try prog.ensureDfa()).?;
        const op = (try d.ensureOnePass(prog)).?;
        var slots: [4]usize = undefined;
        try testing.expect(!try op.searchSlots(&d.nfa.byte_classes, &d.onepass_cache, "xfooy", 1, 4, &slots, null, null));
        try testing.expect(try op.searchSlots(&d.nfa.byte_classes, &d.onepass_cache, " foo ", 1, 4, &slots, null, null));
        try testing.expectEqualSlices(usize, &.{ 1, 4, 1, 4 }, &slots);
    }

    // BoundedBacktracker with \b, ^, $ outside window
    {
        const prog = try compile(gpa, "\\b(f\\w*o)\\b", .{}, null);
        defer prog.release();
        const d = (try prog.ensureDfa()).?;
        var slots: [4]usize = undefined;
        try testing.expect(!try backtrack.trySearchSlots(
            gpa,
            &d.nfa,
            prog.anchored_start,
            prog.literal_prefix,
            d.backtrackCapacityBytes(),
            &d.backtrack_cache,
            "xfooy",
            1,
            4,
            true,
            &slots,
            null,
            null,
        ));
        try testing.expect(try backtrack.trySearchSlots(
            gpa,
            &d.nfa,
            prog.anchored_start,
            prog.literal_prefix,
            d.backtrackCapacityBytes(),
            &d.backtrack_cache,
            " foo ",
            1,
            4,
            true,
            &slots,
            null,
            null,
        ));
        try testing.expectEqualSlices(usize, &.{ 1, 4, 1, 4 }, &slots);
    }
}

test "regex: differential equivalence of OnePass and BoundedBacktracker vs PikeVM" {
    const gpa = testing.allocator;
    const patterns = [_][]const u8{
        "(\\w+)=(\\d+)",
        "(\\d{4})-(\\d{2})-(\\d{2})",
        "([a-z]+)_(\\w+)(\\d+)=(\\d+)",
        "(a|ab)(b|bc)",
        "(a+?)(a+)",
        "((?:a|b)+?)(b+)",
        "(?:(a)|(b))+",
        "(a(b)?)+",
        "(a(b))?a",
        "^(\\w+)\\s+(\\w+)$",
        "\\b(\\w+)\\b",
        "([\\u{00E9}a-z]+)=(\\d+)",
        "(.*?):(.*)",
        "(x?)\\b(\\w*)",
        "^(a+)\\z",
        "([a-z]+)?-([0-9]+)?",
    };
    const subjects = [_][]const u8{
        "",
        "key1=42",
        "2026-12-28",
        "abc_def123=456",
        "abbc",
        "aaaa",
        "abba",
        "aba",
        "foo bar",
        "caf\xc3\xa9=99",
        "k:v:z",
        "a-1",
        "-",
        "hello",
    };

    for (patterns) |pat| {
        const prog = try compile(gpa, pat, .{ .multiline = true }, null);
        defer prog.release();
        const d = (try prog.ensureDfa()).?;
        const maybe_op = try d.ensureOnePass(prog);
        const nslots = (@as(usize, prog.group_count) + 1) * 2;
        const p_slots = try gpa.alloc(usize, nslots);
        defer gpa.free(p_slots);
        const bt_slots = try gpa.alloc(usize, nslots);
        defer gpa.free(bt_slots);
        const op_slots = try gpa.alloc(usize, nslots);
        defer gpa.free(op_slots);

        for (subjects) |subj| {
            // Anchored at 0: compare PikeVM vs BoundedBacktracker vs OnePass (if built)
            const p_ok = try pikevm.execute(gpa, prog, .{
                .subject = subj,
                .start = 0,
                .end = subj.len,
                .anchored = true,
            }, p_slots, null, null);
            const bt_ok = try backtrack.trySearchSlots(
                gpa,
                &d.nfa,
                prog.anchored_start,
                prog.literal_prefix,
                d.backtrackCapacityBytes(),
                &d.backtrack_cache,
                subj,
                0,
                subj.len,
                true,
                bt_slots,
                null,
                null,
            );
            try testing.expectEqual(p_ok, bt_ok);
            if (p_ok) try testing.expectEqualSlices(usize, p_slots, bt_slots);

            if (maybe_op) |op| {
                const op_ok = try op.searchSlots(
                    &d.nfa.byte_classes,
                    &d.onepass_cache,
                    subj,
                    0,
                    subj.len,
                    op_slots,
                    null,
                    null,
                );
                try testing.expectEqual(p_ok, op_ok);
                if (p_ok) try testing.expectEqualSlices(usize, p_slots, op_slots);
            }

            // Unanchored: compare PikeVM vs BoundedBacktracker
            const p_un = try pikevm.execute(gpa, prog, .{
                .subject = subj,
                .start = 0,
                .end = subj.len,
                .anchored = false,
            }, p_slots, null, null);
            const bt_un = try backtrack.trySearchSlots(
                gpa,
                &d.nfa,
                prog.anchored_start,
                prog.literal_prefix,
                d.backtrackCapacityBytes(),
                &d.backtrack_cache,
                subj,
                0,
                subj.len,
                false,
                bt_slots,
                null,
                null,
            );
            try testing.expectEqual(p_un, bt_un);
            if (p_un) try testing.expectEqualSlices(usize, p_slots, bt_slots);
        }
    }
}

test "regex: PollHook interrupts OnePass and BoundedBacktracker mid-search" {
    const gpa = testing.allocator;
    const Ctx = struct {
        calls: usize = 0,
        fn check(raw: *anyopaque) PollError!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.Interrupted;
        }
    };

    const big = try gpa.alloc(u8, 12_000);
    defer gpa.free(big);
    @memset(big, 'a');

    // OnePass interrupt
    {
        const prog = try compile(gpa, "^(a+)$", .{}, null);
        defer prog.release();
        const d = (try prog.ensureDfa()).?;
        const op = (try d.ensureOnePass(prog)).?;
        var ctx = Ctx{};
        var slots: [4]usize = undefined;
        try testing.expectError(error.Interrupted, op.searchSlots(
            &d.nfa.byte_classes,
            &d.onepass_cache,
            big,
            0,
            big.len,
            &slots,
            .{ .ctx = &ctx, .check = Ctx.check },
            null,
        ));
        try testing.expectEqual(@as(usize, 1), ctx.calls);
    }

    // BoundedBacktracker interrupt
    {
        const prog = try compile(gpa, "^(a+)(a+)$", .{}, null);
        defer prog.release();
        const d = (try prog.ensureDfa()).?;
        var ctx = Ctx{};
        var slots: [6]usize = undefined;
        try testing.expectError(error.Interrupted, backtrack.trySearchSlots(
            gpa,
            &d.nfa,
            prog.anchored_start,
            prog.literal_prefix,
            d.backtrackCapacityBytes(),
            &d.backtrack_cache,
            big,
            0,
            big.len,
            true,
            &slots,
            .{ .ctx = &ctx, .check = Ctx.check },
            null,
        ));
        try testing.expectEqual(@as(usize, 1), ctx.calls);
    }
}

test "regex: nullable repetition matches Rust 1.13.2 semantics (rust-lang/regex#779)" {
    const gpa = testing.allocator;
    const Case = struct {
        pat: []const u8,
        subj: []const u8,
        slots: []const isize,
    };
    const cases = [_]Case{
        .{ .pat = "(a*?)*", .subj = "aaa", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a??)*", .subj = "aaa", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a*)*", .subj = "aaa", .slots = &.{ 0, 3, 0, 3 } },
        .{ .pat = "(a*)*", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a*)*", .subj = "", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "()*", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a*?)*", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a*)+", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a*)?", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a?)*", .subj = "aaa", .slots = &.{ 0, 3, 2, 3 } },
        .{ .pat = "(a*){0,2}", .subj = "b", .slots = &.{ 0, 0, 0, 0 } },
        .{ .pat = "(a?){0,2}?", .subj = "aa", .slots = &.{ 0, 0, -1, -1 } },
        .{ .pat = "(a|ab)*", .subj = "abab", .slots = &.{ 0, 1, 0, 1 } },
        .{ .pat = "(a|aa)*", .subj = "aaaa", .slots = &.{ 0, 4, 3, 4 } },
        .{ .pat = "(aa|a)*", .subj = "aaaa", .slots = &.{ 0, 4, 2, 4 } },
    };

    for (cases) |c| {
        for ([_]bool{ false, true }) |tiny| {
            const prog = try compile(gpa, c.pat, .{}, null);
            defer prog.release();
            if (tiny) prog.max_dfa_cache_bytes = 1;

            const nslots: usize = 2 * (@as(usize, prog.group_count) + 1);
            var fs_buf: [16]usize = undefined;
            var ps_buf: [16]usize = undefined;
            const fs = fs_buf[0..nslots];
            const ps = ps_buf[0..nslots];

            const f_ok = try findSlots(gpa, prog, c.subj, 0, fs, .{});
            const p_ok = try pikevm.execute(gpa, prog, .{
                .subject = c.subj,
                .start = 0,
                .end = c.subj.len,
                .anchored = false,
            }, ps, null, null);
            try testing.expect(f_ok);
            try testing.expect(p_ok);
            try testing.expectEqualSlices(usize, fs, ps);
            try testing.expectEqual(c.slots.len, nslots);
            for (fs, c.slots) |got, want| {
                if (want < 0) {
                    try testing.expectEqual(unset_slot, got);
                } else {
                    try testing.expectEqual(@as(usize, @intCast(want)), got);
                }
            }
        }
    }
}

test "regex: invalid UTF-8 agrees across PikeVM, DFA, Backtracker, and OnePass" {
    const gpa = testing.allocator;
    const Case = struct {
        pat: []const u8,
        flags: Flags = .{},
        subj: []const u8,
        want: ?[2]usize,
    };
    const cases = [_]Case{
        .{ .pat = ".", .subj = "\xff", .want = null },
        .{ .pat = ".", .flags = .{ .dot_all = true }, .subj = "\xff", .want = null },
        .{ .pat = "[^a]", .subj = "\xff", .want = null },
        .{ .pat = "\xef\xbf\xbd", .subj = "\xff", .want = null },
        .{ .pat = "\xef\xbf\xbd", .subj = "x\xef\xbf\xbdy", .want = .{ 1, 4 } },
        .{ .pat = ".", .subj = "\xffa", .want = .{ 1, 2 } },
        .{ .pat = "a", .subj = "\xc3a", .want = .{ 1, 2 } },
        .{ .pat = ".", .subj = "\xc3a", .want = .{ 1, 2 } },
        .{ .pat = ".", .subj = "\xed\xa0\x80", .want = null }, // encoded surrogate
        .{ .pat = ".", .subj = "\xc0\xaf", .want = null }, // overlong
        .{ .pat = "x.y", .subj = "x\xffy", .want = null },
        .{ .pat = "(.)+", .subj = "ab\xffcd", .want = .{ 0, 2 } },
    };

    for (cases) |c| {
        for ([_]bool{ false, true }) |tiny| {
            const prog = try compile(gpa, c.pat, c.flags, null);
            defer prog.release();
            if (tiny) prog.max_dfa_cache_bytes = 1;

            const nslots: usize = 2 * (@as(usize, prog.group_count) + 1);
            var fs_buf: [16]usize = undefined;
            var ps_buf: [16]usize = undefined;
            const fs = fs_buf[0..nslots];
            const ps = ps_buf[0..nslots];

            const f_ok = try findSlots(gpa, prog, c.subj, 0, fs, .{});
            const p_ok = try pikevm.execute(gpa, prog, .{
                .subject = c.subj,
                .start = 0,
                .end = c.subj.len,
                .anchored = false,
            }, ps, null, null);
            const im = try isMatch(gpa, prog, c.subj, 0, .{});

            try testing.expectEqual(f_ok, p_ok);
            try testing.expectEqual(f_ok, im);
            if (c.want) |w| {
                try testing.expect(f_ok);
                try testing.expectEqual(w[0], fs[0]);
                try testing.expectEqual(w[1], fs[1]);
                try testing.expectEqualSlices(usize, fs, ps);
            } else {
                try testing.expect(!f_ok);
            }
        }
    }
}

test "regex: non-multiple-of-8 max_dfa_cache_bytes never hits HaystackTooLong unreachable" {
    const gpa = testing.allocator;
    const budgets = [_]usize{ 0, 1, 3, 7, 9, 15, 17, 31 };
    const pats = [_][]const u8{ "(a+)(b+)", "(a|b)+c", "(\\w+)=(\\d+)", "(a*?)*" };
    const subj = "aaabbb key1=42 aabbc";

    for (budgets) |budget| {
        for (pats) |pat| {
            const prog = try compile(gpa, pat, .{}, null);
            defer prog.release();
            prog.max_dfa_cache_bytes = budget;

            const nslots: usize = 2 * (@as(usize, prog.group_count) + 1);
            var fs_buf: [16]usize = undefined;
            var ps_buf: [16]usize = undefined;
            const fs = fs_buf[0..nslots];
            const ps = ps_buf[0..nslots];

            const f_ok = try findSlots(gpa, prog, subj, 0, fs, .{});
            const p_ok = try pikevm.execute(gpa, prog, .{
                .subject = subj,
                .start = 0,
                .end = subj.len,
                .anchored = false,
            }, ps, null, null);
            try testing.expectEqual(p_ok, f_ok);
            if (f_ok) try testing.expectEqualSlices(usize, ps, fs);
        }
    }
}
