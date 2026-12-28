//! mahina — wasm32-freestanding browser entry.
//!
//! A thin C-ABI surface over the library `run` path so the VM can execute a
//! mahina source chunk *in the browser*, with no host I/O. It mirrors
//! `main.zig`'s `runSource` minus everything host-bound: there is no file read,
//! no stdout fd, no process exit — the program's `print` output is captured into
//! an in-memory `io.Writer.fixed` sink, and the run's artifacts (keyframe
//! snapshot, effect log, trace cache) are returned as owned byte buffers that
//! JS copies out of linear memory.
//!
//! Why this exists: wasm is the platform that *cannot* cheat on mahina's own
//! determinism rules — there is no clock syscall here, so `clock()` is forced to
//! flow through the injected `ClockSource` (backed by a JS `host_now_ns` import),
//! exactly as `docs/design/02-determinism.md` intends. Two different engines
//! (this one and the native binary) agreeing byte-for-byte is the strongest
//! determinism check we have; see the dual-execution differential validator.
//!
//! ABI (all integers little-endian u32 unless noted; wasm32 ⇒ pointer == u32):
//!   import  env.host_now_ns() i64          — monotonic-ish ns from the host (JS)
//!   export  mahina_alloc(len) -> ptr         — allocate `len` bytes in linear mem
//!   export  mahina_free(ptr, len)            — free a prior `mahina_alloc`
//!   export  mahina_run(src_ptr, src_len, args_ptr, args_len, files_ptr, files_len) -> *Result
//!   export  mahina_free_result(*Result)      — free a Result and all its buffers
//!   export  mahina_check(src_ptr, src_len) -> *CheckResult
//!   export  mahina_free_check_result(*CheckResult)
//!   export  mahina_format(src_ptr, src_len) -> *FormatResult
//!   export  mahina_free_format_result(*FormatResult)
//!   export  mahina_replay(src_ptr, src_len, eff_ptr, eff_len, stop_after) -> *ReplayResult
//!   export  mahina_free_replay_result(*ReplayResult)
//!   export  mahina_panic_message_ptr() -> ptr, mahina_panic_message_len() -> len
//!                                            — the last panic's message (a trap
//!                                            reaches JS without one)
//!
//! Result layout (extern struct, read by JS via DataView):
//!   u32 status        0 = ok, 1 = error (see `diag` for the message)
//!   {u32 ptr,u32 len} stdout     program output (tab/newline formatted)
//!   {u32 ptr,u32 len} keyframe   binschema keyframe snapshot
//!   {u32 ptr,u32 len} effects    binschema effect log
//!   {u32 ptr,u32 len} trace      binschema trace cache
//!   {u32 ptr,u32 len} diag       human-readable diagnostics / error text (utf8)
//!   u32 error_line    1-based source line of a runtime error (0 = none)
//!   u32 error_start   byte offset [start,end) of the faulting span (for a squiggle)
//!   u32 error_end
//!   {u32 ptr,u32 len} backtrace  structured call chain blob (see encodeBacktrace;
//!                                empty when there's no located runtime error):
//!                                u32 frame_count, then per frame deepest-first
//!                                { u32 proto_id, line, start, end, thread, flags,
//!                                  name_len, [name_len]u8 }
//!   (further fields are appended after `backtrace` — exec timing, the step-replay
//!    index `safepoint_*`/`safepoint_lines`, the bytecode-view `disasm` blob, and
//!    the `chunks` table that names the file every `proto_id` is in; each is
//!    documented at its field in the `Result` struct below. New fields are
//!    always appended last so existing JS DataView offsets stay stable.)
//!
//! Files: a program's other files (what `require`/`loadfile`/`dofile` read) come
//! in as the `files` blob of `mahina_run`: u32 count, then per file
//! { u32 path_len, [path_len]u8 path, u32 text_len, [text_len]u8 text }. Paths are
//! relative to the program's directory and matched after `relpath.normalize`, so
//! `./mod.mah` and `mod.mah` name the same file. Replay needs no files: the
//! reads are `file_read` effects in the log.
//!
//! CheckResult layout (compile-only validation; for the in-browser editor's live
//! linter — parse + compile WITHOUT running the program, so there are no side
//! effects and no risk of an infinite loop hanging the tab):
//!   u32 status        0 = no errors, 1 = at least one error diagnostic
//!   {u32 ptr,u32 len} diags      ptr → array of `Diag`; len is the *record count*
//!                                (NOT a byte length). JS strides @sizeof(Diag).
//! Diag (extern struct, 24 bytes): { u32 severity (0=error,1=warning), u32 start,
//!   u32 end, u32 line (1-based), {u32 ptr,u32 len} msg (owned utf8) }. `start`/
//!   `end` are byte offsets [start,end) into the source the editor passed in.
//!
//! FormatResult layout (the source formatter, doc 83; pure, runs nothing):
//!   u32 status        0 = formatted, 1 = syntax errors (see `diags`),
//!                     2 = a comment the formatter will not move, 3 = out of memory
//!   {u32 ptr,u32 len} text       the formatted source (utf8); empty unless status 0
//!   {u32 ptr,u32 len} diags      as in CheckResult (record count in `len`); status 1
//!
//! Each non-empty buffer is an independent `wasm_allocator` allocation; the
//! Result/CheckResult struct is one too. `mahina_free_result` /
//! `mahina_free_check_result` free them all.

const std = @import("std");
const mahina = @import("mahina");

const Diagnostics = mahina.diag.Diagnostics;

/// Linear-memory allocator for freestanding wasm (backed by `memory.grow`).
const gpa = std.heap.wasm_allocator;

/// The host clock import. JS supplies a monotonic-ish nanosecond counter
/// (e.g. `performance.now() * 1e6`). In `record` mode every `clock()` call is
/// logged; in `replay` mode the log is fed back and this is never consulted.
extern "env" fn host_now_ns() i64;

fn wasmClockNs(_: *anyopaque) i64 {
    return host_now_ns();
}

/// `ClockSource.ctx` is unused (the import needs no state) — point it anywhere.
var clock_ctx: u8 = 0;

/// The host seed import for `random()`. JS supplies one nondeterministic 64-bit
/// seed (e.g. from `crypto.getRandomValues`); the VM owns the PRNG and reproduces
/// the whole draw stream from it. In `record` mode the seed is logged once; in
/// `replay` mode the log is fed back and this is never consulted.
extern "env" fn host_random_seed() i64;

fn wasmRandomSeed(_: *anyopaque) u64 {
    return @bitCast(host_random_seed());
}

/// `RandomSeedSource.ctx` is unused (the import needs no state) — point it anywhere.
var rng_ctx: u8 = 0;

/// The last panic's message. A freestanding panic can only trap, and the trap
/// reaches JS as a bare "unreachable"; the host reads this to say what failed.
/// Longer messages are cut at the buffer's end.
var panic_buf: [1024]u8 = undefined;
var panic_len: u32 = 0;

fn wasmPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const n = @min(msg.len, panic_buf.len);
    @memcpy(panic_buf[0..n], msg[0..n]);
    panic_len = @intCast(n);
    @trap();
}

pub const panic = std.debug.FullPanic(wasmPanic);

export fn mahina_panic_message_ptr() u32 {
    return @intFromPtr(&panic_buf);
}

export fn mahina_panic_message_len() u32 {
    return panic_len;
}

/// A (pointer, length) pair into linear memory, as two u32s for JS DataView.
const Buf = extern struct {
    ptr: u32 = 0,
    len: u32 = 0,
};

