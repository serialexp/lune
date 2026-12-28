//! The one place that touches `std.Io`'s writer API.
//!
//! `std.Io` is the churning frontier of the toolchain (architecture principle
//! #4), and Zig is pre-1.0 — so the *shape* of "get a stdout writer and
//! print to it" is expected to move under us. Everything that depends on that
//! shape, plus the `Value` → text rendering, is funnelled through this module.
//! If a toolchain bump changes the writer API (or we change how a value prints),
//! this is the only file to touch — not a thousand call sites.
//!
//! It also carries the CLI's process stdout — what `print`/`io.write` reach
//! when no `Vm.out` seam is set — buffered C-stdio style (doc 65 §6), since a
//! script printing in a loop makes that path hot. The VM core does its own
//! buffered serialization for traces (binschema, Phase 5b).

const std = @import("std");
const Heap = @import("gc.zig").Heap;
const GcHeader = @import("object.zig").GcHeader;
const value = @import("value.zig");
const string = @import("string.zig");
const File = @import("file.zig").File;
const Regex = @import("regex_obj.zig").Regex;
const Value = value.Value;

/// Generic byte-sink writer type. Re-exported so callers never name `std.Io`
/// directly — if the path changes, it changes here.
pub const Writer = std.Io.Writer;

/// The async/blocking I/O context type (vtable + userdata). Re-exported for the
/// same reason as `Writer`: callers (the CLI driver) hold one without naming
/// `std.Io` themselves.
pub const Io = std.Io;

/// On `wasm32-freestanding` (the browser VM, src/wasm_entry.zig) there is no
/// host stdout/stderr — and `std.Io.Threaded` doesn't even compile there
/// (no `getrandom`/`IOV_MAX`). The VM's print seam (`vm.out`) is always set on
/// that target, so the host-stdout fallback is never *called*; it only has to
/// *compile*. We give it a `Discarding` sink and prune the `std.Io.Threaded`
/// machinery out of the artifact via the comptime branches below.
const is_freestanding = @import("builtin").target.os.tag == .freestanding;

// A lazily-initialised discarding writer for the freestanding fallback. The
// small buffer is drain scratch; nothing is ever read back from it.
var fs_discarding: Writer.Discarding = undefined;
var fs_discard_buf: [64]u8 = undefined;
var fs_initialized = false;

fn fsWriter() *Writer {
    if (!fs_initialized) {
        fs_discarding = Writer.Discarding.init(&fs_discard_buf);
        fs_initialized = true;
    }
    return &fs_discarding.writer;
}

/// The stdout and stderr buffer size. With stdout fully buffered
/// (`Buffering.full`) this is how much output one `write` syscall drains.
/// Measured (doc 65 Phase 0; `bench/stdlib/io_print.lua`, `io_write.lua`):
/// 4 KiB already batches a million short `print`s into a few thousand
/// syscalls, and a bigger buffer makes 4 KiB `io.write` chunks get copied in
/// instead of going straight to the kernel — 32 KiB was ~1.7× slower than
/// 4 KiB writing 100 MB to a pipe.
const buffer_len = 4096;

/// How stdout is buffered (doc 65 §6) — C stdio's policy, which Lua inherits:
/// line-buffered on a terminal, so an interactive user sees each line as it is
/// printed, and fully buffered otherwise, so a program printing a million lines
/// into a pipe or file makes a few hundred syscalls, not a million.
pub const Buffering = enum { none, line, full };

// Process-global, lazily initialised stdout plumbing. A global (stable address)
// is required because the writer's vtable recovers the `File.Writer` from the
// `interface` field via `@fieldParentPtr`. Caching it also avoids re-installing
// signal handlers on every `print` (a side effect of `Io.Threaded.init`).
var threaded: std.Io.Threaded = undefined;
var file_writer: std.Io.File.Writer = undefined;
var stdout_buffer: [buffer_len]u8 = undefined;
var stdout_buffering: Buffering = .full;
var initialized = false;

