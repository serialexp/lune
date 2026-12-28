//! Recursive-descent regex parser producing an arena-allocated AST.
//!
//! Implements the RE2 / Rust `regex` subset in doc 96 §1.4 and §1.5:
//! - Unicode scalar values with `CaseFolding.txt` `C + S` closure under `(?i)`
//! - ASCII shorthands `\d`, `\w`, `\s`, `\b` (Q2 = A)
//! - Named groups `(?<name>...)`, non-capturing `(?:...)`, inline flags `(?ims)`/`(?ims:...)`
//! - Loud, offset-tagged refusal of backreferences, lookaround, possessive/atomic,
//!   POSIX collating/equivalence classes, unrecognized `\letter`, malformed quantifiers,
//!   surrogates, and out-of-range escapes.

const std = @import("std");
const ucd = @import("../gen/unicode_case.zig");
const types = @import("types.zig");

const Flags = types.Flags;
const Limits = types.Limits;
const CompileError = types.CompileError;
const CompileDiag = types.CompileDiag;
const Range = types.Range;
const AssertKind = types.AssertKind;

pub const Node = union(enum) {
    empty: void,
    char: u21,
    char_class: []const Range,
    any_char: void,
    any_char_not_nl: void,
    assert: AssertKind,
    concat: []const *const Node,
    alt: []const *const Node,
    repeat: struct {
        child: *const Node,
        min: u32,
        max: ?u32, // null = unbounded
        greedy: bool,
    },
    capture: struct {
        index: u16, // 1-based capture index
        child: *const Node,
    },
};

pub const ParseResult = struct {
    root: *const Node,
    group_count: u16,
    group_names: []const ?[]const u8,
    uses_case_folding: bool,
};

// Fixed ASCII shorthand range slices.
const digit_ranges = [_]Range{.{ .lo = '0', .hi = '9' }};
const word_ranges = [_]Range{
    .{ .lo = '0', .hi = '9' },
    .{ .lo = 'A', .hi = 'Z' },
    .{ .lo = '_', .hi = '_' },
    .{ .lo = 'a', .hi = 'z' },
};
const space_ranges = [_]Range{
    .{ .lo = 0x09, .hi = 0x0D }, // \t \n \v \f \r
    .{ .lo = ' ', .hi = ' ' },
};
const not_digit_ranges = [_]Range{
    .{ .lo = 0x0000, .hi = '0' - 1 },
    .{ .lo = '9' + 1, .hi = 0xD7FF },
    .{ .lo = 0xE000, .hi = 0x10FFFF },
};
const not_word_ranges = [_]Range{
    .{ .lo = 0x0000, .hi = '0' - 1 },
    .{ .lo = '9' + 1, .hi = 'A' - 1 },
    .{ .lo = 'Z' + 1, .hi = '_' - 1 },
    .{ .lo = '_' + 1, .hi = 'a' - 1 },
    .{ .lo = 'z' + 1, .hi = 0xD7FF },
    .{ .lo = 0xE000, .hi = 0x10FFFF },
};
const not_space_ranges = [_]Range{
    .{ .lo = 0x0000, .hi = 0x08 },
    .{ .lo = 0x0E, .hi = ' ' - 1 },
    .{ .lo = ' ' + 1, .hi = 0xD7FF },
    .{ .lo = 0xE000, .hi = 0x10FFFF },
};