/// The fixed result block JS reads after `mahina_run`. See the file header.
const Result = extern struct {
    status: u32 = 0,
    stdout: Buf = .{},
    keyframe: Buf = .{},
    effects: Buf = .{},
    trace: Buf = .{},
    diag: Buf = .{},
    /// Runtime-error location, set only on a *run* failure (status 1 with a
    /// faulting frame). `error_line == 0` ⇒ no located runtime error.
    error_line: u32 = 0,
    error_start: u32 = 0,
    error_end: u32 = 0,
    /// Structured backtrace blob (see `encodeBacktrace`); empty unless a located
    /// runtime error. Appended last so existing JS field offsets stay stable.
    backtrace: Buf = .{},
    /// VM-execute-only wall time in nanoseconds (the `vm.run` call alone — excludes
    /// parse/compile and artifact serialization), measured via the host clock
    /// import. Set on both the success and run-error paths. Appended last so prior
    /// JS field offsets stay stable.
    exec_ns: u64 = 0,
    /// Total instruction-boundary safepoint count of a pure tier-0 replay of this
    /// run (the step-debugger's step count). 0 when the replay index couldn't be
    /// built (e.g. a run failure) — the UI then offers no replay. See
    /// `buildReplayIndex`. Appended last so prior JS field offsets stay stable.
    safepoint_count: u32 = 0,
    /// 1 if the replay index hit the `safepoint_cap` before the program finished
    /// (stepping is bounded to the first `safepoint_count` steps — logged, never
    /// silent); 0 otherwise.
    safepoint_capped: u32 = 0,
    /// Line-per-safepoint index for line-grain stepping: a blob of `safepoint_count`
    /// little-endian `{u32 proto_id, u32 line, u32 flags}` triples, where entry k
    /// is the instruction pending at safepoint k+1 (its 1-based source line, and
    /// the proto that names the file the line is in — see `chunks`). Flags bit 0:
    /// a replay can stop there (see `Vm.SafepointLine.stoppable`). Empty when
    /// `safepoint_count == 0`.
    safepoint_lines: Buf = .{},
    /// Static disassembly of every proto in this program (the bytecode view the
    /// step-replay panel renders, indexed by the replay cursor's `proto_id`). A
    /// self-describing little-endian blob; see `buildDisasm` for the layout. Empty
    /// when the disassembly couldn't be built. Appended last so prior JS field
    /// offsets stay stable.
    disasm: Buf = .{},
    /// Per-trace **execution log** (`execlogser.ExecLogFile`) for the JIT-trace
    /// iteration animation: for every cached trace, the recorded entries/exit-ramps
    /// and their per-iteration events. Empty when no trace executed (no hot loop).
    /// Appended last so prior JS field offsets stay stable.
    exec_log: Buf = .{},
    /// JIT execution-**coverage** artifact (`coverageser.CoverageFile`): the
    /// aggregate native-vs-tier-0 split (by iterations; time is n/a in wasm — no
    /// rdtsc) plus the event counters and per-anchor breakdown. The playground run
    /// forces `config.coverage = true`, so this is always present after a
    /// successful run with at least one back-edge. Appended last so prior JS field
    /// offsets stay stable.
    coverage: Buf = .{},
    /// Every chunk the run compiled, so a `proto_id` anywhere in this Result or
    /// its artifacts can be named a file (see `buildChunks` for the layout).
    /// Entry 0 is the program itself; the rest are the chunks `require`/
    /// `loadfile`/`dofile`/`load` compiled, in load order. Set on success and
    /// on a runtime error.
    chunks: Buf = .{},
    /// The `proto_id` the runtime error's `error_line` is in (0 with no
    /// located error). Appended last so prior JS field offsets stay stable.
    error_proto_id: u32 = 0,
};

/// One compile diagnostic, flattened for JS (24 bytes; see file header). `start`/
/// `end` are byte offsets into the source; `msg` is an owned utf8 buffer.
const Diag = extern struct {
    severity: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
    line: u32 = 0,
    msg: Buf = .{},
};

/// The result of `mahina_check`: a flat array of `Diag` (or null when clean). Note
/// `diags.len` is the *record count*, not a byte length.
const CheckResult = extern struct {
    status: u32 = 0,
    diags: Buf = .{},
};

/// The result of `mahina_format` (see the file header).
const FormatResult = extern struct {
    status: u32 = 0,
    text: Buf = .{},
    diags: Buf = .{},
};

/// The state at one replay step (see `mahina_replay`). All buffers are owned and
/// freed by `mahina_free_replay_result`.
const ReplayResult = extern struct {
    /// 0 = ok (suspended at the step, or finished), 1 = error (`diag` has why).
    status: u32 = 0,
    /// Program output accumulated up to this step (`print` so far).
    stdout: Buf = .{},
    /// Whole-VM keyframe snapshot AT this step (the heap graph + roots), decodable
    /// by the generated `SnapshotFileDecoder` — the source of the locals/globals view.
    keyframe: Buf = .{},
    /// Error text, set only when `status == 1`.
    diag: Buf = .{},
    /// 1-based source line of the instruction *pending* at this step (0 when the
    /// program already finished, or no span was available).
    current_line: u32 = 0,
    /// UTF-8 byte span [start,end) of that pending instruction (for the editor's
    /// current-line highlight). Both 0 when finished / unavailable.
    current_start: u32 = 0,
    current_end: u32 = 0,
    /// Live call depth at this step (number of active frames).
    depth: u32 = 0,
    /// 1 if the program ran to completion before reaching the requested step
    /// (`stop_after` was at/after the last safepoint); 0 if suspended mid-run.
    finished: u32 = 0,
    /// Structured call-chain blob at this step (deepest-first; same format as
    /// `Result.backtrace`, see `encodeBacktrace`). Empty when finished.
    backtrace: Buf = .{},
    /// Replay cursor at this step: the `Proto.id` of the live (innermost) frame
    /// and its `pc` — i.e. the index of the pending instruction within that
    /// proto's disassembly (`Result.disasm`). Both 0 when finished/unavailable.
    /// Appended last so prior JS field offsets stay stable.
    proto_id: u32 = 0,
    pc: u32 = 0,
    /// The safepoint the replay actually stopped at (`safepoint_seq`), 0 when
    /// finished. It equals `stop_after` for a step the index marks
    /// stoppable. A step inside nested code (a native running mahina code
    /// through a Zig re-entry) is not, and a stop asked for there lands at
    /// the first stoppable step after it (doc 68 §8).
    stopped_at: u32 = 0,
    /// The suspended coroutines at this step and their call chains (see
    /// `encodeCoroutines`). Empty when there are none or finished.
    coroutines: Buf = .{},
    /// Doc 86 §4: the locals visible in the live (innermost) frame at `pc`
    /// (see `encodeLocals`). Empty when finished or there are none.
    locals: Buf = .{},
};

/// Wrap an owned byte slice as a `Buf` (transfers ownership to JS; freed by
/// `mahina_free_result`). An empty slice yields a null `Buf`.
fn bufFromSlice(bytes: []u8) Buf {
    if (bytes.len == 0) return .{};
    return .{ .ptr = @intCast(@intFromPtr(bytes.ptr)), .len = @intCast(bytes.len) };
}

/// Free a `Buf` previously handed to JS, if non-empty.
fn freeBuf(b: Buf) void {
    if (b.len == 0) return;
    const ptr: [*]u8 = @ptrFromInt(@as(usize, b.ptr));
    gpa.free(ptr[0..@as(usize, b.len)]);
}

// --- exports ---------------------------------------------------------------

/// The guaranteed-tail-call capability gate, exported so the browser can verify
/// it at runtime. Runs `iterations` handler-to-handler `@call(.always_tail)`
/// hops (see `dispatch.zig`); returns the accumulator, which equals `iterations`
/// iff every frame was reused (O(1) stack). Two roles:
///   1. *Compile-time gate* — merely exporting this forces `dispatch.zig` to be
///      compiled for `wasm32 + tail_call`. `@call(.always_tail)` is a hard
///      guarantee: if wasm couldn't emit a real tail call, `zig build wasm`
///      would fail here rather than silently grow the stack. This is pillar #4
///      ("Stay on Zig's bedrock") holding on the browser target.
///   2. *Runtime gate* — a Vitest test (viz/test/) calls this with ~2M
///      iterations; completing without a stack overflow proves the browser
///      engine honours `return_call`.
export fn mahina_dispatch_smoke(iterations: u32) u32 {
    return @intCast(mahina.dispatch.run(@as(u64, iterations)));
}

/// Allocate `len` bytes of linear memory for JS to write a source chunk into.
/// Returns 0 on OOM. Free with `mahina_free` (or it is consumed by `mahina_run`,
/// which copies the source and frees nothing of the caller's — JS still owns it).
export fn mahina_alloc(len: u32) u32 {
    if (len == 0) return 0;
    const slice = gpa.alloc(u8, @as(usize, len)) catch return 0;
    return @intCast(@intFromPtr(slice.ptr));
}

