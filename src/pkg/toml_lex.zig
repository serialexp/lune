//! Shared strict TOML 1.0 subset lexer for `mahina.toml` and
//! `mahina-packages.lock` (doc 92 §3, §4).
//!
//! Enforces strict TOML 1.0 parity on the subset both files use:
//! - Whole-file UTF-8 validation (`findInvalidUtf8`).
//! - Spaces and tabs only as horizontal blanks; `\n` or `\r\n` line endings
//!   (bare `\r` is refused everywhere, including in comments and strings).
//! - Basic double-quoted strings with `\"`, `\\`, `\n`, `\t` escapes and no
//!   raw control characters other than horizontal tab (`0x09`).
//! - Non-leading-zero integers, booleans, bare keys (`[A-Za-z0-9_-]+`), and
//!   single- or multi-line arrays of strings with `#` comments and trailing
//!   commas.
//! - Located 1-based line and column errors.

const std = @import("std");

pub const Loc = struct {
    line: u32,
    column: u32,
};

pub const Failure = struct {
    line: u32,
    column: u32,
    message: []const u8,
};

pub const Error = error{ Malformed, OutOfMemory };

pub const LocatedString = struct {
    value: []const u8,
    line: u32,
    column: u32,
};

pub const StringSpan = struct {
    value: []const u8,
    /// Byte offset of the opening `"` in `src`.
    start: usize,
    /// Byte offset immediately after the closing `"` in `src`.
    end: usize,
};

pub const Value = union(enum) {
    string: []const u8,
    array: []const []const u8,
    boolean: bool,
    integer: i64,
};

/// Return the 1-based line and column of the first invalid UTF-8 byte in `src`,
/// or `null` if `src` is valid UTF-8.
pub fn findInvalidUtf8(src: []const u8) ?Loc {
    if (std.unicode.utf8ValidateSlice(src)) return null;
    var i: usize = 0;
    var line: u32 = 1;
    var line_start: usize = 0;
    while (i < src.len) {
        const b = src[i];
        if (b == '\n') {
            i += 1;
            line += 1;
            line_start = i;
            continue;
        }
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            return .{ .line = line, .column = @intCast(i - line_start + 1) };
        };
        if (i + seq_len > src.len) {
            return .{ .line = line, .column = @intCast(i - line_start + 1) };
        }
        _ = std.unicode.utf8Decode(src[i..][0..seq_len]) catch {
            return .{ .line = line, .column = @intCast(i - line_start + 1) };
        };
        i += seq_len;
    }
    return .{ .line = line, .column = @intCast(src.len - line_start + 1) };
}

pub fn isKeyByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
}

/// Append `s` escaped for inside a TOML basic double-quoted string (without
/// outer quotes).
pub fn appendQuotedInner(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.append(a, c),
        }
    }
}

