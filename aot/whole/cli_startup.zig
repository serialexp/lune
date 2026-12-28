//! Byte-exact CLI startup, trial cli-startup-v1. The caller supplies a raw
//! initial stack, not an argv sentinel or a guarantee of accessible padding.
const std = @import("std");
const x = @import("../../src/x64.zig");
const Asm = x.Assembler;
const Options = @import("passes.zig").Options;
const diagnostic = "mahina: error: command-line argument is not valid UTF-8\n";

pub fn compile(gpa: std.mem.Allocator, p: *const @import("../../src/bytecode.zig").Proto, options: *Options) !?[]u8 {
    if (p.code.len != 1 or p.code[0].op != .ret or p.code[0].b != 0 or
        p.protos.len != 0 or p.upvalues.len != 0) return null;
    var a = Asm.init(gpa);
    defer a.deinit();
    // Fixed prelude, independent of source and runtime argc. Reserve each
    // stream once; these are hints, not encoding limits or validation facts.
    try a.code.ensureTotalCapacityPrecise(gpa, 832);
    try a.labels.ensureTotalCapacityPrecise(gpa, 36);
    try a.fixups.ensureTotalCapacityPrecise(gpa, 68);
    try emitArgvUtf8Prelude(&a);
    try options.map.end(.startup, a.code.items.len);
    try a.xorRegReg(.rdi, .rdi);
    try linuxExit(&a);
    try options.map.end(.body, a.code.items.len);
    try a.resolve();
    return try a.code.toOwnedSlice(gpa);
}

fn linuxExit(a: *Asm) !void {
    try a.movRegImm32(.rax, 60);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05, 0x0f, 0x0b }); // syscall; ud2
}

/// Linux entry. Success falls through with initial RSP and nonvolatile
/// registers intact; volatile registers and flags are scratch. Failure exits.
pub fn emitArgvUtf8Prelude(a: *Asm) !void {
    const ready = try a.label();
    const write = try a.label();
    const validate = try a.label();
    try a.movRegMem(.rdi, .rsp, 0);
    try a.cmpRegImm32(.rdi, 1);
    try a.jcc(.be, ready);
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x74, 0x24, 8 }); // lea rsi,[rsp+8]
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x15 }); // lea rdx,[rip+write]
    try a.recordFixup(write);
    try a.code.append(a.gpa, 0xe8);
    try a.recordFixup(validate);
    try a.code.appendSlice(a.gpa, &.{ 0x85, 0xc0 }); // test eax,eax
    try a.jcc(.e, ready);
    try a.movRegReg32(.rdi, .rax);
    try linuxExit(a);
    a.bind(write);
    try a.movRegImm32(.rax, 1);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    try a.ret();
    a.bind(validate);
    try emitValidator(a);
    a.bind(ready);
}

fn cmpLead(a: *Asm, byte: u8) !void {
    try a.code.appendSlice(a.gpa, &.{ 0x3c, byte }); // cmp al,imm8
}

// A continuation is negative and strictly below -64 as an i8. Each such
// check establishes both the class and permission to load the following byte.
fn continuation(a: *Asm, offset: i32, bad: x.Label) !void {
    try a.cmpByteMemImm(.rsi, offset, 0xc0);
    try a.jcc(.ge, bad);
}

// E0/F0 use the upper portion of 80..BF, ED/F4 the lower portion.
fn restricted(a: *Asm, low: u8, high: u8, tail: x.Label, bad: x.Label) !void {
    try a.movzxRegMem8(.rcx, .rsi, 1);
    try a.code.appendSlice(a.gpa, &.{ 0x80, 0xe9, low, 0x80, 0xf9, high - low }); // sub cl,low; cmp cl,span
    try a.jcc(.be, tail);
    try a.jmp(bad);
}

fn advance(a: *Asm, width: u8) !void {
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x83, 0xc6, width }); // add rsi,width
}

// Load the next lead once. Stay in the same-width loop if possible;
// otherwise AL and RSI already describe the next scalar (or the NUL).
fn following(a: *Asm, width: u8, low: u8, high: u8, again: x.Label, resume_at: x.Label) !void {
    try a.movzxRegMem8(.rax, .rsi, width);
    try advance(a, width);
    // lea ecx,[rax-low]; cmp ecx,high-low. Use signed disp32, not disp8.
    try a.code.appendSlice(a.gpa, &.{ 0x8d, 0x88, 0 -% low, 0xff, 0xff, 0xff, 0x83, 0xf9, high - low });
    try a.jcc(.be, again);
    try a.jmp(resume_at);
}