/// Free a buffer obtained from `mahina_alloc`.
export fn mahina_free(ptr: u32, len: u32) void {
    if (ptr == 0 or len == 0) return;
    const p: [*]u8 = @ptrFromInt(@as(usize, ptr));
    gpa.free(p[0..@as(usize, len)]);
}

/// Parse, compile, and run a source chunk; return an owned `*Result` (0 on a
/// catastrophic allocation failure before a Result exists). The source bytes at
/// `[src_ptr, src_ptr+src_len)` are read but not freed — JS still owns that
/// buffer and frees it with `mahina_free`.
export fn mahina_run(src_ptr: u32, src_len: u32, args_ptr: u32, args_len: u32, files_ptr: u32, files_len: u32) ?*Result {
    const res = gpa.create(Result) catch return null;
    res.* = .{};

    const src: []const u8 = blk: {
        if (src_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, src_ptr));
        break :blk p[0..@as(usize, src_len)];
    };

    // The packed argv blob (may be empty). Decoded into a `[][]const u8` inside
    // `run`, which owns the freeing; the blob memory itself is borrowed (freed by
    // the JS caller after `mahina_run` returns), so `populateArgs` must intern (it
    // does) before we return.
    const args_blob: []const u8 = blk: {
        if (args_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, args_ptr));
        break :blk p[0..@as(usize, args_len)];
    };
    // The program's other files (borrowed like the argv blob; see the header).
    const files_blob: []const u8 = blk: {
        if (files_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, files_ptr));
        break :blk p[0..@as(usize, files_len)];
    };

    run(res, src, args_blob, files_blob) catch |err| {
        // Best-effort: surface the error name as diagnostics text. If even that
        // allocation fails, leave diag null; status still flags the failure.
        res.status = 1;
        if (res.diag.len == 0) {
            if (gpa.dupe(u8, @errorName(err))) |name| {
                res.diag = bufFromSlice(name);
            } else |_| {}
        }
    };
    return res;
}

/// Free a `Result` and every buffer it owns.
export fn mahina_free_result(res: ?*Result) void {
    const r = res orelse return;
    freeBuf(r.stdout);
    freeBuf(r.keyframe);
    freeBuf(r.effects);
    freeBuf(r.trace);
    freeBuf(r.diag);
    freeBuf(r.backtrace);
    freeBuf(r.safepoint_lines);
    freeBuf(r.disasm);
    freeBuf(r.exec_log);
    freeBuf(r.coverage);
    freeBuf(r.chunks);
    gpa.destroy(r);
}

/// Parse + compile a source chunk and return its diagnostics — *without running
/// it*. This is the editor's live-validation entry: it stops after the frontend,
/// so there are no side effects and a user's infinite loop can never hang the
/// tab. Returns 0 only on a catastrophic allocation failure before a CheckResult
/// exists. The source bytes are read but not freed (JS still owns them).
export fn mahina_check(src_ptr: u32, src_len: u32) ?*CheckResult {
    const res = gpa.create(CheckResult) catch return null;
    res.* = .{};

    const src: []const u8 = blk: {
        if (src_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, src_ptr));
        break :blk p[0..@as(usize, src_len)];
    };

    check(res, src) catch {
        // An allocation failure while gathering diagnostics: report the failure
        // via status but hand back whatever (possibly empty) array we have.
        res.status = 1;
    };
    return res;
}

/// Free a `CheckResult`, every `Diag.msg`, and the `Diag` array itself.
export fn mahina_free_check_result(res: ?*CheckResult) void {
    const r = res orelse return;
    if (r.diags.len != 0) {
        const base: [*]Diag = @ptrFromInt(@as(usize, r.diags.ptr));
        const diags = base[0..@as(usize, r.diags.len)];
        for (diags) |d| freeBuf(d.msg);
        gpa.free(diags);
    }
    gpa.destroy(r);
}

/// Format `source` in the one standard style (doc 83). The editor's Format
/// command. Pure: nothing runs. Returns 0 only on a catastrophic allocation
/// failure before a FormatResult exists. The source bytes are read, not freed.
export fn mahina_format(src_ptr: u32, src_len: u32) ?*FormatResult {
    const res = gpa.create(FormatResult) catch return null;
    res.* = .{};
    const src: []const u8 = blk: {
        if (src_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, src_ptr));
        break :blk p[0..@as(usize, src_len)];
    };
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    const text = mahina.format.format(gpa, src, &diags) catch |e| {
        switch (e) {
            error.OutOfMemory => res.status = 3,
            error.UnplacedComment => res.status = 2,
            error.SyntaxError => {
                res.status = 1;
                res.diags = collectDiags(diags.list.items) catch {
                    res.status = 3;
                    return res;
                };
            },
        }
        return res;
    };
    res.text = bufFromSlice(text);
    return res;
}

/// Free a `FormatResult`, its text, and its diagnostics.
export fn mahina_free_format_result(res: ?*FormatResult) void {
    const r = res orelse return;
    freeBuf(r.text);
    if (r.diags.len != 0) {
        const base: [*]Diag = @ptrFromInt(@as(usize, r.diags.ptr));
        const items = base[0..@as(usize, r.diags.len)];
        for (items) |d| freeBuf(d.msg);
        gpa.free(items);
    }
    gpa.destroy(r);
}

/// Replay `source` forward to instruction-boundary safepoint `stop_after` and
/// return the VM state there (the stateless "replay to k" the step-debugger UI
/// drives). The recorded effect log at `[eff_ptr, eff_ptr+eff_len)` (the `effects`
/// blob from a prior `mahina_run`) is fed back in `.replay` mode, so re-running to
/// the same `stop_after` yields identical state every time. Runs in **pure tier-0**
/// (no trace execution), matching the `Result.safepoint_count` index, so every
/// loop iteration is its own step. `stop_after` is clamped to `safepoint_cap`.
///
/// Returns 0 only on a catastrophic allocation failure before a ReplayResult
/// exists. The source/effect bytes are read but not freed (JS still owns them).
export fn mahina_replay(src_ptr: u32, src_len: u32, eff_ptr: u32, eff_len: u32, args_ptr: u32, args_len: u32, stop_after: u32) ?*ReplayResult {
    const res = gpa.create(ReplayResult) catch return null;
    res.* = .{};

    const src: []const u8 = blk: {
        if (src_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, src_ptr));
        break :blk p[0..@as(usize, src_len)];
    };
    const eff: []const u8 = blk: {
        if (eff_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, eff_ptr));
        break :blk p[0..@as(usize, eff_len)];
    };
    // The recorded run's argv blob (see `mahina_run`): `arg` and the chunk
    // name must be what that run saw.
    const args_blob: []const u8 = blk: {
        if (args_len == 0) break :blk &[_]u8{};
        const p: [*]const u8 = @ptrFromInt(@as(usize, args_ptr));
        break :blk p[0..@as(usize, args_len)];
    };

    replayRun(res, src, eff, args_blob, stop_after, .{}) catch |err| {
        res.status = 1;
        if (res.diag.len == 0) {
            if (gpa.dupe(u8, @errorName(err))) |name| {
                res.diag = bufFromSlice(name);
            } else |_| {}
        }
    };
    return res;
}

const ReplayConfig = struct {
    system_groups: mahina.system.Groups = playground_groups,
    lua_io_errors: bool = false,
    test_config_json: []const u8 = "",
    pkg_map_json: []const u8 = "",
};

fn sliceFromPtr(ptr: u32, len: u32) []const u8 {
    if (len == 0) return &[_]u8{};
    const p: [*]const u8 = @ptrFromInt(@as(usize, ptr));
    return p[0..@as(usize, len)];
}