// stdout and stderr are *streaming* writers, not std's default positional ones.
// A positional writer tracks its own file offset and writes at it (`pwritev`),
// so when both streams are the same file (`prog > log 2>&1`) each one starts at
// offset 0 and they overwrite each other. Streaming writes append at the
// file's shared position, like `write(2)` and C stdio.
fn ensureInit() void {
    if (initialized) return;
    threaded = .init(std.heap.page_allocator, .{});
    const file = std.Io.File.stdout();
    file_writer = file.writerStreaming(threaded.io(), &stdout_buffer);
    const tty = file.isTty(threaded.io()) catch false;
    stdout_buffering = if (tty) .line else .full;
    initialized = true;
}

// Lazily-initialised stderr plumbing, mirroring stdout. Shares the one
// `std.Io.Threaded` context (created by `ensureInit`).
var stderr_writer: std.Io.File.Writer = undefined;
var stderr_buffer: [buffer_len]u8 = undefined;
var stderr_initialized = false;

fn ensureStderr() void {
    if (stderr_initialized) return;
    ensureInit(); // shares the threaded io context
    stderr_writer = std.Io.File.stderr().writerStreaming(threaded.io(), &stderr_buffer);
    stderr_initialized = true;
}

/// The buffered stdout writer. Output is not guaranteed visible until `flush()`
/// (or use `print`, which flushes for you). A program-output write through it
/// ends with `stdoutWrote`, which applies the buffering policy.
pub fn stdout() *Writer {
    if (is_freestanding) {
        return fsWriter();
    } else {
        ensureInit();
        return &file_writer.interface;
    }
}

/// Flush buffered stdout. No-op if nothing was ever written.
pub fn flush() void {
    if (is_freestanding) {
        return;
    } else {
        if (!initialized) return;
        file_writer.interface.flush() catch {};
    }
}

/// Set by the first `flushForPanic`, so a panic raised *inside* that flush
/// (stdout writer state the panic itself corrupted) doesn't try again.
var panic_flushed = false;

/// `flush()` for a panic handler (the CLI's `panic` in `main.zig`): push out
/// what the program printed before the crash, at most once per process. A
/// segfault in native code still loses the buffer; there is no safe point to
/// flush from there.
pub fn flushForPanic() void {
    if (panic_flushed) return;
    panic_flushed = true;
    flush();
}

/// End of one program-output write to `stdout()` (`print`, `io.write`): flush
/// it if the buffering policy says so. `newline` is whether the write
/// contained a `\n`, which is what flushes a line-buffered stdout. A fully
/// buffered stdout drains only when its buffer fills, on `flush()` (`io.flush`,
/// CLI teardown), or before anything is written to stderr (`stderrWriter`).
pub fn stdoutWrote(newline: bool) void {
    switch (stdout_buffering) {
        .none => flush(),
        .line => if (newline) flush(),
        .full => {},
    }
}

/// `io.stdout:setvbuf(mode)` (doc 65 §6): override the buffering policy for
/// the process stdout. The size argument Lua takes is accepted and ignored —
/// the buffer stays `buffer_len`. Flushes first, so switching to `none` or
/// `line` never strands output written under `full`.
pub fn setStdoutBuffering(mode: Buffering) void {
    if (is_freestanding) return;
    ensureInit();
    flush();
    stdout_buffering = mode;
}

/// printf-style line to stdout, flushed immediately. Swallows I/O errors —
/// failing to print a banner is not the VM's problem. For explicit error
/// handling, use `stdout()` directly.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    const w = stdout();
    w.print(fmt, args) catch {};
    flush();
}

/// The buffered stderr writer. Diagnostics and CLI error messages go here so
/// they don't interleave with a program's stdout. Getting it flushes stdout
/// first, so when both go to one place (`2>&1`, a terminal) what the program
/// printed before an error or warning appears before it, buffered or not.
pub fn stderrWriter() *Writer {
    if (is_freestanding) {
        return fsWriter();
    } else {
        flush();
        ensureStderr();
        return &stderr_writer.interface;
    }
}

/// printf-style line to stderr, flushed immediately. Swallows I/O errors.
pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    const w = stderrWriter();
    w.print(fmt, args) catch {};
    w.flush() catch {};
}

