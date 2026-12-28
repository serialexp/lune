//! Failure edges carry the source line in r11 (rcx for the number ABI).
//! Reuse one path and the drained stream buffer for every diagnostic.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
pub const Reason = enum { zero, nil, boolean, string, floor_nil, floor_boolean, floor_string };
const messages = [_][]const u8{
    "attempt to perform integer division or modulo by zero at ",
    "attempt to perform arithmetic on a nil value at ",
    "attempt to perform arithmetic on a boolean value at ",
    "attempt to perform arithmetic on a string value at ",
    ": bad argument #1 to 'floor' (number expected, got nil)\n",
    ": bad argument #1 to 'floor' (number expected, got boolean)\n",
    ": bad argument #1 to 'floor' (number expected, got string)\n",
};
pub const Faults = struct {
    entries: [messages.len]?x.Label = @splat(null),
    pub fn edge(self: *Faults, a: *A, reason: Reason) !x.Label {
        const slot = &self.entries[@backingInt(reason)];
        if (slot.* == null) slot.* = try a.label();
        return slot.*.?;
    }
    pub fn emit(self: Faults, a: *A, l: cli.Labels, print: rt.Labels, path: []const u8, missing: bool) !void {
        if (missing) try cli.diagnostic(a, l, print, path) else {
            a.bind(l.failed);
            try cli.stderr(a, l.write);
        }
        const location = try a.label();
        const newline = try a.label();
        for (self.entries, 0..) |entry, i| if (entry) |label| {
            const msg = try a.label();
            a.bind(label);
            try a.push(.r11);
            try rt.call(a, print.flush);
            try cli.span(a, l.error_path, cli.prefix.len);
            try rt.call(a, l.write);
            if (i < @backingInt(Reason.floor_nil)) {
                try cli.span(a, msg, messages[i].len);
                try rt.call(a, l.write);
                try rt.address(a, .r8, newline);
                try a.movRegImm32(.r9, 1);
            } else {
                try rt.address(a, .r8, msg);
                try a.movRegImm32(.r9, @intCast(messages[i].len));
            }
            try a.jmp(location);
            a.bind(msg);
            try rt.raw(a, messages[i]);
        };
        a.bind(location);
        try a.pop(.r10);
        try a.push(.r8);
        try a.push(.r9);
        try a.push(.r10);
        try cli.span(a, l.path, path.len + 1);
        try rt.call(a, l.write);
        try a.pop(.rdi);
        try a.movRegReg(.rsi, .rbp);
        try rt.call(a, print.unsigned);
        try a.movRegReg(.rdx, .rsi);
        try a.subRegReg(.rdx, .rbp);
        try a.movRegReg(.rsi, .rbp);
        try rt.call(a, l.write);
        try a.pop(.rdx);
        try a.pop(.rsi);
        try rt.call(a, l.write);
        try a.movRegImm32(.rdi, 1);
        try a.jmp(print.exit);
        a.bind(newline);
        try rt.raw(a, "\n");
    }
};