/// Extended deterministic step-replay (doc 96 §3.7): accepts the recorded
/// `system_groups` bitmask, `lua_io_errors`, `test_config` JSON, and
/// `package_map` JSON so CLI / `mahina test --record` recordings replay
/// byte-identically in the browser.
export fn mahina_replay_ex(
    src_ptr: u32,
    src_len: u32,
    eff_ptr: u32,
    eff_len: u32,
    args_ptr: u32,
    args_len: u32,
    stop_after: u32,
    sys_mask: u32,
    lua_io_errors: u32,
    tc_ptr: u32,
    tc_len: u32,
    pm_ptr: u32,
    pm_len: u32,
) ?*ReplayResult {
    const res = gpa.create(ReplayResult) catch return null;
    res.* = .{};
    const cfg = ReplayConfig{
        .system_groups = mahina.test_record.systemGroupsFromMask(sys_mask),
        .lua_io_errors = lua_io_errors != 0,
        .test_config_json = sliceFromPtr(tc_ptr, tc_len),
        .pkg_map_json = sliceFromPtr(pm_ptr, pm_len),
    };
    replayRun(res, sliceFromPtr(src_ptr, src_len), sliceFromPtr(eff_ptr, eff_len), sliceFromPtr(args_ptr, args_len), stop_after, cfg) catch |err| {
        res.status = 1;
        if (res.diag.len == 0) {
            if (gpa.dupe(u8, @errorName(err))) |name| {
                res.diag = bufFromSlice(name);
            } else |_| {}
        }
    };
    return res;
}

/// Build the step-replay index, disassembly, and chunk list for an already
/// recorded CLI/test effect log (used by `mahina viz --replay <dir>`).
export fn mahina_index_replay(
    src_ptr: u32,
    src_len: u32,
    eff_ptr: u32,
    eff_len: u32,
    args_ptr: u32,
    args_len: u32,
    sys_mask: u32,
    lua_io_errors: u32,
    tc_ptr: u32,
    tc_len: u32,
    pm_ptr: u32,
    pm_len: u32,
) ?*Result {
    const res = gpa.create(Result) catch return null;
    res.* = .{};
    const cfg = ReplayConfig{
        .system_groups = mahina.test_record.systemGroupsFromMask(sys_mask),
        .lua_io_errors = lua_io_errors != 0,
        .test_config_json = sliceFromPtr(tc_ptr, tc_len),
        .pkg_map_json = sliceFromPtr(pm_ptr, pm_len),
    };
    indexRecordedReplay(res, sliceFromPtr(src_ptr, src_len), sliceFromPtr(eff_ptr, eff_len), sliceFromPtr(args_ptr, args_len), cfg) catch |err| {
        res.status = 1;
        if (res.diag.len == 0) {
            if (gpa.dupe(u8, @errorName(err))) |name| {
                res.diag = bufFromSlice(name);
            } else |_| {}
        }
    };
    return res;
}

/// Free a `ReplayResult` and every buffer it owns.
export fn mahina_free_replay_result(res: ?*ReplayResult) void {
    const r = res orelse return;
    freeBuf(r.stdout);
    freeBuf(r.keyframe);
    freeBuf(r.diag);
    freeBuf(r.backtrace);
    freeBuf(r.coroutines);
    freeBuf(r.locals);
    gpa.destroy(r);
}

fn applyReplayConfig(vm: *mahina.interp.Vm, arena: std.mem.Allocator, cfg: ReplayConfig) !void {
    vm.io_errors = if (cfg.lua_io_errors) .lua else .raise;
    try vm.enableSystem(cfg.system_groups);
    try vm.enableAio(null);
    if (cfg.test_config_json.len > 0) {
        vm.test_config = try mahina.test_record.parseTestConfigJson(arena, cfg.test_config_json);
    }
    if (cfg.pkg_map_json.len > 0) {
        const pm = try mahina.test_record.parsePackageMapJson(arena, cfg.pkg_map_json);
        if (!pm.isEmpty()) try vm.setPackageMap(pm, null);
    }
}

fn indexRecordedReplay(res: *Result, source: []const u8, eff_bytes: []const u8, args_blob: []const u8, cfg: ReplayConfig) !void {
    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();

    const src0 = try gpa.allocSentinel(u8, source.len, 0);
    defer gpa.free(src0);
    @memcpy(src0, source);

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = mahina.parser.parse(gpa, src0, &diags) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer tree.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }

    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();
    try applyReplayConfig(&vm, cfg_arena.allocator(), cfg);

    var out_buf: [64 * 1024]u8 = undefined;
    var sink = mahina.io.Writer.fixed(&out_buf);
    vm.out = &sink;

    vm.effect_mode = .replay;
    if (eff_bytes.len > 0) {
        try mahina.effectser.decodeInto(vm.effect_log, vm.gpa, eff_bytes);
    }
    vm.setRecordSafepointLines(true);
    vm.setSuspendCtl(.{ .after_safepoints = safepoint_cap });

    const argv = try parseArgv(args_blob);
    defer gpa.free(argv);
    var chunk = mahina.compiler.compileWithOptions(gpa, vm.heap, src0, tree.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
        .chunk_name = chunkName(argv),
    }) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer chunk.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }
    if (argv.len > 0) try vm.populateArgs(argv);

    const capped: bool = if (vm.start(chunk.proto)) |outcome|
        outcome == .suspended
    else |err| blk: {
        // Recordings of failing/timed-out tests may end in a runtime error or
        // finish after assertion failures: still return the recorded safepoint
        // index so the visualiser can step up to the failure!
        if (vm.describeFault(err, gpa)) |fault| {
            res.diag = bufFromSlice(@constCast(fault.message));
            res.error_proto_id = fault.proto_id;
            res.error_line = fault.line;
            res.error_start = fault.start;
            res.error_end = fault.end;
            res.backtrace = bufFromSlice(encodeBacktrace(fault.frames) catch &.{});
            gpa.free(fault.frames);
        } else |_| {}
        break :blk false;
    };
    const lines = vm.safepoint_lines.items;
    res.safepoint_count = @intCast(lines.len);
    res.safepoint_capped = if (capped) 1 else 0;
    if (lines.len > 0) {
        var blob = try gpa.alloc(u8, lines.len * 12);
        for (lines, 0..) |sl, i| {
            std.mem.writeInt(u32, blob[i * 12 ..][0..4], sl.proto_id, .little);
            std.mem.writeInt(u32, blob[i * 12 + 4 ..][0..4], sl.line, .little);
            std.mem.writeInt(u32, blob[i * 12 + 8 ..][0..4], @intFromBool(sl.stoppable), .little);
        }
        res.safepoint_lines = bufFromSlice(blob);
    }
    res.stdout = bufFromSlice(try gpa.dupe(u8, sink.buffered()));
    res.effects = bufFromSlice(try gpa.dupe(u8, eff_bytes));
    res.status = 0;
    buildDisasm(res, chunk.proto, &vm);
    buildChunks(res, chunk.proto, &vm);
}