/// SysV validate_argv(argc, argv, write_err) -> 0, 1 or 2. No OS calls.
/// RDI counts remaining script args, R8 walks pointers, RSI walks bytes;
/// RDX keeps the callback until the first invalid byte.
fn emitValidator(a: *Asm) !void {
    const ok = try a.label();
    const next = try a.label();
    const done = try a.label();
    const scan = try a.label();
    const reload = try a.label();
    const resume_at = try a.label();
    const high = try a.label();
    const bad = try a.label();
    try a.subRegImm32(.rdi, 1);
    try a.jcc(.be, ok);
    try a.movRegReg(.r8, .rsi);
    a.bind(next);
    try a.movRegMem(.rsi, .r8, 8);
    try a.addRegImm32(.r8, 8);
    a.bind(scan);
    try a.movzxRegMem8(.rax, .rsi, 0);
    a.bind(resume_at);
    try a.code.appendSlice(a.gpa, &.{ 0x84, 0xc0 }); // test al,al
    try a.jcc(.s, high);
    try a.jcc(.e, done);
    // Signed byte < 1 stops on zero or a high byte. CF then identifies
    // exactly zero without reloading or touching the next byte.
    var stops: [8]x.Label = undefined;
    for (&stops, 1..) |*stop, i| {
        stop.* = try a.label();
        try a.cmpByteMemImm(.rsi, @intCast(i), 1);
        try a.jcc(.l, stop.*);
    }
    try advance(a, 10);
    try a.cmpByteMemImm(.rsi, -1, 1);
    try a.jcc(.ge, scan);
    try a.jcc(.b, done);
    try a.subRegImm32(.rsi, 1);
    try a.jmp(reload);
    a.bind(done);
    try a.subRegImm32(.rdi, 1);
    try a.jcc(.ne, next);
    a.bind(ok);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
    for (stops, 1..) |stop, i| {
        a.bind(stop);
        try a.jcc(.b, done);
        try advance(a, @intCast(i));
        if (i != stops.len) try a.jmp(reload);
    }
    a.bind(reload);
    try a.movzxRegMem8(.rax, .rsi, 0);
    a.bind(high);
    const wide = try a.label();
    const two = try a.label();
    try cmpLead(a, 0xc2);
    try a.jcc(.b, bad);
    try cmpLead(a, 0xe0);
    try a.jcc(.ae, wide);
    a.bind(two);
    try continuation(a, 1, bad);
    try following(a, 2, 0xc2, 0xdf, two, resume_at);
    a.bind(wide);
    const four = try a.label();
    try cmpLead(a, 0xf0);
    try a.jcc(.ae, four);
    const three = try a.label();
    a.bind(three);
    try emitWide(a, 3, three, resume_at, bad);
    a.bind(four);
    try cmpLead(a, 0xf4);
    try a.jcc(.a, bad);
    const legal_four = try a.label();
    a.bind(legal_four);
    try emitWide(a, 4, legal_four, resume_at, bad);
    a.bind(bad);
    try emitDiagnostic(a);
}

fn emitWide(a: *Asm, comptime width: u8, again: x.Label, resume_at: x.Label, bad: x.Label) !void {
    const low: u8 = if (width == 3) 0xe0 else 0xf0;
    const split: u8 = if (width == 3) 0xa0 else 0x90;
    const bottom = try a.label();
    const top = try a.label();
    const tail = try a.label();
    try cmpLead(a, low);
    try a.jcc(.e, bottom);
    try cmpLead(a, if (width == 3) 0xed else 0xf4);
    try a.jcc(.e, top);
    try continuation(a, 1, bad);
    a.bind(tail);
    try continuation(a, 2, bad);
    if (width == 4) try continuation(a, 3, bad);
    try following(a, width, low, if (width == 3) 0xef else 0xf4, again, resume_at);
    a.bind(bottom);
    try restricted(a, split, 0xbf, tail, bad);
    a.bind(top);
    try restricted(a, 0x80, split - 1, tail, bad);
}