/// Largest source file the CLI will load (a sanity bound, not a language limit).
pub const max_source_bytes: usize = 64 * 1024 * 1024;

/// Read an entire source file into a NUL-terminated buffer — the `[:0]const u8`
/// form the lexer wants. File access is churny `std.Io` surface, funnelled here
/// with the rest of this module. Caller owns the returned buffer (free with
/// `gpa`). Reads larger than `max_source_bytes` fail with `error.StreamTooLong`.
pub fn readFileZ(gpa: std.mem.Allocator, io: Io, path: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        gpa,
        Io.Limit.limited(max_source_bytes),
        .of(u8),
        0,
    );
}

/// Write `data` to `path`, creating/truncating it. The symmetric counterpart of
/// `readFileZ`; funnels the churny `std.Io` file-write surface through this one
/// module. Used by the CLI's `--emit-traces` to drop a serialized trace cache.
pub fn writeFile(io: Io, path: []const u8, data: []const u8) !void {
    return std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// The `Io` behind the host primitives below: std's prebuilt single-threaded
/// instance. Unlike `Io.Threaded.init` it installs no signal handlers, which
/// matters in libmahina, where the process belongs to the host. Its clock is
/// stateless and its entropy calls lock internally, so any thread may call
/// these.
pub fn hostIo() Io {
    if (is_freestanding) @compileError("no host clock or entropy on freestanding");
    return std.Io.Threaded.global_single_threaded.io();
}

/// A single-threaded `std.Io.Threaded` backed by `gpa` that never installs
/// or restores `SIGIO` / `SIGPIPE` signal handlers (unlike `Threaded.init`,
/// which mutates process-wide signal dispositions for the call's lifetime).
/// Safe in `libmahina` and across concurrent host threads (doc 95 §9).
pub fn signalSafeThreaded(gpa: std.mem.Allocator) std.Io.Threaded {
    if (is_freestanding) @compileError("no threaded Io on freestanding");
    var t: std.Io.Threaded = .init_single_threaded;
    t.allocator = gpa;
    return t;
}

/// The host's monotonic clock in nanoseconds from an unspecified start
/// (`CLOCK_MONOTONIC` on Linux, `CLOCK_UPTIME_RAW` on macOS, QPC on Windows):
/// what the CLI and libmahina hand `Vm.setClockSource`.
pub fn monotonicNs() i64 {
    return @intCast(std.Io.Clock.awake.now(hostIo()).nanoseconds);
}

/// Fill `buf` with fresh OS entropy (`getrandom` on Linux), falling back to
/// std's process CSPRNG if the OS has none to give: what the CLI and
/// libmahina inject as `Vm.random_seed_source`.
pub fn hostEntropy(buf: []u8) void {
    const io = hostIo();
    std.Io.randomSecure(io, buf) catch std.Io.random(io, buf);
}

/// The longest text `formatFloat` produces, with room to spare: 21 integer
/// digits or `0.0000001` plus 17 significant digits, and a sign.
pub const float_text_max = 32;

/// A float's text, the one form `print`, `tostring` and `..` share: the
/// shortest digits that read back to the same value, positional for
/// `1e-7 <= |x| < 1e21` (and for zero, the infinities and NaN), in exponent
/// form outside it with the exponent's sign written (`3.333333333333333e+307`,
/// `5e-324`). Bounded by `float_text_max`, so a number always fits the small
/// fixed buffers its renderers use; positional text at the extremes ran to
/// 330 bytes and overran them.
pub fn formatFloat(buf: []u8, x: f64) []const u8 {
    std.debug.assert(buf.len >= float_text_max);
    const a = @abs(x);
    if (a == 0 or !std.math.isFinite(x) or (a >= 1e-7 and a < 1e21)) {
        return std.fmt.bufPrint(buf, "{d}", .{x}) catch unreachable;
    }
    var sci: [std.fmt.float.min_buffer_size]u8 = undefined;
    const s = std.fmt.float.render(&sci, x, .{ .mode = .scientific }) catch unreachable;
    const e = std.mem.indexOfScalar(u8, s, 'e').?;
    const exp = s[e + 1 ..];
    var n: usize = e + 1;
    @memcpy(buf[0..n], s[0..n]);
    if (exp[0] != '-') {
        buf[n] = '+';
        n += 1;
    }
    @memcpy(buf[n..][0..exp.len], exp);
    return buf[0 .. n + exp.len];
}

fn displayObject(v: Value) ?*const GcHeader {
    return switch (v.tag) {
        .heap_ref => if (v.heapType() == .string) null else v.asHeap(),
        .row_view => v.rowViewParent(),
        else => null,
    };
}

/// Render for tools without a heap, using diagnostic labels for objects.
pub fn writeValue(w: *Writer, v: Value) Writer.Error!void {
    return writeValueWithNumber(w, v, null);
}

/// Inspect existing display numbers without advancing the program's counter.
pub fn inspectValue(w: *Writer, heap: *const Heap, v: Value) Writer.Error!void {
    const number = if (displayObject(v)) |h| heap.display_numbers.get(h) else null;
    return writeValueWithNumber(w, v, number);
}

/// Default text conversion in the program, including assignment of the number.
pub fn writeProgramValue(w: *Writer, heap: *Heap, v: Value) (Writer.Error || std.mem.Allocator.Error)!void {
    const number = if (displayObject(v)) |h| try heap.displayNumber(h) else null;
    return writeValueWithNumber(w, v, number);
}

/// The bounded fallback text of a non-string program value.
pub fn programValueText(buf: *[128]u8, heap: *Heap, v: Value) std.mem.Allocator.Error![]const u8 {
    const number = if (displayObject(v)) |h| try heap.displayNumber(h) else null;
    var w = Writer.fixed(buf);
    writeValueWithNumber(&w, v, number) catch unreachable;
    return w.buffered();
}

/// `%p` text shares the default conversion's identity, including for row views.
pub fn programPointerText(buf: []u8, heap: *Heap, v: Value) std.mem.Allocator.Error![]const u8 {
    const h = displayObject(v) orelse return "(null)";
    const number = try heap.displayNumber(h);
    return if (v.isRowView())
        std.fmt.bufPrint(buf, "0x{x}#{d}", .{ number, v.rowViewRow() }) catch unreachable
    else
        std.fmt.bufPrint(buf, "0x{x}", .{number}) catch unreachable;
}

fn writeValueWithNumber(w: *Writer, v: Value, number: ?u64) Writer.Error!void {
    switch (v.tag) {
        .nil => try w.writeAll("nil"),
        .boolean => try w.writeAll(if (v.asBool()) "true" else "false"),
        .int => try w.print("{d}", .{v.asInt()}),
        .float => {
            var buf: [float_text_max]u8 = undefined;
            try w.writeAll(formatFloat(&buf, v.asFloat()));
        },
        .heap_ref => switch (v.heapType()) {
            // Strings print as their raw bytes (Lua `print`/`tostring` style).
            .string => try w.writeAll(string.String.fromHeader(v.asHeap()).bytes()),
            // A file handle, Lua-style ("file (0x…)" / "file (closed)").
            .file => {
                const closed = File.fromHeader(v.asHeap()).closed;
                if (number) |n| {
                    if (closed) try w.writeAll("file (closed)") else try w.print("file (0x{x})", .{n});
                } else {
                    try w.print("file ({s}<object {d}>)", .{ if (closed) "closed, " else "", v.asHeap().id });
                }
            },
            // A seeded PRNG userdata (doc 93 §2.4): matches File's display shape.
            .rng => if (number) |n|
                try w.print("rng (0x{x})", .{n})
            else
                try w.print("rng (<object {d}>)", .{v.asHeap().id}),
            .regex => try Regex.fromHeader(v.asHeap()).writeDisplay(w),
            else => if (number) |n|
                try w.print("{s}: 0x{x}", .{ @tagName(v.heapType()), n })
            else
                try w.print("{s}: <object {d}>", .{ @tagName(v.heapType()), v.asHeap().id }),
        },
        // Transient grid rows use their parent's number with the row index.
        .row_view => if (number) |n|
            try w.print("table: 0x{x}#{d}", .{ n, v.rowViewRow() })
        else
            try w.print("table: <object {d}>#{d}", .{ v.rowViewParent().id, v.rowViewRow() }),
    }
}

/// Convenience: print a `Value` to stdout followed by a newline.
pub fn printValue(v: Value) void {
    const w = stdout();
    writeValue(w, v) catch {};
    w.writeAll("\n") catch {};
    flush();
}

// ---------------------------------------------------------------------------
// Tests — exercise the formatting logic against an in-memory writer so they
// never depend on a real stdout.
// ---------------------------------------------------------------------------

fn renderValue(buf: []u8, v: Value) []const u8 {
    var w = Writer.fixed(buf);
    writeValue(&w, v) catch unreachable;
    return w.buffered();
}

test "writeValue renders scalars" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("nil", renderValue(&buf, Value.nil()));
    try std.testing.expectEqualStrings("true", renderValue(&buf, Value.boolean(true)));
    try std.testing.expectEqualStrings("false", renderValue(&buf, Value.boolean(false)));
    try std.testing.expectEqualStrings("-42", renderValue(&buf, Value.int(-42)));
    try std.testing.expectEqualStrings("3.5", renderValue(&buf, Value.float(3.5)));
}