fn replayRun(res: *ReplayResult, source: []const u8, eff_bytes: []const u8, args_blob: []const u8, stop_after: u32, cfg: ReplayConfig) !void {
    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();

    const src0 = try gpa.allocSentinel(u8, source.len, 0);
    defer gpa.free(src0);
    @memcpy(src0, source);

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    var tree = mahina.parser.parse(gpa, src0, &diags) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer tree.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }

    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();
    // The recording's natives, installed in the recording's order (object ids).
    try applyReplayConfig(&vm, cfg_arena.allocator(), cfg);

    var out_buf: [64 * 1024]u8 = undefined;
    var sink = mahina.io.Writer.fixed(&out_buf);
    vm.out = &sink;

    // Feed the recorded nondeterministic inputs back, deterministically. No
    // clock/seed source is injected: `.replay` reads the log, never the host.
    vm.effect_mode = .replay;
    if (eff_bytes.len > 0) {
        // String results (getenv/file_read) are re-interned into `vm.heap`;
        // the effect-log GC root keeps them alive while the cursor feeds them back.
        try mahina.effectser.decodeInto(vm.effect_log, vm.gpa, eff_bytes);
    }
    // Pure tier-0: trace recording/execution stays off (the default), so each
    // instruction is one safepoint — matching `Result.safepoint_count`.
    vm.setSuspendCtl(.{ .after_safepoints = @min(@as(u64, stop_after), safepoint_cap) });

    const argv = try parseArgv(args_blob);
    defer gpa.free(argv);
    var chunk = mahina.compiler.compileWithOptions(gpa, vm.heap, src0, tree.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
        .chunk_name = chunkName(argv),
    }) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer chunk.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }
    // As the recorded run did, after its compile.
    if (argv.len > 0) try vm.populateArgs(argv);

    const outcome = vm.start(chunk.proto) catch |err| {
        // A runtime fault during replay: surface it the same way the live run does
        // (located message + backtrace), plus whatever printed before it.
        res.status = 1;
        const fault = try vm.describeFault(err, gpa);
        res.diag = bufFromSlice(@constCast(fault.message));
        res.proto_id = fault.proto_id;
        res.current_line = fault.line;
        res.current_start = fault.start;
        res.current_end = fault.end;
        res.backtrace = bufFromSlice(try encodeBacktrace(fault.frames));
        gpa.free(fault.frames);
        res.stdout = bufFromSlice(try gpa.dupe(u8, sink.buffered()));
        res.depth = vm.depth;
        return;
    };

    switch (outcome) {
        .suspended => {
            res.finished = 0;
            res.depth = vm.depth;
            const frame = &vm.frames[vm.depth - 1];
            const proto = frame.closure.proto;
            res.proto_id = proto.id;
            res.pc = @intCast(frame.pc);
            res.stopped_at = @intCast(vm.safepoint_seq);
            if (frame.pc < proto.spans.len) {
                const span = proto.spans[frame.pc];
                res.current_line = span.line;
                res.current_start = span.start;
                res.current_end = span.end;
            }
            // Deepest-first call chain at this step (same encoding as a fault's),
            // through the resumers of a running coroutine, and the suspended
            // coroutines' chains (doc 73).
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const frames = try vm.backtraceFrames(arena.allocator(), .chain);
            res.backtrace = bufFromSlice(try encodeBacktrace(frames));
            res.coroutines = bufFromSlice(try encodeCoroutines(try vm.suspendedCoroutines(arena.allocator())));
            // A literal's span is into its own chunk's source; only the root
            // chunk's is at hand.
            const same_chunk = std.mem.eql(u8, proto.chunk, vm.frames[0].closure.proto.chunk);
            res.locals = bufFromSlice(try encodeLocals(proto, @intCast(frame.pc), if (same_chunk) source else ""));
        },
        .finished => {
            // Ran to completion before `stop_after`: final state, no pending line.
            res.finished = 1;
            res.depth = 0;
        },
    }

    // The heap snapshot at this step (mid-run on suspend, final on finish) and the
    // output so far. `encodeSnapshot` is sound mid-execution (proven by F2c).
    res.keyframe = bufFromSlice(try mahina.keyframeser.encodeSnapshot(gpa, &vm));
    res.stdout = bufFromSlice(try gpa.dupe(u8, sink.buffered()));
    res.status = 0;
}

// --- the run path (mirrors main.zig runSource, host-free) ------------------

/// The main chunk's name: the script name, `argv[0]`, as the CLI names it
/// after the script path, so a run's error locations match the native run's.
/// `main` when the host passes no argv.
fn chunkName(argv: []const []const u8) []const u8 {
    return if (argv.len > 0) argv[0] else "main";
}

/// Decode the packed argv blob the JS host builds (see `runSource` in
/// `viz/src/wasm/mahina.ts`): a little-endian `u32 count`, then `count` records of
/// `{ u32 len; u8[len] }`. Returns a gpa-owned slice of borrowed sub-slices that
/// point into `blob` (no string copies — `populateArgs` interns them). The caller
/// frees the returned outer slice; `blob` stays owned by the FFI caller. An empty
/// blob yields an empty argv. Any length that overruns the blob is `Malformed`.
fn parseArgv(blob: []const u8) ![]const []const u8 {
    if (blob.len == 0) return &[_][]const u8{};
    if (blob.len < 4) return error.Malformed;
    const count = std.mem.readInt(u32, blob[0..4], .little);
    var argv = try gpa.alloc([]const u8, count);
    errdefer gpa.free(argv);
    var off: usize = 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (off + 4 > blob.len) return error.Malformed;
        const len = std.mem.readInt(u32, blob[off..][0..4], .little);
        off += 4;
        if (off + len > blob.len) return error.Malformed;
        argv[i] = blob[off .. off + len];
        off += len;
    }
    return argv;
}

/// The browser has a clock and entropy but no files, stdin, environment or wall
/// clock (doc 65 §3): only those two groups' natives exist. A replay VM enables
/// the same groups, in the same place, so its object ids match the recording's.
const playground_groups: mahina.system.Groups = .{ .clock = true, .random = true };