fn emitDiagnostic(a: *Asm) !void {
    const message = try a.label();
    const retry = try a.label();
    const failed = try a.label();
    const restore = try a.label();
    // Three saves both align the call and protect progress across callbacks.
    try a.push(.rbx);
    try a.push(.rbp);
    try a.push(.r12);
    try a.movRegReg(.rbx, .rdx);
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x2d }); // lea rbp,[rip+message]
    try a.recordFixup(message);
    try a.movRegImm32(.r12, diagnostic.len);
    a.bind(retry);
    try a.movRegImm32(.rdi, 2);
    try a.movRegReg(.rsi, .rbp);
    try a.movRegReg(.rdx, .r12);
    try a.callReg(.rbx);
    try a.cmpRegImm32(.rax, -4);
    try a.jcc(.e, retry);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, failed);
    try a.addRegReg(.rbp, .rax);
    try a.subRegReg(.r12, .rax);
    try a.jcc(.ne, retry);
    try a.movRegImm32(.rax, 1);
    try a.jmp(restore);
    a.bind(failed);
    try a.movRegImm32(.rax, 2);
    a.bind(restore);
    try a.pop(.r12);
    try a.pop(.rbp);
    try a.pop(.rbx);
    try a.ret();
    a.bind(message);
    try a.code.appendSlice(a.gpa, diagnostic);
}

test "aot.CLI startup: SysV sink gets only the unconsumed suffix, before any later string" {
    const pages = @import("../../src/nativegen_mcode.zig");
    if (!pages.is_x64_linux) return error.SkipZigTest;
    const Sink = struct {
        threadlocal var calls: usize = 0;
        threadlocal var pos: usize = 0;
        threadlocal var stop: i64 = 0;
        threadlocal var mismatch: bool = false;
        fn write(fd: i32, ptr: [*]const u8, len: usize) callconv(.c) i64 {
            calls += 1;
            if (calls > 64 or fd != 2 or len == 0 or !std.mem.eql(u8, diagnostic[pos..], ptr[0..len])) {
                mismatch = true;
                return -9;
            }
            if (calls == 1 or calls == 3) return -4;
            if (calls == 4 and stop <= 0) return stop;
            pos += 1;
            return 1;
        }
    };
    var a = Asm.init(std.testing.allocator);
    defer a.deinit();
    try emitValidator(&a);
    try a.resolve();
    var page = try pages.mapExecutable(a.code.items);
    defer page.deinit();
    const check = page.entry(fn (usize, ?[*]const ?[*:0]const u8, *const @TypeOf(Sink.write)) callconv(.c) i32);
    try std.testing.expect(check(0, null, &Sink.write) == 0);
    try std.testing.expect(check(1, null, &Sink.write) == 0);
    const args = [_]?[*:0]const u8{ null, "", "\xc2\x80", "\xed\xa0\x80", null };
    try std.testing.expect(check(3, &args, &Sink.write) == 0 and Sink.calls == 0);
    for ([_]i64{ 0, -5, 1 }) |stop| {
        Sink.calls = 0;
        Sink.pos = 0;
        Sink.stop = stop;
        const result = check(args.len, &args, &Sink.write);
        try std.testing.expect(!Sink.mismatch);
        if (stop == 1) {
            try std.testing.expect(result == 1 and Sink.calls == 58 and Sink.pos == 56);
        } else try std.testing.expect(result == 2 and Sink.calls == 4 and Sink.pos == 1);
    }
}