pub fn parse(
    arena: std.mem.Allocator,
    pattern: []const u8,
    initial_flags: Flags,
    diag: ?*CompileDiag,
) CompileError!ParseResult {
    if (pattern.len > Limits.max_pattern_bytes) {
        if (diag) |d| d.set(0, "pattern exceeds maximum length of {d} bytes", .{Limits.max_pattern_bytes});
        return error.PatternTooLong;
    }
    if (!std.unicode.utf8ValidateSlice(pattern)) {
        if (diag) |d| d.set(0, "pattern is not valid UTF-8", .{});
        return error.SyntaxError;
    }

    var p = Parser{
        .arena = arena,
        .src = pattern,
        .pos = 0,
        .flags = initial_flags,
        .uses_case_folding = initial_flags.case_insensitive,
        .depth = 0,
        .group_count = 0,
        .group_names = .empty,
        .diag = diag,
    };

    const root = try p.parseAlternation();
    if (p.pos < p.src.len) {
        if (p.src[p.pos] == ')') {
            p.fail(p.pos, "unmatched closing ')' at byte {d}", .{p.pos});
        } else {
            p.fail(p.pos, "unexpected character at byte {d}", .{p.pos});
        }
        return error.SyntaxError;
    }

    return .{
        .root = root,
        .group_count = p.group_count,
        .group_names = p.group_names.items,
        .uses_case_folding = p.uses_case_folding,
    };
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize,
    flags: Flags,
    uses_case_folding: bool,
    depth: u32,
    group_count: u16,
    group_names: std.ArrayList(?[]const u8),
    diag: ?*CompileDiag,

    fn fail(self: *Parser, offset: usize, comptime fmt: []const u8, args: anytype) void {
        if (self.diag) |d| d.set(offset, fmt, args);
    }

    fn allocNode(self: *Parser, node: Node) CompileError!*const Node {
        const ptr = try self.arena.create(Node);
        ptr.* = node;
        return ptr;
    }

    fn enterDepth(self: *Parser, offset: usize) CompileError!void {
        if (self.depth >= Limits.max_nesting_depth) {
            self.fail(offset, "pattern nesting exceeds maximum depth {d} at byte {d}", .{ Limits.max_nesting_depth, offset });
            return error.NestingTooDeep;
        }
        self.depth += 1;
    }

    fn leaveDepth(self: *Parser) void {
        self.depth -= 1;
    }

    fn nextCodepoint(self: *Parser) u21 {
        const len = std.unicode.utf8ByteSequenceLength(self.src[self.pos]) catch unreachable;
        const cp = std.unicode.utf8Decode(self.src[self.pos .. self.pos + len]) catch unreachable;
        self.pos += len;
        return cp;
    }

    fn parseAlternation(self: *Parser) CompileError!*const Node {
        var branches: std.ArrayList(*const Node) = .empty;
        const first = try self.parseConcat();
        if (self.pos >= self.src.len or self.src[self.pos] != '|') {
            return first;
        }
        try branches.append(self.arena, first);
        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const branch = try self.parseConcat();
            try branches.append(self.arena, branch);
        }
        return try self.allocNode(.{ .alt = branches.items });
    }

    fn parseConcat(self: *Parser) CompileError!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (self.pos < self.src.len) {
            const b = self.src[self.pos];
            if (b == '|' or b == ')') break;
            const atom = try self.parseQuantified();
            if (atom.* != .empty) {
                try items.append(self.arena, atom);
            }
        }
        return switch (items.items.len) {
            0 => try self.allocNode(.empty),
            1 => items.items[0],
            else => try self.allocNode(.{ .concat = items.items }),
        };
    }

    fn parseQuantified(self: *Parser) CompileError!*const Node {
        const atom_pos = self.pos;
        const atom = try self.parseAtom();

        // Check for quantifier following this atom.
        if (self.pos >= self.src.len) return atom;
        const b = self.src[self.pos];
        if (b != '*' and b != '+' and b != '?' and b != '{') return atom;

        // Disallow quantifying bare inline flag directives (which return .empty)
        // or zero-width assertions? Wait: in RE2/Rust regex, quantifying bare `(?i)*`
        // is a syntax error ("nothing to repeat"). Quantifying empty `()*` IS allowed
        // because `()` produces `.capture` (or `(?:)`). Let's check `atom.* == .empty`
        // (only produced by bare `(?ims)` flag switches).
        if (atom.* == .empty) {
            self.fail(self.pos, "nothing to repeat before '{c}' at byte {d}", .{ b, self.pos });
            return error.SyntaxError;
        }
        if (atom.* == .assert) {
            self.fail(self.pos, "cannot quantify assertion at byte {d}", .{self.pos});
            return error.SyntaxError;
        }

        const q = try self.parseQuantifier();
        var greedy = true;
        if (self.pos < self.src.len) {
            if (self.src[self.pos] == '?') {
                greedy = false;
                self.pos += 1;
            } else if (self.src[self.pos] == '+') {
                self.fail(self.pos, "possessive quantifiers are not supported at byte {d}", .{self.pos});
                return error.UnsupportedConstruct;
            }
        }

        // Reject chained ungrouped quantifiers like `a**`, `a+*`, `a{1,2}+`, `a*?+`.
        if (self.pos < self.src.len) {
            const next_b = self.src[self.pos];
            if (next_b == '*' or next_b == '+' or next_b == '?' or next_b == '{') {
                if (next_b == '+') {
                    self.fail(self.pos, "possessive or chained quantifier '+' at byte {d}", .{self.pos});
                    return error.SyntaxError;
                }
                self.fail(self.pos, "chained quantifier '{c}' without grouping at byte {d}", .{ next_b, self.pos });
                return error.SyntaxError;
            }
        }
        _ = atom_pos;
        return try self.allocNode(.{ .repeat = .{
            .child = atom,
            .min = q.min,
            .max = q.max,
            .greedy = greedy,
        } });
    }

    const Quant = struct { min: u32, max: ?u32 };

    fn parseQuantifier(self: *Parser) CompileError!Quant {
        const qpos = self.pos;
        const b = self.src[self.pos];
        self.pos += 1;
        switch (b) {
            '*' => return .{ .min = 0, .max = null },
            '+' => return .{ .min = 1, .max = null },
            '?' => return .{ .min = 0, .max = 1 },
            '{' => {
                // Must be `{n}`, `{n,}`, or `{n,m}` with decimal digits, 0 <= n <= m <= 1000.
                const min_val = self.parseUint() orelse {
                    self.fail(qpos, "malformed repetition quantifier '{{...}}' at byte {d}", .{qpos});
                    return error.SyntaxError;
                };
                if (min_val > Limits.max_quantifier) {
                    self.fail(qpos, "quantifier bound {d} exceeds limit {d} at byte {d}", .{ min_val, Limits.max_quantifier, qpos });
                    return error.QuantifierTooLarge;
                }
                if (self.pos >= self.src.len) {
                    self.fail(qpos, "unclosed repetition quantifier '{{' at byte {d}", .{qpos});
                    return error.SyntaxError;
                }
                if (self.src[self.pos] == '}') {
                    self.pos += 1;
                    return .{ .min = min_val, .max = min_val };
                }
                if (self.src[self.pos] != ',') {
                    self.fail(qpos, "malformed repetition quantifier '{{...}}' at byte {d}", .{qpos});
                    return error.SyntaxError;
                }
                self.pos += 1; // skip ','
                if (self.pos >= self.src.len) {
                    self.fail(qpos, "unclosed repetition quantifier '{{' at byte {d}", .{qpos});
                    return error.SyntaxError;
                }
                if (self.src[self.pos] == '}') {
                    self.pos += 1;
                    return .{ .min = min_val, .max = null };
                }
                const max_val = self.parseUint() orelse {
                    self.fail(qpos, "malformed repetition quantifier '{{...}}' at byte {d}", .{qpos});
                    return error.SyntaxError;
                };
                if (self.pos >= self.src.len or self.src[self.pos] != '}') {
                    self.fail(qpos, "unclosed or malformed repetition quantifier '{{...}}' at byte {d}", .{qpos});
                    return error.SyntaxError;
                }
                self.pos += 1; // skip '}'
                if (max_val > Limits.max_quantifier) {
                    self.fail(qpos, "quantifier bound {d} exceeds limit {d} at byte {d}", .{ max_val, Limits.max_quantifier, qpos });
                    return error.QuantifierTooLarge;
                }
                if (max_val < min_val) {
                    self.fail(qpos, "quantifier max {d} is less than min {d} at byte {d}", .{ max_val, min_val, qpos });
                    return error.SyntaxError;
                }
                return .{ .min = min_val, .max = max_val };
            },
            else => unreachable,
        }
    }

    fn parseUint(self: *Parser) ?u32 {
        const start = self.pos;
        var val: u64 = 0;
        while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
            val = val * 10 + (self.src[self.pos] - '0');
            if (val > 1_000_000) {
                // Consume remaining digits so caller gets clean QuantifierTooLarge.
                while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
                    self.pos += 1;
                }
                return std.math.maxInt(u32);
            }
            self.pos += 1;
        }
        if (self.pos == start) return null;
        return @intCast(val);
    }

    fn parseAtom(self: *Parser) CompileError!*const Node {
        const start = self.pos;
        const b = self.src[self.pos];
        switch (b) {
            '*', '+', '?', '{' => {
                self.fail(start, "nothing to repeat before '{c}' at byte {d}", .{ b, start });
                return error.SyntaxError;
            },
            '}' => {
                // Lone `}` is a literal in RE2/Rust regex.
                self.pos += 1;
                return try self.allocNode(.{ .char = '}' });
            },
            ']' => {
                // Lone `]` outside `[...]` is a literal in RE2/Rust regex.
                self.pos += 1;
                return try self.allocNode(.{ .char = ']' });
            },
            '.' => {
                self.pos += 1;
                return try self.allocNode(if (self.flags.dot_all) .any_char else .any_char_not_nl);
            },
            '^' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = if (self.flags.multiline) .start_line else .start_text });
            },
            '$' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = if (self.flags.multiline) .end_line else .end_text });
            },
            '(' => return try self.parseGroup(),
            '[' => return try self.parseCharClass(),
            '\\' => return try self.parseEscapeAtom(),
            else => {
                const cp = self.nextCodepoint();
                return try self.makeLiteralNode(cp);
            },
        }
    }

    fn makeLiteralNode(self: *Parser, cp: u21) CompileError!*const Node {
        if (!self.flags.case_insensitive) {
            return try self.allocNode(.{ .char = cp });
        }
        const eq = ucd.foldEquiv(cp);
        if (eq.len <= 1) {
            return try self.allocNode(.{ .char = cp });
        }
        var ranges: std.ArrayList(Range) = .empty;
        for (eq) |m| {
            try ranges.append(self.arena, .{ .lo = m, .hi = m });
        }
        try types.normalizeRanges(self.arena, &ranges);
        return try self.allocNode(.{ .char_class = ranges.items });
    }

    fn parseGroup(self: *Parser) CompileError!*const Node {
        const gpos = self.pos;
        try self.enterDepth(gpos);
        defer self.leaveDepth();

        self.pos += 1; // skip '('
        if (self.pos >= self.src.len) {
            self.fail(gpos, "unclosed group '(' at byte {d}", .{gpos});
            return error.SyntaxError;
        }

        if (self.src[self.pos] != '?') {
            // Ordinary numbered capturing group `(...)`.
            const idx = try self.allocCapture(null, gpos);
            const saved_flags = self.flags;
            defer self.flags = saved_flags;
            const child = try self.parseAlternation();
            if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                self.fail(gpos, "unclosed group '(' at byte {d}", .{gpos});
                return error.SyntaxError;
            }
            self.pos += 1;
            return try self.allocNode(.{ .capture = .{ .index = idx, .child = child } });
        }

        // `(?...`
        self.pos += 1; // skip '?'
        if (self.pos >= self.src.len) {
            self.fail(gpos, "unclosed group '(?' at byte {d}", .{gpos});
            return error.SyntaxError;
        }

        const c = self.src[self.pos];
        switch (c) {
            ':' => {
                // Non-capturing group `(?:...)`.
                self.pos += 1;
                const saved_flags = self.flags;
                defer self.flags = saved_flags;
                const child = try self.parseAlternation();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                    self.fail(gpos, "unclosed non-capturing group '(?:' at byte {d}", .{gpos});
                    return error.SyntaxError;
                }
                self.pos += 1;
                // Keep empty `(?:)` distinct from bare `(?i)` by wrapping only if needed?
                // Actually `(?:)*` is valid in RE2; wait — if we return `.concat(&.{})` for `(?:)`,
                // `parseQuantified` sees `.concat` instead of `.empty`! That cleanly distinguishes
                // bare `(?i)` (unquantifiable) from `(?:)` (quantifiable empty group).
                if (child.* == .empty) {
                    return try self.allocNode(.{ .concat = &.{} });
                }
                return child;
            },
            '<' => {
                // Named group `(?<name>...)` OR refused lookbehind `(?<=...)` / `(?<!...)`.
                if (self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '=' or self.src[self.pos + 1] == '!')) {
                    self.fail(gpos, "lookbehind assertions are not supported at byte {d}", .{gpos});
                    return error.UnsupportedConstruct;
                }
                self.pos += 1; // skip '<'
                const name_start = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != '>') {
                    self.pos += 1;
                }
                if (self.pos >= self.src.len) {
                    self.fail(gpos, "unclosed group name '(?<' at byte {d}", .{gpos});
                    return error.SyntaxError;
                }
                const name = self.src[name_start..self.pos];
                self.pos += 1; // skip '>'
                if (!isValidGroupName(name)) {
                    self.fail(name_start, "invalid capture group name '{s}' at byte {d}", .{ name, name_start });
                    return error.InvalidGroupName;
                }
                const idx = try self.allocCapture(name, name_start);
                const saved_flags = self.flags;
                defer self.flags = saved_flags;
                const child = try self.parseAlternation();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                    self.fail(gpos, "unclosed named group '(?<{s}>' at byte {d}", .{ name, gpos });
                    return error.SyntaxError;
                }
                self.pos += 1;
                return try self.allocNode(.{ .capture = .{ .index = idx, .child = child } });
            },
            '=', '!' => {
                self.fail(gpos, "lookahead assertions are not supported at byte {d}", .{gpos});
                return error.UnsupportedConstruct;
            },
            '>' => {
                self.fail(gpos, "atomic groups '(?>...)' are not supported at byte {d}", .{gpos});
                return error.UnsupportedConstruct;
            },
            '(' => {
                self.fail(gpos, "conditional groups '(?(...))' are not supported at byte {d}", .{gpos});
                return error.UnsupportedConstruct;
            },
            'R', '&', '0'...'9' => {
                self.fail(gpos, "recursive patterns are not supported at byte {d}", .{gpos});
                return error.UnsupportedConstruct;
            },
            'P' => {
                self.fail(gpos, "Python-style '(?P...)' syntax is not supported (use '(?<name>...)') at byte {d}", .{gpos});
                return error.UnsupportedConstruct;
            },
            'i', 'm', 's', '-' => {
                // Inline flags `(?ims)` / `(?-ims)` / `(?ims:...)`.
                var new_flags = self.flags;
                var neg = false;
                var saw_flag = false;
                while (self.pos < self.src.len) {
                    const fc = self.src[self.pos];
                    if (fc == ':') {
                        self.pos += 1;
                        if (!saw_flag and neg) {
                            self.fail(gpos, "empty negated inline flags at byte {d}", .{gpos});
                            return error.SyntaxError;
                        }
                        if (new_flags.case_insensitive) self.uses_case_folding = true;
                        const saved_flags = self.flags;
                        self.flags = new_flags;
                        defer self.flags = saved_flags;
                        const child = try self.parseAlternation();
                        if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                            self.fail(gpos, "unclosed scoped flag group at byte {d}", .{gpos});
                            return error.SyntaxError;
                        }
                        self.pos += 1;
                        if (child.* == .empty) return try self.allocNode(.{ .concat = &.{} });
                        return child;
                    } else if (fc == ')') {
                        self.pos += 1;
                        if (!saw_flag) {
                            self.fail(gpos, "empty inline flag group at byte {d}", .{gpos});
                            return error.SyntaxError;
                        }
                        self.flags = new_flags;
                        if (new_flags.case_insensitive) self.uses_case_folding = true;
                        return try self.allocNode(.empty);
                    } else if (fc == '-') {
                        if (neg) {
                            self.fail(self.pos, "duplicate '-' in inline flags at byte {d}", .{self.pos});
                            return error.SyntaxError;
                        }
                        neg = true;
                        self.pos += 1;
                    } else if (fc == 'i') {
                        new_flags.case_insensitive = !neg;
                        saw_flag = true;
                        self.pos += 1;
                    } else if (fc == 'm') {
                        new_flags.multiline = !neg;
                        saw_flag = true;
                        self.pos += 1;
                    } else if (fc == 's') {
                        new_flags.dot_all = !neg;
                        saw_flag = true;
                        self.pos += 1;
                    } else {
                        self.fail(self.pos, "unknown inline flag '{c}' at byte {d}", .{ fc, self.pos });
                        return error.InvalidFlag;
                    }
                }
                self.fail(gpos, "unclosed inline flag group at byte {d}", .{gpos});
                return error.SyntaxError;
            },
            else => {
                self.fail(gpos, "unsupported group syntax '(?{c}' at byte {d}", .{ c, gpos });
                return error.UnsupportedConstruct;
            },
        }
    }

    fn allocCapture(self: *Parser, name: ?[]const u8, offset: usize) CompileError!u16 {
        if (self.group_count >= Limits.max_captures) {
            self.fail(offset, "pattern exceeds maximum of {d} capturing groups at byte {d}", .{ Limits.max_captures, offset });
            return error.TooManyCaptures;
        }
        if (name) |n| {
            for (self.group_names.items) |existing| {
                if (existing) |e| {
                    if (std.mem.eql(u8, e, n)) {
                        self.fail(offset, "duplicate capture group name '{s}' at byte {d}", .{ n, offset });
                        return error.DuplicateGroupName;
                    }
                }
            }
        }
        self.group_count += 1;
        try self.group_names.append(self.arena, name);
        return self.group_count;
    }

    fn isValidGroupName(name: []const u8) bool {
        if (name.len == 0) return false;
        const c0 = name[0];
        if (!((c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z') or c0 == '_')) return false;
        for (name[1..]) |c| {
            if (!types.isAsciiWord(c)) return false;
        }
        return true;
    }

    fn parseEscapeAtom(self: *Parser) CompileError!*const Node {
        const epos = self.pos;
        self.pos += 1; // skip '\'
        if (self.pos >= self.src.len) {
            self.fail(epos, "trailing backslash at end of pattern (byte {d})", .{epos});
            return error.SyntaxError;
        }
        const b = self.src[self.pos];
        switch (b) {
            '1'...'9' => {
                self.fail(epos, "backreference '\\{c}' is not supported at byte {d}", .{ b, epos });
                return error.UnsupportedConstruct;
            },
            'k' => {
                self.fail(epos, "named backreference '\\k' is not supported at byte {d}", .{epos});
                return error.UnsupportedConstruct;
            },
            'K' => {
                self.fail(epos, "'\\K' match reset is not supported at byte {d}", .{epos});
                return error.UnsupportedConstruct;
            },
            'G' => {
                self.fail(epos, "'\\G' anchor is not supported at byte {d}", .{epos});
                return error.UnsupportedConstruct;
            },
            'p', 'P' => {
                self.fail(epos, "Unicode property class '\\{c}' is not supported at byte {d}", .{ b, epos });
                return error.UnsupportedConstruct;
            },
            'A' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = .start_text });
            },
            'z' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = .end_text });
            },
            'b' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = .word_boundary });
            },
            'B' => {
                self.pos += 1;
                return try self.allocNode(.{ .assert = .not_word_boundary });
            },
            'd' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &digit_ranges });
            },
            'D' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &not_digit_ranges });
            },
            'w' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &word_ranges });
            },
            'W' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &not_word_ranges });
            },
            's' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &space_ranges });
            },
            'S' => {
                self.pos += 1;
                return try self.allocNode(.{ .char_class = &not_space_ranges });
            },
            else => {
                const cp = try self.parseCharEscapeBody(epos);
                return try self.makeLiteralNode(cp);
            },
        }
    }

    fn parseCharEscapeBody(self: *Parser, epos: usize) CompileError!u21 {
        const b = self.src[self.pos];
        switch (b) {
            'n' => {
                self.pos += 1;
                return '\n';
            },
            'r' => {
                self.pos += 1;
                return '\r';
            },
            't' => {
                self.pos += 1;
                return '\t';
            },
            'f' => {
                self.pos += 1;
                return 0x0C;
            },
            'v' => {
                self.pos += 1;
                return 0x0B;
            },
            '0' => {
                self.pos += 1;
                return 0;
            },
            'x' => {
                self.pos += 1;
                if (self.pos + 2 > self.src.len) {
                    self.fail(epos, "incomplete \\xHH escape at byte {d}", .{epos});
                    return error.SyntaxError;
                }
                const hi = hexDigit(self.src[self.pos]) orelse {
                    self.fail(epos, "invalid hex digit in \\xHH escape at byte {d}", .{epos});
                    return error.SyntaxError;
                };
                const lo = hexDigit(self.src[self.pos + 1]) orelse {
                    self.fail(epos, "invalid hex digit in \\xHH escape at byte {d}", .{epos});
                    return error.SyntaxError;
                };
                self.pos += 2;
                const val: u21 = (@as(u21, hi) << 4) | lo;
                if (val >= 0x80) {
                    self.fail(epos, "\\xHH escape 0x{X:0>2} exceeds ASCII 0x7F (use \\u{{...}}) at byte {d}", .{ val, epos });
                    return error.SyntaxError;
                }
                return val;
            },
            'u' => {
                self.pos += 1;
                if (self.pos >= self.src.len or self.src[self.pos] != '{') {
                    self.fail(epos, "expected '{{' after \\u at byte {d}", .{epos});
                    return error.SyntaxError;
                }
                self.pos += 1;
                var val: u32 = 0;
                var digits: usize = 0;
                while (self.pos < self.src.len and self.src[self.pos] != '}') {
                    const d = hexDigit(self.src[self.pos]) orelse {
                        self.fail(epos, "invalid hex digit in \\u{{...}} escape at byte {d}", .{epos});
                        return error.SyntaxError;
                    };
                    digits += 1;
                    if (digits <= 8) {
                        val = (val << 4) | d;
                    }
                    self.pos += 1;
                }
                if (self.pos >= self.src.len or self.src[self.pos] != '}' or digits == 0) {
                    self.fail(epos, "malformed \\u{{...}} escape at byte {d}", .{epos});
                    return error.SyntaxError;
                }
                self.pos += 1;
                if (digits > 6 or val > 0x10FFFF) {
                    self.fail(epos, "\\u{{...}} code point exceeds U+10FFFF at byte {d}", .{epos});
                    return error.SyntaxError;
                }
                if (val >= 0xD800 and val <= 0xDFFF) {
                    self.fail(epos, "surrogate code point U+{X:0>4} is not allowed in \\u{{...}} at byte {d}", .{ val, epos });
                    return error.SyntaxError;
                }
                return @intCast(val);
            },
            '1'...'9' => {
                self.fail(epos, "backreference '\\{c}' is not supported at byte {d}", .{ b, epos });
                return error.UnsupportedConstruct;
            },
            else => {
                // ASCII letters not recognized above are refused loudly (doc 96 §1.4).
                if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z')) {
                    self.fail(epos, "unrecognized escape '\\{c}' at byte {d}", .{ b, epos });
                    return error.SyntaxError;
                }
                // Metacharacter / punctuation escape (e.g. `\.`, `\\`, `\[`, `\-`, `\^`, `\$`, etc.).
                return self.nextCodepoint();
            },
        }
    }

    const ClassItem = union(enum) {
        single: u21,
        shorthand: []const Range,
    };

    fn parseClassItem(self: *Parser) CompileError!ClassItem {
        if (self.src[self.pos] != '\\') {
            return .{ .single = self.nextCodepoint() };
        }
        const epos = self.pos;
        self.pos += 1;
        if (self.pos >= self.src.len) {
            self.fail(epos, "trailing backslash in character class at byte {d}", .{epos});
            return error.SyntaxError;
        }
        switch (self.src[self.pos]) {
            'd' => {
                self.pos += 1;
                return .{ .shorthand = &digit_ranges };
            },
            'D' => {
                self.pos += 1;
                return .{ .shorthand = &not_digit_ranges };
            },
            'w' => {
                self.pos += 1;
                return .{ .shorthand = &word_ranges };
            },
            'W' => {
                self.pos += 1;
                return .{ .shorthand = &not_word_ranges };
            },
            's' => {
                self.pos += 1;
                return .{ .shorthand = &space_ranges };
            },
            'S' => {
                self.pos += 1;
                return .{ .shorthand = &not_space_ranges };
            },
            'b', 'B', 'A', 'z' => {
                const c = self.src[self.pos];
                self.fail(epos, "assertion '\\{c}' is not allowed inside character class at byte {d}", .{ c, epos });
                return error.SyntaxError;
            },
            'p', 'P' => {
                const c = self.src[self.pos];
                self.fail(epos, "Unicode property class '\\{c}' is not supported at byte {d}", .{ c, epos });
                return error.UnsupportedConstruct;
            },
            else => return .{ .single = try self.parseCharEscapeBody(epos) },
        }
    }

    fn parseCharClass(self: *Parser) CompileError!*const Node {
        const cpos = self.pos;
        self.pos += 1; // skip '['
        if (self.pos >= self.src.len) {
            self.fail(cpos, "unclosed character class '[' at byte {d}", .{cpos});
            return error.SyntaxError;
        }

        var negated = false;
        if (self.src[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }

        // Collect foldable ranges (explicit chars and lo-hi ranges) separately
        // from ASCII shorthands (\d, \D, \w, \W, \s, \S) so (?i) never folds
        // `\W` into matching `'s'` via `'ſ'`.
        var foldable: std.ArrayList(Range) = .empty;
        var fixed: std.ArrayList(Range) = .empty;
        var first = true;

        while (self.pos < self.src.len) {
            if (!first and self.src[self.pos] == ']') {
                self.pos += 1;
                // Apply C+S case-folding closure to foldable ranges BEFORE complement (doc 96 §1.5).
                if (self.flags.case_insensitive and foldable.items.len > 0) {
                    try closeCaseFold(self.arena, &foldable);
                }
                try foldable.appendSlice(self.arena, fixed.items);
                try types.normalizeRanges(self.arena, &foldable);

                if (negated) {
                    const comp = try types.complementRanges(self.arena, foldable.items);
                    return try self.allocNode(.{ .char_class = comp.items });
                }
                return try self.allocNode(.{ .char_class = foldable.items });
            }
            first = false;

            // Refuse POSIX collating `[.ch.]` and equivalence `[=a=]` classes loudly (doc 96 §1.4).
            if (self.src[self.pos] == '[' and self.pos + 1 < self.src.len and
                (self.src[self.pos + 1] == '.' or self.src[self.pos + 1] == '='))
            {
                self.fail(self.pos, "POSIX collating/equivalence classes are not supported at byte {d}", .{self.pos});
                return error.UnsupportedConstruct;
            }

            const item_pos = self.pos;
            const item = try self.parseClassItem();

            // Check for `lo-hi` range (unless `-` is immediately before `]`).
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                const dash_pos = self.pos;
                self.pos += 1; // skip '-'
                const hi_item = try self.parseClassItem();
                const lo_cp = switch (item) {
                    .single => |cp| cp,
                    .shorthand => {
                        self.fail(item_pos, "character class shorthand cannot start a range at byte {d}", .{item_pos});
                        return error.SyntaxError;
                    },
                };
                const hi_cp = switch (hi_item) {
                    .single => |cp| cp,
                    .shorthand => {
                        self.fail(dash_pos, "character class shorthand cannot end a range at byte {d}", .{dash_pos});
                        return error.SyntaxError;
                    },
                };
                if (lo_cp > hi_cp) {
                    self.fail(item_pos, "character class range out of order at byte {d}", .{item_pos});
                    return error.SyntaxError;
                }
                try foldable.append(self.arena, .{ .lo = lo_cp, .hi = hi_cp });
            } else {
                switch (item) {
                    .single => |cp| try foldable.append(self.arena, .{ .lo = cp, .hi = cp }),
                    .shorthand => |rs| try fixed.appendSlice(self.arena, rs),
                }
            }
        }

        self.fail(cpos, "unclosed character class '[' at byte {d}", .{cpos});
        return error.SyntaxError;
    }
};

/// Close every range in `ranges` under Unicode Simple Case Folding (`CaseFolding.txt` C + S).
/// Runs in O(K_orig * log F + hits), never looping over every code point in `[lo, hi]`.
fn closeCaseFold(arena: std.mem.Allocator, ranges: *std.ArrayList(Range)) error{OutOfMemory}!void {
    try types.normalizeRanges(arena, ranges);
    const orig_len = ranges.items.len;
    var i: usize = 0;
    while (i < orig_len) : (i += 1) {
        const r = ranges.items[i];
        const hits = ucd.foldRangeSlice(r.lo, r.hi);
        for (hits) |entry| {
            for (ucd.foldClassMembers(entry.class_idx)) |member_cp| {
                try ranges.append(arena, .{ .lo = member_cp, .hi = member_cp });
            }
        }
    }
}

fn hexDigit(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}