/// The program's other files, as `mahina_run` received them: the host system
/// (only `readFile`, doc 65 §5.2) the VM reads `require`/`loadfile`/`dofile`
/// through. Paths are stored normalized; `text` borrows the caller's blob.
const FileSet = struct {
    files: []const File,
    /// Scratch for normalizing a looked-up path (a longer path is not found).
    scratch: [mahina.relpath.max_len]u8 = undefined,

    const File = struct { path: []const u8, text: []const u8 };

    fn read(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *FileSet = @ptrCast(@alignCast(ctx));
        const want = mahina.relpath.normalize(&self.scratch, path) orelse return null;
        for (self.files) |f| if (std.mem.eql(u8, f.path, want)) return f.text;
        return null;
    }

    const vtable: mahina.system.HostSystem.VTable = .{ .readFile = &FileSet.read };

    fn system(self: *FileSet) mahina.system.HostSystem {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

/// Decode the `files` blob (see the file header) into `FileSet.File`s whose
/// paths are normalized into `paths` (owned by the caller, like the returned
/// slice) and whose texts borrow `blob`. A path that doesn't normalize
/// (absolute, escapes the root, or too long) is dropped: nothing could read
/// it. Any length that overruns the blob is `Malformed`.
fn parseFiles(blob: []const u8, paths: *std.ArrayList(u8)) ![]FileSet.File {
    if (blob.len == 0) return &[_]FileSet.File{};
    if (blob.len < 4) return error.Malformed;
    const count = std.mem.readInt(u32, blob[0..4], .little);
    var files: std.ArrayList(FileSet.File) = .empty;
    errdefer files.deinit(gpa);
    // Path bytes go into `paths` first and are sliced once it stops growing,
    // so a regrow can't leave a stale slice behind.
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(gpa);
    var off: usize = 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const path = try takeField(blob, &off);
        const text = try takeField(blob, &off);
        var scratch: [mahina.relpath.max_len]u8 = undefined;
        const norm = mahina.relpath.normalize(&scratch, path) orelse continue;
        try paths.appendSlice(gpa, norm);
        try ends.append(gpa, paths.items.len);
        try files.append(gpa, .{ .path = &.{}, .text = text });
    }
    var start: usize = 0;
    for (files.items, ends.items) |*f, end| {
        f.path = paths.items[start..end];
        start = end;
    }
    return files.toOwnedSlice(gpa);
}

/// Read one `{ u32 len, [len]u8 }` field of a blob at `off.*`, advancing it.
fn takeField(blob: []const u8, off: *usize) ![]const u8 {
    if (off.* + 4 > blob.len) return error.Malformed;
    const len = std.mem.readInt(u32, blob[off.*..][0..4], .little);
    off.* += 4;
    if (len > blob.len - off.*) return error.Malformed;
    const field = blob[off.* .. off.* + len];
    off.* += len;
    return field;
}

fn run(res: *Result, source: []const u8, args_blob: []const u8, files_blob: []const u8) !void {
    // The lexer wants a NUL-terminated `[:0]const u8`. Copy the borrowed source
    // into an owned, sentinel-terminated buffer.
    const src0 = try gpa.allocSentinel(u8, source.len, 0);
    defer gpa.free(src0);
    @memcpy(src0, source);

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();

    // --- parse ---
    var tree = mahina.parser.parse(gpa, src0, &diags) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer tree.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }

    // The VM owns the heap string constants are interned into; bring it up
    // before compiling.
    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();

    // Capture program output into an in-memory sink — there is no host stdout.
    var out_buf: [64 * 1024]u8 = undefined;
    var sink = mahina.io.Writer.fixed(&out_buf);
    vm.out = &sink;

    // Mirror the native `--emit-traces --emit-keyframe --emit-effects` run:
    // trace recording + execution on, effect recording on, clock injected.
    vm.trace.config.enabled = true;
    vm.trace.config.execute = true;
    vm.trace.config.optimize = true;
    // Record a per-trace execution log for the visualizer's iteration animation
    // (every entry/exit-ramp, capped detail). Off the JIT fast path; this is the
    // instrumented playground run.
    vm.trace.config.record_exec_log = true;
    // JIT execution-coverage accounting for the coverage view (native-vs-tier-0
    // split + per-anchor). Always on in the playground — the timing-purity concern
    // that keeps it opt-in on the CLI doesn't apply here (this run is already fully
    // instrumented). Time attribution is n/a in wasm (no rdtsc), so the artifact
    // carries iteration counts only.
    vm.trace.config.coverage = true;
    vm.effect_mode = .record;
    vm.setClockSource(.{ .ctx = &clock_ctx, .nowNs = &wasmClockNs });
    vm.random_seed_source = .{ .ctx = &rng_ctx, .seed = &wasmRandomSeed };
    try vm.enableSystem(playground_groups);
    // Doc 73 §7.6: `aio.sleep` on a virtual clock (no threads here).
    var virtual_aio = mahina.aio_virtual.VirtualAio.init(gpa);
    defer virtual_aio.deinit();
    try vm.enableAio(virtual_aio.host());
    // The program's other files: `require`/`loadfile`/`dofile` read them as
    // `file_read` effects, exactly as the CLI reads the disk.
    var file_paths: std.ArrayList(u8) = .empty;
    defer file_paths.deinit(gpa);
    const files = try parseFiles(files_blob, &file_paths);
    defer gpa.free(files);
    var file_set = FileSet{ .files = files };
    vm.system = file_set.system();

    const argv = try parseArgv(args_blob);
    defer gpa.free(argv);

    // --- compile --- (pass builtin globals so the unknown-global lint doesn't
    // flag `print`/`clock`).
    var chunk = mahina.compiler.compileWithOptions(gpa, vm.heap, src0, tree.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
        .chunk_name = chunkName(argv),
    }) catch {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    };
    defer chunk.deinit();
    if (diags.hasErrors()) {
        res.status = 1;
        res.diag = bufFromSlice(try renderDiagnostics(&diags));
        return;
    }

    // Fill the global `arg` table from the host-supplied argv (load-time input,
    // like the CLI at main.zig:350 — the exec core never reads it mid-run, so
    // determinism holds). `argv[0]` is the script name, `argv[1..]` the user args;
    // a program reads its workload from `arg[1]` etc. Empty blob → arg stays the
    // empty table `installBaseLib` created.
    if (argv.len > 0) try vm.populateArgs(argv);

    // --- run --- (bracket the VM execution alone with the host clock for an
    // execute-only timing; parse/compile above and serialization below are
    // excluded. The same `host_now_ns` import backs `clock()`, but these reads are
    // pure measurement — not recorded as effects.)
    const exec_t0 = host_now_ns();
    const run_outcome = vm.run(chunk.proto);
    res.exec_ns = @intCast(host_now_ns() - exec_t0);
    _ = run_outcome catch |err| {
        res.status = 1;
        // Located, Lua-style message from the un-popped faulting frame. The
        // message is freshly `gpa`-allocated by `describeFault`, so hand its
        // ownership straight to the Result (freed by `mahina_free_result`).
        const fault = try vm.describeFault(err, gpa);
        res.diag = bufFromSlice(@constCast(fault.message));
        res.error_proto_id = fault.proto_id;
        res.error_line = fault.line;
        res.error_start = fault.start;
        res.error_end = fault.end;
        // Serialize the full call chain (including a lone frame) into an owned
        // blob; the FaultFrame slice is gpa-owned scratch (names point into the
        // proto, not gpa) — free it once copied. The UI decides when to show it.
        res.backtrace = bufFromSlice(try encodeBacktrace(fault.frames));
        gpa.free(fault.frames);
        // Still hand back whatever was printed before the fault.
        res.stdout = bufFromSlice(try gpa.dupe(u8, sink.buffered()));
        // The error may be in a loaded file: name every chunk's file.
        buildChunks(res, chunk.proto, &vm);
        return;
    };

    // --- collect artifacts (all owned []u8, mirroring the emit* helpers) ---
    res.stdout = bufFromSlice(try gpa.dupe(u8, sink.buffered()));
    res.keyframe = bufFromSlice(try mahina.keyframeser.encodeSnapshot(gpa, &vm));
    const encoded_effects = try mahina.effectser.encodeFile(gpa, vm.effect_log);
    res.effects = bufFromSlice(encoded_effects);
    res.trace = bufFromSlice(try vm.trace.encodeTraceFile(gpa));
    res.exec_log = bufFromSlice(try mahina.execlogser.encodeFile(gpa, vm.trace.exec_logs.items));
    res.coverage = bufFromSlice(try mahina.coverageser.encodeState(gpa, &vm.trace));
    res.status = 0;

    // Build the step-debugger index from the just-recorded effect log. This is a
    // *separate* pure-tier-0 pass (no trace execution) so the main run's trace
    // artifact above is untouched — and so every loop iteration is its own step
    // (a hot-traced run would batch iterations and skip them). Best-effort: a
    // failure here just leaves `safepoint_count == 0` (no replay offered); the
    // run itself already succeeded. The proto is immutable, so re-running it on a
    // fresh VM is sound. The input is the encoded effect log, as `mahina_replay`
    // gets it: decoding re-interns its strings (a `file_read` result, `getenv`)
    // into the index VM's own heap, where the run VM's values don't belong.
    buildReplayIndex(res, chunk.proto, encoded_effects);

    // Disassemble every proto once for the step-replay bytecode view. The proto
    // tree is static and its ids are stable across compiles (deterministic
    // `assignProtoIds`), so the disassembly the record run emits here aligns with
    // the cursor (`proto_id`/`pc`) a replay step reports. Best-effort.
    buildDisasm(res, chunk.proto, &vm);
    buildChunks(res, chunk.proto, &vm);
}

/// Populate `res.chunks`: which file every proto id is in. Best-effort — on
/// failure the UI can't name loaded files, and treats every location as the
/// program's own. Layout (little-endian):
///   u32 chunk_count
///   per chunk:
///     u32 first_proto_id, u32 proto_count   the ids `[first, first+count)`
///     u32 name_len, [name_len]u8 name        the chunk name: the path
///                                            `require`/`loadfile`/`dofile`
///                                            read, else `load`'s chunkname
///                                            (empty for entry 0)
///     u32 source_len, [source_len]u8 source  the text it was compiled from
///                                            (empty for entry 0: the caller
///                                            has the program's own source)
fn buildChunks(res: *Result, root: *const mahina.bytecode.Proto, vm: *const mahina.interp.Vm) void {
    res.chunks = bufFromSlice(buildChunksBlob(root, vm) catch return);
}

fn buildChunksBlob(root: *const mahina.bytecode.Proto, vm: *const mahina.interp.Vm) ![]u8 {
    var protos: std.ArrayList(*const mahina.bytecode.Proto) = .empty;
    defer protos.deinit(gpa);
    try collectProtos(&protos, root);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try appendU32(&buf, @intCast(1 + vm.loaded_chunks.items.len));
    try appendU32(&buf, root.id);
    try appendU32(&buf, @intCast(protos.items.len));
    try appendU32(&buf, 0);
    try appendU32(&buf, 0);
    for (vm.loaded_chunks.items) |lc| {
        try appendU32(&buf, lc.chunk.proto.id);
        try appendU32(&buf, lc.chunk.proto_count);
        try appendU32(&buf, @intCast(lc.chunk.proto.name.len));
        try buf.appendSlice(gpa, lc.chunk.proto.name);
        try appendU32(&buf, @intCast(lc.source.len));
        try buf.appendSlice(gpa, lc.source);
    }
    return buf.toOwnedSlice(gpa);
}

/// The maximum number of safepoints the replay index records (and the ceiling
/// `mahina_replay` clamps `stop_after` to). Bounds the index blob and the per-step
/// re-execution cost for a very long (but finite) program: stepping is limited to
/// the first `safepoint_cap` steps, surfaced via `Result.safepoint_capped` rather
/// than silently truncated. ~1M steps ⇒ a ~4 MiB line blob, the practical ceiling
/// for an in-browser scrubber.
const safepoint_cap: u64 = 1_000_000;

