//! Direct JSON / JSONC / JSON5 reader. Its allocations are the result's VM
//! objects and one lazily grown, reusable scratch buffer for escaped text.
const std = @import("std");
const interp = @import("../interp.zig");
const numeral = @import("../numeral.zig");
const Table = @import("../table.zig").Table;
const Value = @import("../value.zig").Value;
const identifiers = @import("json_identifiers.zig");

const max_depth = 64;

/// `null_value` is the frozen JSON-null sentinel. `empty_array_marker` must
/// be a table: each decoded [] is a fresh mutable table whose metatable is
/// that marker table itself. All objects and nonempty arrays are plain tables.
/// No guest calls or GC safepoints occur while the result is being built.
pub fn decode(vm: *interp.Vm, text: []const u8, strict: bool, null_value: Value, empty_array_marker: Value) anyerror!Value {
    var p: Parser = .{
        .vm = vm,
        .text = text,
        .strict = strict,
        .null_value = null_value,
        .empty_array_marker = empty_array_marker,
    };
    defer p.scratch.deinit(vm.gpa);
    try p.space();
    const result = try p.value(0);
    try p.space();
    if (p.pos != p.text.len) return p.invalid();
    return result;
}

const Parser = struct {
    vm: *interp.Vm,
    text: []const u8,
    strict: bool,
    null_value: Value,
    empty_array_marker: Value,
    pos: usize = 0,
    scratch: std.ArrayList(u8) = .empty,

    fn invalid(p: *const Parser) interp.Error {
        @branchHint(.cold);
        // Only pay for codepoint-indexed diagnostics on failure. `pos` is a
        // byte cursor at a codepoint boundary, including on malformed input.
        var character: usize = 1;
        for (p.text[0..p.pos]) |c| {
            character += @intFromBool(c & 0xc0 != 0x80);
        }
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "invalid JSON at character {d}", .{character}) catch unreachable;
        return p.vm.raiseLocatedError(msg, 1);
    }

    fn peek(p: *const Parser) u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else 0;
    }

    fn takeByte(p: *Parser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn take(p: *Parser, prefix: []const u8) bool {
        if (!std.mem.startsWith(u8, p.text[p.pos..], prefix)) return false;
        p.pos += prefix.len;
        return true;
    }

    const Scalar = struct { cp: u21, len: usize };

    fn scalar(p: *const Parser) interp.Error!Scalar {
        const bytes = p.text[p.pos..];
        if (bytes.len == 0) return p.invalid();
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return p.invalid();
        if (len > bytes.len) return p.invalid();
        const cp = (switch (len) {
            1 => @as(u21, bytes[0]),
            2 => std.unicode.utf8Decode2(bytes[0..2].*),
            3 => std.unicode.utf8Decode3(bytes[0..3].*),
            4 => std.unicode.utf8Decode4(bytes[0..4].*),
            else => unreachable,
        }) catch return p.invalid();
        return .{ .cp = cp, .len = len };
    }

    fn space(p: *Parser) interp.Error!void {
        while (p.pos < p.text.len) {
            const c = p.peek();
            switch (c) {
                ' ', '\t', '\r', '\n' => p.pos += 1,
                0x0b, 0x0c => {
                    if (p.strict) return;
                    p.pos += 1;
                },
                '/' => {
                    if (p.strict) return;
                    if (p.take("//")) {
                        try p.lineComment();
                    } else if (p.take("/*")) {
                        try p.blockComment();
                    } else return;
                },
                0x80...0xff => {
                    if (p.strict) return;
                    const s = try p.scalar();
                    switch (s.cp) {
                        0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => p.pos += s.len,
                        else => return,
                    }
                },
                else => return,
            }
        }
    }

    fn lineComment(p: *Parser) interp.Error!void {
        while (p.pos < p.text.len) {
            const c = p.peek();
            if (c == '\r' or c == '\n') return;
            if (c < 0x80) {
                p.pos += 1;
            } else {
                const s = try p.scalar();
                if (s.cp == 0x2028 or s.cp == 0x2029) return;
                p.pos += s.len;
            }
        }
    }

    fn blockComment(p: *Parser) interp.Error!void {
        while (p.pos < p.text.len) {
            const c = p.peek();
            if (c == '*' and p.take("*/")) return;
            p.pos += if (c < 0x80) 1 else (try p.scalar()).len;
        }
        return p.invalid();
    }

    fn hex(p: *Parser, comptime count: usize) interp.Error!u21 {
        var cp: u21 = 0;
        for (0..count) |_| {
            const digit = hexDigit(p.peek()) orelse return p.invalid();
            cp = cp * 16 + digit;
            p.pos += 1;
        }
        return cp;
    }

    fn unicodeEscape(p: *Parser) interp.Error!u21 {
        const cp = try p.hex(4);
        if (cp < 0xd800 or cp > 0xdfff) return cp;
        if (cp >= 0xdc00 or !p.take("\\u")) return p.invalid();
        const low = try p.hex(4);
        if (low < 0xdc00 or low > 0xdfff) return p.invalid();
        return 0x10000 + (cp - 0xd800) * 0x400 + (low - 0xdc00);
    }

    fn appendScalar(p: *Parser, cp: u21) interp.Error!void {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try p.scratch.appendSlice(p.vm.gpa, buf[0..len]);
    }

    fn finishText(p: *Parser, start: usize, end: usize, escaped: bool) interp.Error!Value {
        const tail = p.text[start..end];
        if (!escaped) return p.vm.heap.internValue(tail);
        try p.scratch.appendSlice(p.vm.gpa, tail);
        return p.vm.heap.internValue(p.scratch.items);
    }

    fn identifier(p: *Parser) interp.Error!Value {
        var start = p.pos;
        var first = true;
        var escaped = false;
        while (p.pos < p.text.len) {
            const c = p.peek();
            if (c == '\\') {
                const end = p.pos;
                if (!p.take("\\u")) return p.invalid();
                const cp = try p.unicodeEscape();
                if (!identifiers.contains(cp, first)) return p.invalid();
                if (!escaped) {
                    p.scratch.clearRetainingCapacity();
                    escaped = true;
                }
                try p.scratch.appendSlice(p.vm.gpa, p.text[start..end]);
                try p.appendScalar(cp);
                start = p.pos;
            } else if (c < 0x80) {
                if (!identifiers.contains(c, first)) break;
                p.pos += 1;
            } else {
                const s = try p.scalar();
                if (!identifiers.contains(s.cp, first)) break;
                p.pos += s.len;
            }
            first = false;
        }
        if (first) return p.invalid();
        return p.finishText(start, p.pos, escaped);
    }

    fn quoted(p: *Parser, quote: u8) interp.Error!Value {
        p.pos += 1;
        var start = p.pos;
        var escaped = false;
        while (p.pos < p.text.len) {
            const c = p.peek();
            if (c == quote) {
                const end = p.pos;
                p.pos += 1;
                return p.finishText(start, end, escaped);
            }
            if (c == '\\') {
                if (!escaped) {
                    p.scratch.clearRetainingCapacity();
                    escaped = true;
                }
                try p.scratch.appendSlice(p.vm.gpa, p.text[start..p.pos]);
                p.pos += 1;
                if (try p.stringEscape()) |cp| try p.appendScalar(cp);
                start = p.pos;
            } else if (c < 0x80) {
                if (c == '\r' or c == '\n' or (p.strict and c < 0x20)) return p.invalid();
                p.pos += 1;
            } else {
                p.pos += (try p.scalar()).len;
            }
        }
        return p.invalid();
    }

    fn stringEscape(p: *Parser) interp.Error!?u21 {
        const s = try p.scalar();
        p.pos += s.len;
        switch (s.cp) {
            '"', '\\', '/' => return s.cp,
            'b' => return 0x08,
            'f' => return 0x0c,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'u' => return try p.unicodeEscape(),
            else => {},
        }
        if (p.strict) return p.invalid();
        return switch (s.cp) {
            'x' => try p.hex(2),
            'v' => 0x0b,
            '0' => if (isDigit(p.peek())) return p.invalid() else 0,
            '1'...'9' => return p.invalid(),
            '\r' => blk: {
                _ = p.takeByte('\n');
                break :blk null;
            },
            '\n', 0x2028, 0x2029 => null,
            else => s.cp,
        };
    }

    fn value(p: *Parser, depth: usize) interp.Error!Value {
        switch (p.peek()) {
            '"' => return p.quoted('"'),
            '\'' => if (!p.strict) return p.quoted('\''),
            '{', '[' => |c| {
                if (depth == max_depth) return p.invalid();
                return p.container(depth, c == '{');
            },
            't' => if (p.take("true")) return Value.boolean(true),
            'f' => if (p.take("false")) return Value.boolean(false),
            'n' => if (p.take("null")) return p.null_value,
            else => {},
        }
        return p.number();
    }

    fn container(p: *Parser, depth: usize, object: bool) interp.Error!Value {
        p.pos += 1;
        const close: u8 = if (object) '}' else ']';
        try p.space();
        const result = try p.vm.heap.newTable();
        if (p.takeByte(close)) {
            if (!object) {
                result.metatable = Table.fromHeader(p.empty_array_marker.asHeap());
                p.vm.heap.writeBarrier(&result.header, p.empty_array_marker);
            }
            return Value.heap(&result.header);
        }
        var index: i64 = 1;
        while (true) {
            const key = if (object) try p.objectKey(result) else Value.int(index);
            const item = try p.value(depth + 1);
            try result.set(p.vm.gpa, key, item);
            p.vm.heap.writeBarrier(&result.header, item);
            if (object) p.vm.heap.writeBarrier(&result.header, key);
            if (!object) index += 1;
            try p.space();
            if (p.takeByte(close)) break;
            if (!p.takeByte(',')) return p.invalid();
            try p.space();
            if (!p.strict and p.takeByte(close)) break;
        }
        return Value.heap(&result.header);
    }

    fn objectKey(p: *Parser, result: *const Table) interp.Error!Value {
        const q = p.peek();
        const key = if (q == '"' or (!p.strict and q == '\''))
            try p.quoted(q)
        else if (!p.strict)
            try p.identifier()
        else
            return p.invalid();
        try p.space();
        if (!result.get(key).isNil() or !p.takeByte(':')) return p.invalid();
        try p.space();
        return key;
    }

    fn digits(p: *Parser) bool {
        const start = p.pos;
        while (isDigit(p.peek())) p.pos += 1;
        return p.pos != start;
    }

    fn number(p: *Parser) interp.Error!Value {
        const start = p.pos;
        const negative = p.takeByte('-');
        if (!p.strict) {
            if (!negative) _ = p.takeByte('+');
            if (p.take("Infinity")) return Value.float(if (negative) -std.math.inf(f64) else std.math.inf(f64));
            if (p.take("NaN")) return Value.float(std.math.nan(f64));
            if (p.take("0x") or p.take("0X")) return p.hexNumber(negative);
        }
        const whole = p.takeByte('0') or p.digits();
        const point = p.takeByte('.');
        if (point) {
            const fraction = p.digits();
            if (if (p.strict) !(whole and fraction) else !(whole or fraction)) return p.invalid();
        } else if (!whole) return p.invalid();
        const exponent = p.takeByte('e') or p.takeByte('E');
        if (exponent) {
            if (!p.takeByte('+')) _ = p.takeByte('-');
            if (!p.digits()) return p.invalid();
        }
        const literal = p.text[start..p.pos];
        if (!point and !exponent) {
            if (numeral.parseInt(literal)) |n| return Value.int(n);
        }
        const n = std.fmt.parseFloat(f64, literal) catch return p.invalid();
        return p.finite(n);
    }

    fn hexNumber(p: *Parser, negative: bool) interp.Error!Value {
        const start = p.pos;
        while (p.takeByte('0')) {}
        var mantissa: u64 = 0;
        var width: usize = 0;
        var sticky = false;
        while (hexDigit(p.peek())) |digit| {
            if (width < 16) {
                mantissa = mantissa * 16 + digit;
            } else {
                sticky = sticky or digit != 0;
            }
            width += 1;
            p.pos += 1;
        }
        if (p.pos == start or width > 256) return p.invalid();
        const signed_max: u64 = (1 << 63) - 1;
        if (width <= 16 and mantissa <= signed_max + @intFromBool(negative)) {
            return Value.int(@bitCast(if (negative) 0 -% mantissa else mantissa));
        }
        // Round once, before shifting the exponent. If digits were dropped,
        // the mantissa has at least 61 bits, so its LSB lies in the discarded
        // bits of the f64 conversion. Setting it preserves the tie decision.
        mantissa |= @intFromBool(sticky);
        const top: f64 = @floatFromInt(mantissa);
        const n = std.math.ldexp(top, @intCast((width -| 16) * 4));
        return p.finite(if (negative) -n else n);
    }

    fn finite(p: *const Parser, n: f64) interp.Error!Value {
        if (!std.math.isFinite(n)) return p.invalid();
        return Value.float(n);
    }
};

fn isDigit(c: u8) bool {
    return c -% '0' <= 9;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}