/// Append `"..."` with TOML basic string escaping.
pub fn appendQuoted(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!void {
    try out.append(a, '"');
    try appendQuotedInner(out, a, s);
    try out.append(a, '"');
}

pub const Lexer = struct {
    a: std.mem.Allocator,
    src: []const u8,
    i: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    failure: Failure = .{ .line = 1, .column = 1, .message = "" },

    pub fn column(l: *const Lexer) u32 {
        return @intCast(l.i - l.line_start + 1);
    }

    pub fn failAt(l: *Lexer, line: u32, col: u32, comptime fmt: []const u8, args: anytype) Error {
        l.failure = .{ .line = line, .column = col, .message = try std.fmt.allocPrint(l.a, fmt, args) };
        return error.Malformed;
    }

    pub fn fail(l: *Lexer, comptime fmt: []const u8, args: anytype) Error {
        return l.failAt(l.line, l.column(), fmt, args);
    }

    pub fn peek(l: *const Lexer) ?u8 {
        return if (l.i < l.src.len) l.src[l.i] else null;
    }

    pub fn peekAt(l: *const Lexer, off: usize) ?u8 {
        return if (l.i + off < l.src.len) l.src[l.i + off] else null;
    }

    /// Spaces and horizontal tabs only (not `\r`: bare CR is invalid TOML).
    pub fn skipBlanks(l: *Lexer) void {
        while (l.peek()) |c| {
            if (c != ' ' and c != '\t') break;
            l.i += 1;
        }
    }

    /// Consume a `# ...` comment up to (not including) the line ending or EOF.
    /// Rejects control characters forbidden by TOML 1.0 in comments.
    pub fn skipComment(l: *Lexer) Error!void {
        l.i += 1; // skip '#'
        while (l.peek()) |c| {
            if (c == '\n') break;
            if (c == '\r') {
                if (l.peekAt(1) == '\n') break;
                return l.fail("bare carriage return is not allowed", .{});
            }
            if ((c < 0x20 and c != '\t') or c == 0x7F) {
                return l.fail("control characters are not allowed in comments", .{});
            }
            l.i += 1;
        }
    }

    /// Consume a line ending (`\n` or `\r\n`).
    pub fn consumeNewline(l: *Lexer) Error!void {
        if (l.peek() == '\r') {
            if (l.peekAt(1) != '\n') return l.fail("bare carriage return is not allowed", .{});
            l.i += 2;
        } else {
            l.i += 1;
        }
        l.line += 1;
        l.line_start = l.i;
    }

    /// The end of a statement: blanks, an optional comment, then a line end or
    /// the end of the file. Returns whether a newline was consumed (false at EOF).
    pub fn endOfLine(l: *Lexer) Error!bool {
        l.skipBlanks();
        if (l.peek() == '#') try l.skipComment();
        switch (l.peek() orelse return false) {
            '\n', '\r' => {
                try l.consumeNewline();
                return true;
            },
            else => return l.fail("expected the end of the line", .{}),
        }
    }

    /// Skip whitespace, newlines, and `#` comments inside an array.
    pub fn skipArrayTrivia(l: *Lexer) Error!void {
        while (l.peek()) |c| {
            switch (c) {
                ' ', '\t' => l.i += 1,
                '\n', '\r' => try l.consumeNewline(),
                '#' => try l.skipComment(),
                else => break,
            }
        }
    }

    pub fn bareKey(l: *Lexer) Error![]const u8 {
        const start = l.i;
        while (l.peek()) |c| {
            if (!isKeyByte(c)) break;
            l.i += 1;
        }
        if (l.i == start) return l.fail("expected a name", .{});
        return l.src[start..l.i];
    }

    /// Parse a basic double-quoted string and return both its decoded value and
    /// its raw byte span `[start, end)` in `l.src` (including the quotes).
    pub fn stringSpan(l: *Lexer) Error!StringSpan {
        if (l.peek() != '"') return l.fail("expected a string in double quotes", .{});
        const start = l.i;
        l.i += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(l.a);
        while (true) {
            const c = l.peek() orelse return l.fail("unterminated string", .{});
            if (c == '\n') return l.fail("a string cannot span lines", .{});
            if (c == '\r') return l.fail("control characters are not allowed in strings", .{});
            if ((c < 0x20 and c != '\t') or c == 0x7F) {
                return l.fail("control characters are not allowed in strings", .{});
            }
            l.i += 1;
            if (c == '"') break;
            if (c != '\\') {
                try out.append(l.a, c);
                continue;
            }
            const e = l.peek() orelse return l.fail("unterminated string", .{});
            l.i += 1;
            try out.append(l.a, switch (e) {
                '"' => '"',
                '\\' => '\\',
                'n' => '\n',
                't' => '\t',
                else => return l.fail("unknown escape '\\{c}' (\\\", \\\\, \\n and \\t are allowed)", .{e}),
            });
        }
        return .{
            .value = try out.toOwnedSlice(l.a),
            .start = start,
            .end = l.i,
        };
    }

    pub fn string(l: *Lexer) Error![]const u8 {
        return (try l.stringSpan()).value;
    }

    pub fn stringArrayLocated(l: *Lexer) Error![]const LocatedString {
        if (l.peek() != '[') return l.fail("expected an array of strings", .{});
        l.i += 1;
        var out: std.ArrayList(LocatedString) = .empty;
        errdefer out.deinit(l.a);
        try l.skipArrayTrivia();
        while (l.peek() != ']') {
            if (l.peek() == null) return l.fail("unterminated array", .{});
            const el_line = l.line;
            const el_col = l.column();
            const val = try l.string();
            try out.append(l.a, .{ .value = val, .line = el_line, .column = el_col });
            try l.skipArrayTrivia();
            if (l.peek() == ',') {
                l.i += 1;
                try l.skipArrayTrivia();
            } else if (l.peek() != ']') {
                return l.fail("expected ',' or ']' in the array", .{});
            }
        }
        l.i += 1;
        return out.toOwnedSlice(l.a);
    }

    pub fn stringArray(l: *Lexer) Error![]const []const u8 {
        const items = try l.stringArrayLocated();
        defer l.a.free(items);
        const out = try l.a.alloc([]const u8, items.len);
        for (items, out) |it, *slot| slot.* = it.value;
        return out;
    }

    pub fn integer(l: *Lexer) Error!i64 {
        const start = l.i;
        if (l.peek() == '-' or l.peek() == '+') l.i += 1;
        const digits_start = l.i;
        while (l.peek()) |c| {
            if (c < '0' or c > '9') break;
            l.i += 1;
        }
        const digits = l.src[digits_start..l.i];
        if (digits.len == 0) return l.fail("expected an integer", .{});
        if (digits.len > 1 and digits[0] == '0') {
            return l.failAt(l.line, @intCast(start - l.line_start + 1), "leading zeros are not allowed in integers", .{});
        }
        return std.fmt.parseInt(i64, l.src[start..l.i], 10) catch l.fail("expected an integer", .{});
    }

    pub fn value(l: *Lexer) Error!Value {
        switch (l.peek() orelse return l.fail("expected a value", .{})) {
            '"' => return .{ .string = try l.string() },
            '[' => return .{ .array = try l.stringArray() },
            't', 'f' => {
                if (std.mem.startsWith(u8, l.src[l.i..], "true")) {
                    l.i += 4;
                    return .{ .boolean = true };
                }
                if (std.mem.startsWith(u8, l.src[l.i..], "false")) {
                    l.i += 5;
                    return .{ .boolean = false };
                }
                return l.fail("expected true or false", .{});
            },
            '-', '+', '0'...'9' => return .{ .integer = try l.integer() },
            else => return l.fail("expected a string, an array, a boolean or an integer", .{}),
        }
    }
};

// ---- Tests -------------------------------------------------------------------

test "toml_lex: stringSpan captures exact source byte range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "  \"hello\\nworld\" # tail";
    var l: Lexer = .{ .a = arena.allocator(), .src = src };
    l.skipBlanks();
    const sp = try l.stringSpan();
    try std.testing.expectEqualStrings("hello\nworld", sp.value);
    try std.testing.expectEqualStrings("\"hello\\nworld\"", src[sp.start..sp.end]);
    try std.testing.expect(!(try l.endOfLine()));
}

test "toml_lex: rejects bare CR and control chars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var l1: Lexer = .{ .a = arena.allocator(), .src = "# comment\r" };
    try std.testing.expectError(error.Malformed, l1.endOfLine());

    var l2: Lexer = .{ .a = arena.allocator(), .src = "\"\x01\"" };
    try std.testing.expectError(error.Malformed, l2.string());
}

test "toml_lex: findInvalidUtf8 locates byte line and column" {
    try std.testing.expect(findInvalidUtf8("version = 1\n") == null);
    const loc = findInvalidUtf8("a\nb\xffc").?;
    try std.testing.expectEqual(@as(u32, 2), loc.line);
    try std.testing.expectEqual(@as(u32, 2), loc.column);
}