/// Populate `res.safepoint_count` / `safepoint_capped` / `safepoint_lines` by
/// replaying the encoded effect log `eff_bytes` through a fresh pure-tier-0 VM
/// with the safepoint-line recorder on. Best-effort — swallows errors (the
/// replay affordance is simply absent on failure).
fn buildReplayIndex(res: *Result, proto: *const mahina.bytecode.Proto, eff_bytes: []const u8) void {
    buildReplayIndexInner(res, proto, eff_bytes) catch {};
}

fn buildReplayIndexInner(res: *Result, proto: *const mahina.bytecode.Proto, eff_bytes: []const u8) !void {
    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(playground_groups);
    try vm.enableAio(null);

    // stdout is irrelevant to the index; a throwaway sink (same size as the run
    // sink, so an over-printing program fails here identically rather than diverging).
    var out_buf: [64 * 1024]u8 = undefined;
    var sink = mahina.io.Writer.fixed(&out_buf);
    vm.out = &sink;

    vm.effect_mode = .replay;
    if (eff_bytes.len > 0) {
        try mahina.effectser.decodeInto(vm.effect_log, vm.gpa, eff_bytes);
    }
    vm.setRecordSafepointLines(true);
    // Arm a suspend at the cap: if the program needs more safepoints than the cap,
    // we stop there (capped) instead of building an unbounded index. A cap that
    // falls inside nested code is deferred until it returns (doc 68 §8), so the
    // index itself is limited to the cap as well.
    vm.setSuspendCtl(.{ .after_safepoints = safepoint_cap, .index_limit = @intCast(safepoint_cap) });

    const outcome = try vm.start(proto);
    res.safepoint_capped = if (outcome == .suspended) 1 else 0;
    res.safepoint_count = @intCast(vm.safepoint_lines.items.len);
    res.safepoint_lines = bufFromSlice(try encodeSafepointLines(vm.safepoint_lines.items));
}

/// Serialize the safepoint line index as flat little-endian `{u32 proto_id,
/// u32 line, u32 flags}` triples; flags bit 0 is `stoppable`. Empty → empty.
fn encodeSafepointLines(points: []const mahina.interp.Vm.SafepointLine) ![]u8 {
    if (points.len == 0) return &[_]u8{};
    const bytes = try gpa.alloc(u8, points.len * 12);
    for (points, 0..) |sp, i| {
        std.mem.writeInt(u32, bytes[i * 12 ..][0..4], sp.proto_id, .little);
        std.mem.writeInt(u32, bytes[i * 12 + 4 ..][0..4], sp.line, .little);
        std.mem.writeInt(u32, bytes[i * 12 + 8 ..][0..4], @intFromBool(sp.stoppable), .little);
    }
    return bytes;
}

/// Populate `res.disasm` with a static disassembly of every proto the run
/// compiled: the program's tree, then each loaded chunk's (the bytecode the
/// step-replay panel renders, and how the UI maps a `(proto_id, pc)` to a
/// line). Best-effort — swallows errors (the bytecode view is simply absent on
/// failure; the run already succeeded).
fn buildDisasm(res: *Result, root: *const mahina.bytecode.Proto, vm: *const mahina.interp.Vm) void {
    res.disasm = bufFromSlice(buildDisasmBlob(root, vm) catch return);
}

/// Encode the proto tree as a self-describing little-endian blob:
///   u32 proto_count
///   per proto:
///     u32 id
///     u32 name_len, [name_len]u8 name
///     u16 num_params, u16 num_registers
///     u32 instr_count
///     per instruction:
///       u32 line          1-based source line (0 if no span)
///       u32 text_len, [text_len]u8 text   (rendered via bytecode.writeInstr)
/// Protos are emitted in pre-order (root first, then children) per chunk, the
/// program's chunk first — matching the id assignment order — but consumers
/// index by `id`, not position.
fn buildDisasmBlob(root: *const mahina.bytecode.Proto, vm: *const mahina.interp.Vm) ![]u8 {
    var protos: std.ArrayList(*const mahina.bytecode.Proto) = .empty;
    defer protos.deinit(gpa);
    try collectProtos(&protos, root);
    for (vm.loaded_chunks.items) |lc| try collectProtos(&protos, lc.chunk.proto);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try appendU32(&buf, @intCast(protos.items.len));
    for (protos.items) |proto| {
        try appendU32(&buf, proto.id);
        try appendU32(&buf, @intCast(proto.name.len));
        try buf.appendSlice(gpa, proto.name);
        try appendU16(&buf, proto.num_params);
        try appendU16(&buf, proto.num_registers);
        try appendU32(&buf, @intCast(proto.code.len));
        for (proto.code, 0..) |instr, i| {
            const line: u32 = if (i < proto.spans.len) proto.spans[i].line else 0;
            try appendU32(&buf, line);

            // Render this one instruction into a scratch buffer (instructions are
            // short and fixed-width; 128 bytes is comfortably enough).
            var instr_buf: [128]u8 = undefined;
            var w = mahina.io.Writer.fixed(&instr_buf);
            try mahina.bytecode.writeInstr(&w, instr);
            const text = w.buffered();
            try appendU32(&buf, @intCast(text.len));
            try buf.appendSlice(gpa, text);
        }
    }
    return buf.toOwnedSlice(gpa);
}

/// Pre-order collect a proto and all its nested protos into `out`.
fn collectProtos(out: *std.ArrayList(*const mahina.bytecode.Proto), proto: *const mahina.bytecode.Proto) !void {
    try out.append(gpa, proto);
    for (proto.protos) |child| try collectProtos(out, child);
}

/// Parse + compile only (no execution), collecting every diagnostic — errors and
/// warnings alike — into `res.diags`. Mirrors `run()`'s parse→Vm.init→compile
/// prefix; it deliberately stops before `vm.run`. A parse/compile *failure*
/// (returned error from the frontend) is not itself a diagnostic source here —
/// the frontend records the reason into `diags` first, which we then surface.
fn check(res: *CheckResult, source: []const u8) !void {
    // The same frontend path as the language server (doc 74 §6): parse with
    // recovery, resolve, check every statement. Nothing is run or assembled.
    var an = mahina.lsp.analysis.analyse(gpa, source, &mahina.interp.builtin_global_names, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // `.{}` never abandons; an unparseable document has no usable tree
        // and its diagnostics are lost with it.
        error.Abandoned, error.Unparseable => {
            res.status = 1;
            return;
        },
    };
    defer an.deinit();

    res.diags = try collectDiags(an.diagnostics);
    var has_errors = false;
    for (an.diagnostics) |d| {
        if (d.severity == .@"error") has_errors = true;
    }
    res.status = if (has_errors or an.incomplete) 1 else 0;
}

/// Flatten a `Diagnostics` list into an owned `[]Diag` (each `msg` duped). The
/// returned `Buf.len` is the record *count*. On any allocation failure, frees
/// what was built so far and propagates the error.
fn collectDiags(items: []const mahina.diag.Diagnostic) !Buf {
    if (items.len == 0) return .{};

    const out = try gpa.alloc(Diag, items.len);
    errdefer gpa.free(out);

    var filled: usize = 0;
    errdefer for (out[0..filled]) |d| freeBuf(d.msg);

    for (items, 0..) |d, i| {
        const msg = try gpa.dupe(u8, d.message);
        out[i] = .{
            .severity = @intFromEnum(d.severity),
            .start = d.start,
            .end = d.end,
            .line = d.line,
            .msg = bufFromSlice(msg),
        };
        filled = i + 1;
    }

    return .{ .ptr = @intCast(@intFromPtr(out.ptr)), .len = @intCast(out.len) };
}

/// Render every recorded diagnostic into one owned utf8 buffer (one per line,
/// `line: severity: message`). Mirrors `main.zig`'s `reportDiagnostics` but to a
/// string instead of stderr.
fn renderDiagnostics(diags: *const Diagnostics) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (diags.list.items) |d| {
        const line = try std.fmt.allocPrint(gpa, "{d}: {s}: {s}\n", .{ d.line, @tagName(d.severity), d.message });
        defer gpa.free(line);
        try buf.appendSlice(gpa, line);
    }
    return buf.toOwnedSlice(gpa);
}