test "formatFloat: positional inside [1e-7, 1e21), exponent form outside, always bounded" {
    var buf: [float_text_max]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 0.1, "0.1" },
        .{ 1.0 / 3.0, "0.3333333333333333" },
        .{ 1e20, "100000000000000000000" },
        .{ 1e21, "1e+21" },
        .{ -1e21, "-1e+21" },
        .{ 1e-7, "0.0000001" },
        .{ std.math.nextAfter(f64, 1e-7, 0), "9.999999999999998e-8" },
        .{ 1e308 / 3.0, "3.333333333333333e+307" },
        .{ -std.math.floatMax(f64), "-1.7976931348623157e+308" },
        .{ 5e-324, "5e-324" },
        .{ -2.2250738585072014e-308, "-2.2250738585072014e-308" },
        .{ 0.0, "0" },
        .{ std.math.inf(f64), "inf" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], formatFloat(&buf, c[0]));
    // The longest positional texts still fit.
    try std.testing.expect(formatFloat(&buf, -1.2345678901234567e-7).len <= float_text_max);
    try std.testing.expect(formatFloat(&buf, -123456789012345680000.0).len <= float_text_max);
}

test "writeValue prints a real string's bytes" {
    const str = try string.String.create(std.testing.allocator, "hello");
    defer str.destroy(std.testing.allocator);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", renderValue(&buf, Value.heap(&str.header)));
}