test "aot.CLI startup: actual empty ELF validates raw arguments before effects" {
    if (!@import("../../src/nativegen_mcode.zig").is_x64_linux) return error.SkipZigTest;
    const testing = std.testing;
    const runner = struct {
        fn run(argv: []const []const u8, valid: bool) !void {
            const r = try std.process.run(testing.allocator, testing.io, .{ .argv = argv });
            defer testing.allocator.free(r.stdout);
            defer testing.allocator.free(r.stderr);
            try testing.expect(r.term == .exited and r.term.exited == @intFromBool(!valid));
            try testing.expect(r.stdout.len == 0);
            try testing.expectEqualStrings(if (valid) "" else "mahina: error: command-line argument is not valid UTF-8\n", r.stderr);
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.mem.print(&buf, ".zig-cache/tmp/{s}/startup", .{tmp.sub_path});
    var options = Options{};
    const code = (try compile(testing.allocator, &.{ .code = &.{.{ .op = .ret }} }, &options)).?;
    defer testing.allocator.free(code);
    try @import("elf.zig").publish(testing.io, path, code);
    try runner.run(&.{path}, true);
    const valid = "\x01\x7f\xc2\x80\xdf\xbf\xe0\xa0\x80\xed\x9f\xbf\xee\x80\x80\xef\xbf\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf";
    try runner.run(&.{ path, "", valid, "", valid }, true);
    try runner.run(&.{ path, "\xc2", "\x80" }, false);
    try runner.run(&.{ path, "\xff", valid }, false);
    for ([_][]const u8{
        "\x80",          "\xbf",          "\xc0\x80",         "\xc1\xbf",                         "\xe0\x9f\xbf", "\xf0\x8f\xbf\xbf",
        "\xed\xa0\x80",  "\xed\xbf\xbf",  "\xf4\x90\x80\x80", "\xc2",                             "\xe1",         "\xe1\x80",
        "\xf1",          "\xf1\x80",      "\xf1\x80\x80",     "\xc2x",                            "\xe1x\x80",    "\xe1\x80x",
        "\xf1x\x80\x80", "\xf1\x80x\x80", "\xf1\x80\x80x",    "\xf4\x80\x80\x80\xf5\x80\x80\x80",
    }) |invalid| try runner.run(&.{ path, valid, "", invalid }, false);
    for (0xf5..256) |b| try runner.run(&.{ path, &.{ @intCast(b), 0x80, 0x80, 0x80 } }, false);
    var long: [32769]u8 = @splat('a');
    try runner.run(&.{ path, &long }, true);
    for (0..10) |i| {
        long[32768 - i] = 0xff;
        try runner.run(&.{ path, valid, long[0 .. 32769 - i] }, false);
    }
}

test "aot.CLI startup: only an effect-free, zero-result singleton return qualifies" {
    const bc = @import("../../src/bytecode.zig");
    var options = Options{};
    for ([_][]const bc.Instr{
        &.{},
        &.{.{ .op = .ret_close }},
        &.{.{ .op = .ret, .b = 1 }},
        &.{ .{ .op = .call }, .{ .op = .ret } },
        &.{ .{ .op = .ret }, .{ .op = .ret } },
    }) |code| try std.testing.expect(try compile(std.testing.allocator, &.{ .code = code }, &options) == null);
}

test "aot.CLI startup: guarded pointer and NUL boundaries agree with independent UTF-8 decoding" {
    const pages = @import("../../src/nativegen_mcode.zig");
    if (!pages.is_x64_linux) return error.SkipZigTest;
    const Sink = struct {
        fn write(_: i32, _: [*]const u8, len: usize) callconv(.c) i64 {
            return @intCast(len);
        }
    };
    var a = Asm.init(std.testing.allocator);
    defer a.deinit();
    try emitValidator(&a);
    try a.resolve();
    var page = try pages.mapExecutable(a.code.items);
    defer page.deinit();
    const check = page.entry(fn (usize, [*]const [*:0]const u8, *const @TypeOf(Sink.write)) callconv(.c) i32);
    const size = 4096;
    const mem = try std.posix.mmap(null, size * 4, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    for ([_]usize{ 1, 3 }) |i| try std.testing.expect(std.os.linux.mprotect(mem.ptr + i * size, size, .{}) == 0);
    const args: [*][*:0]const u8 = @ptrCast(@alignCast(mem.ptr + 3 * size - 16));
    args[0] = @ptrCast(mem.ptr + size);
    const nul = size - 1;
    @memset(mem[0..nul], 'a');
    mem[nul] = 0;
    for (0..65) |n| {
        args[1] = @ptrCast(mem.ptr + nul - n);
        try std.testing.expect(check(2, args, &Sink.write) == 0);
    }
    for (1..256) |lead| {
        for ([_]u8{ 1, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xff }) |second| {
            const bytes = [_]u8{ @intCast(lead), second, 0x80, 0x80 };
            for (1..5) |n| {
                const start = nul - n;
                @memcpy(mem[start..nul], bytes[0..n]);
                args[1] = @ptrCast(mem.ptr + start);
                const valid = std.unicode.utf8ValidateSlice(bytes[0..n]);
                try std.testing.expect(check(2, args, &Sink.write) == @intFromBool(!valid));
            }
        }
    }
}

test "aot.CLI startup: pre-sized streams avoid growth without changing bytes" {
    // Force a copying allocator on growth, including final ownership transfer.
    var before = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var a = Asm.init(before.allocator());
    defer a.deinit();
    try emitArgvUtf8Prelude(&a);
    try a.xorRegReg(.rdi, .rdi);
    try linuxExit(&a);
    try a.resolve();
    var after = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var options = Options{};
    const code = (try compile(after.allocator(), &.{ .code = &.{.{ .op = .ret }} }, &options)).?;
    defer after.allocator().free(code);
    try std.testing.expectEqualSlices(u8, a.code.items, code);
    try std.testing.expect(after.allocations <= 4 and after.allocations < before.allocations);
    try std.testing.expect(after.allocated_bytes < before.allocated_bytes);
}