/// Serialize a runtime-error backtrace into a self-describing little-endian blob
/// for JS: `u32 frame_count`, then per frame (deepest-first)
/// `{ u32 proto_id, u32 line, u32 start, u32 end, u32 thread, u32 flags,
/// u32 name_len, [name_len]u8 name }` (`proto_id` names the frame's file, see
/// `Result.chunks`; `thread` is the `GcHeader.id` of the coroutine whose
/// stack the frame is on, 0 for the main stack; `flags` bit 0 marks a
/// native-body coroutine's frame, a C level with no location, whose `name`
/// is `module.name`). Empty chain → empty slice (a null `Buf`).
fn encodeBacktrace(frames: []const mahina.interp.FaultFrame) ![]u8 {
    if (frames.len == 0) return &[_]u8{};
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try appendFrames(&buf, frames);
    return buf.toOwnedSlice(gpa);
}

fn appendFrames(buf: *std.ArrayList(u8), frames: []const mahina.interp.FaultFrame) !void {
    try appendU32(buf, @intCast(frames.len));
    for (frames) |f| {
        try appendU32(buf, f.proto_id);
        try appendU32(buf, f.line);
        try appendU32(buf, f.start);
        try appendU32(buf, f.end);
        try appendU32(buf, f.thread);
        try appendU32(buf, @intFromBool(f.native));
        try appendU32(buf, @intCast(f.module.len + f.dot().len + f.name.len));
        try buf.appendSlice(gpa, f.module);
        try buf.appendSlice(gpa, f.dot());
        try buf.appendSlice(gpa, f.name);
    }
}

/// Serialize the suspended coroutines (`Vm.suspendedCoroutines`) for JS:
/// `u32 count`, then per coroutine `{ u32 id, u32 started, frames }`, the
/// frames as `encodeBacktrace` writes them (count first). None → empty.
fn encodeCoroutines(cos: []const mahina.interp.SuspendedCoroutine) ![]u8 {
    if (cos.len == 0) return &[_]u8{};
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try appendU32(&buf, @intCast(cos.len));
    for (cos) |c| {
        try appendU32(&buf, c.id);
        try appendU32(&buf, @intFromBool(c.started));
        try appendFrames(&buf, c.frames);
    }
    return buf.toOwnedSlice(gpa);
}

/// Doc 86 §4: serialize the locals of `proto` visible at `pc` for JS:
/// `u32 count`, then per local `{ u32 kind, u32 reg, u32 name_len,
/// [name_len]u8 name, u32 text_len, [text_len]u8 text }`. `kind` 0 is a
/// register local (`reg` is frame-relative; `text` empty), 1 a folded
/// `<const>` (`text` is its literal's source; `reg` 0). Of two visible
/// locals with one name only the inner one is in scope, so only it is
/// written. `src` is the source of `proto`'s chunk, or empty when it is not
/// at hand (a literal's text is then empty). None → empty.
fn encodeLocals(proto: *const mahina.bytecode.Proto, pc: u32, src: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var count: u32 = 0;
    try appendU32(&buf, 0); // patched below
    for (proto.locals, 0..) |lv, i| {
        if (!lv.visibleAt(pc)) continue;
        const shadowed = for (proto.locals[i + 1 ..]) |later| {
            if (later.visibleAt(pc) and std.mem.eql(u8, later.name, lv.name)) break true;
        } else false;
        if (shadowed) continue;
        switch (lv.loc) {
            .reg => |r| {
                try appendU32(&buf, 0);
                try appendU32(&buf, r);
            },
            .literal => {
                try appendU32(&buf, 1);
                try appendU32(&buf, 0);
            },
        }
        try appendU32(&buf, @intCast(lv.name.len));
        try buf.appendSlice(gpa, lv.name);
        const text: []const u8 = switch (lv.loc) {
            .reg => "",
            .literal => |s| if (s.end <= src.len and s.start <= s.end) src[s.start..s.end] else "",
        };
        try appendU32(&buf, @intCast(text.len));
        try buf.appendSlice(gpa, text);
        count += 1;
    }
    if (count == 0) {
        buf.deinit(gpa);
        return &[_]u8{};
    }
    std.mem.writeInt(u32, buf.items[0..4], count, .little);
    return buf.toOwnedSlice(gpa);
}

fn appendU32(buf: *std.ArrayList(u8), v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}

fn appendU16(buf: *std.ArrayList(u8), v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}

// ---- language server (doc 74) ---------------------------------------------
//
// The sans-IO LSP core behind a message-body API: no `Content-Length` framing
// (the worker's `postMessage` already delimits), no threads, no clock of its
// own. JS owns the debounce timer: after every `send`/`tick` it asks
// `mahina_lsp_next_deadline` and schedules a `mahina_lsp_tick`. One server per
// module instance; the worker is single-threaded, so `$/cancelRequest` is
// handled in arrival order and the default no-cancellation hooks apply.

const lsp_server = mahina.lsp.server;

/// The one language server of this module instance, and the messages its last
/// call produced (valid until the next `send`/`tick`/`close`).
var lsp_state: ?struct {
    server: lsp_server.Server,
    out: lsp_server.Outbox,
} = null;

/// Milliseconds from JS (a `number`, `performance.now()`), as the core's clock.
fn lspClock(now_ms: f64) u64 {
    if (!(now_ms > 0)) return 0; // also catches NaN
    return @intFromFloat(@min(now_ms, 9.0e15));
}

/// Start a fresh server, dropping any previous one. 0 on success, 1 on OOM.
export fn mahina_lsp_open() u32 {
    mahina_lsp_close();
    lsp_state = .{
        .server = lsp_server.Server.init(gpa, .{}),
        .out = lsp_server.Outbox.init(gpa),
    };
    lsp_state.?.server.known_globals = &mahina.interp.builtin_global_names;
    return 0;
}

export fn mahina_lsp_close() void {
    if (lsp_state) |*s| {
        s.server.deinit();
        s.out.deinit();
        lsp_state = null;
    }
}

/// How many messages the last call left; `lsp_failed` when it ran out of memory.
const lsp_failed: u32 = 0xFFFF_FFFF;

fn lspCount() u32 {
    return @intCast(lsp_state.?.out.messages().len);
}

/// Feed one message body (`[ptr, ptr+len)`, still owned by JS) at host time
/// `now_ms`. Returns the number of messages to send back, read with
/// `mahina_lsp_message_ptr/len`; `lsp_failed` if no server is open or memory ran out.
export fn mahina_lsp_send(ptr: u32, len: u32, now_ms: f64) u32 {
    const s = if (lsp_state) |*s| s else return lsp_failed;
    s.out.reset();
    const body: []const u8 = if (len == 0) &.{} else @as([*]const u8, @ptrFromInt(@as(usize, ptr)))[0..len];
    s.server.handle(lspClock(now_ms), body, &s.out) catch return lsp_failed;
    return lspCount();
}

/// Run what is due at `now_ms` (the debounce timers). Same return as `send`.
export fn mahina_lsp_tick(now_ms: f64) u32 {
    const s = if (lsp_state) |*s| s else return lsp_failed;
    s.out.reset();
    s.server.tick(lspClock(now_ms), &s.out) catch return lsp_failed;
    return lspCount();
}

/// When JS should next call `mahina_lsp_tick`, in its own clock; -1 if nothing waits.
export fn mahina_lsp_next_deadline() f64 {
    const s = if (lsp_state) |*s| s else return -1;
    const due = s.server.nextDeadline() orelse return -1;
    return @floatFromInt(due);
}

export fn mahina_lsp_message_ptr(i: u32) u32 {
    const s = if (lsp_state) |*s| s else return 0;
    const m = s.out.messages();
    if (i >= m.len) return 0;
    return @intCast(@intFromPtr(m[i].ptr));
}

export fn mahina_lsp_message_len(i: u32) u32 {
    const s = if (lsp_state) |*s| s else return 0;
    const m = s.out.messages();
    if (i >= m.len) return 0;
    return @intCast(m[i].len);
}

/// 1 once the client has sent `exit`.
export fn mahina_lsp_is_done() u32 {
    const s = if (lsp_state) |*s| s else return 1;
    return @intFromBool(s.server.isDone());
}