test "writeValue uses a diagnostic label without assigning a display number" {
    const object = @import("object.zig");
    var hdr = object.GcHeader.init(.table);
    var buf: [64]u8 = undefined;
    const s = renderValue(&buf, Value.heap(&hdr));
    try std.testing.expectEqualStrings("table: <object 0>", s);
}

test "display numbers share a parent across grid rows and a counter across files" {
    const testing = std.testing;
    var heap = Heap.init(testing.allocator);
    defer heap.deinit();
    const t = try heap.newTable();
    const file = try heap.newFile(0, .stdout, .{ .kind = .write }, "");
    const row = Value.rowView(&t.header, 3);
    const parent = Value.heap(&t.header);
    var buf: [128]u8 = undefined;
    var w = Writer.fixed(&buf);
    try inspectValue(&w, &heap, row);
    try testing.expectEqualStrings("table: <object 0>#3", w.buffered());
    try testing.expectEqual(@as(u64, 1), heap.next_display_number);

    try testing.expectEqualStrings("0x1#3", try programPointerText(&buf, &heap, row));
    try testing.expectEqualStrings("table: 0x1", try programValueText(&buf, &heap, parent));
    try testing.expectEqualStrings("file (0x2)", try programValueText(&buf, &heap, Value.heap(&file.header)));
    w = Writer.fixed(&buf);
    try inspectValue(&w, &heap, row);
    try testing.expectEqualStrings("table: 0x1#3", w.buffered());
    try testing.expectEqual(@as(u64, 3), heap.next_display_number);
}
