//! Tests for `proc.run` (doc 75): the options, the result and failure tables,
//! and the record/replay contract (a replay builds the same results and
//! raises the same errors without ever starting a program). `FakeHost`
//! (`interp_testutil.zig`) answers with a scripted result; the real spawn
//! backend is tested in `proc_host.zig` and `host_system.zig`.

const std = @import("std");
const interp = @import("interp.zig");
const io = @import("io.zig");
const system = @import("system.zig");
const effectser = @import("effectser.zig");
const keyframeser = @import("keyframeser.zig");
const parser = @import("parser.zig");
const compiler = @import("compiler.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const aio_host = @import("aio_host.zig");
const host_system = @import("host_system.zig");
const proc_host = @import("proc_host.zig");
const testing = std.testing;

const Vm = interp.Vm;
const EffectMode = interp.EffectMode;
const util = @import("interp_testutil.zig");
const FakeHost = util.FakeHost;
const compileRun = util.compileRun;

/// Scripted `AsyncHost` for background `proc.spawn`/`proc.spawn_pipe` unit
/// tests: records spawn/kill/poll/next activity and returns encoded `ProcDone`
/// completions cleanly without spawning real OS processes.
const FakeProcAio = struct {
    gpa: std.mem.Allocator,
    spawn_result: system.ProcSpawned = .{ .job = .{ .pid = 4242 } },
    /// Per-spawn completion outcomes (last repeats).
    done_results: []const system.ProcDone = &.{},
    done_index: usize = 0,
    /// Number of `tryNext` calls that return `null` before delivering ready
    /// completions (for testing `job:poll()` returning `nil` while running).
    poll_nulls_remaining: usize = 0,
    kill_result: system.ProcKill = .sent,
    kill_signal: [16]u8 = undefined,
    kill_signal_len: usize = 0,
    kill_calls: usize = 0,
    spawn_calls: usize = 0,
    next_calls: usize = 0,
    try_next_calls: usize = 0,
    last_stdout: system.ProcOut = .capture,
    last_stderr: system.ProcOut = .capture,
    last_stages: usize = 0,
    last_timeout_ns: ?u64 = null,
    last_max_bytes: usize = 0,
    /// Queued encoded job completions waiting to be popped by `tryNext`/`next`.
    queue: std.ArrayList(Entry) = .empty,
    /// Keeps the last returned `bytes` slice alive until the next pop/deinit.
    last_buf: ?[]u8 = null,

    const Entry = struct {
        id: system.AsyncHost.OpId,
        buf: []u8,
    };

    fn init(gpa: std.mem.Allocator) FakeProcAio {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FakeProcAio) void {
        for (self.queue.items) |e| self.gpa.free(e.buf);
        self.queue.deinit(self.gpa);
        if (self.last_buf) |b| self.gpa.free(b);
    }

    fn host(self: *FakeProcAio) system.AsyncHost {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: system.AsyncHost.VTable = .{
        .start = &startFn,
        .next = &nextFn,
        .tryNext = &tryNextFn,
        .cancel = &cancelFn,
        .procSpawn = &procSpawnFn,
        .procKill = &procKillFn,
    };

    fn startFn(_: *anyopaque, _: system.AsyncHost.OpId, _: system.AsyncHost.Request) bool {
        return true;
    }

    fn cancelFn(_: *anyopaque, _: system.AsyncHost.OpId) void {}

    fn procSpawnFn(ctx: *anyopaque, id: system.AsyncHost.OpId, req: system.ProcRequest) system.ProcSpawned {
        const self: *FakeProcAio = @ptrCast(@alignCast(ctx));
        self.spawn_calls += 1;
        self.last_stdout = req.stdout;
        self.last_stderr = req.stderr;
        self.last_stages = req.stages.len;
        self.last_timeout_ns = req.timeout_ns;
        self.last_max_bytes = req.max_bytes;
        switch (self.spawn_result) {
            .fail => |f| return .{ .fail = f },
            .job => |j| {
                if (self.done_results.len > 0) {
                    const idx = @min(self.done_index, self.done_results.len - 1);
                    self.done_index += 1;
                    var encoded: std.ArrayList(u8) = .empty;
                    system.encodeProcDone(self.gpa, self.done_results[idx], &encoded) catch return .{ .fail = .{ .class = .other } };
                    const owned = encoded.toOwnedSlice(self.gpa) catch {
                        encoded.deinit(self.gpa);
                        return .{ .fail = .{ .class = .other } };
                    };
                    self.queue.append(self.gpa, .{ .id = id, .buf = owned }) catch {
                        self.gpa.free(owned);
                        return .{ .fail = .{ .class = .other } };
                    };
                }
                return .{ .job = j };
            },
        }
    }

    fn procKillFn(ctx: *anyopaque, _: system.AsyncHost.OpId, signal: []const u8) system.ProcKill {
        const self: *FakeProcAio = @ptrCast(@alignCast(ctx));
        self.kill_calls += 1;
        self.kill_signal_len = @min(signal.len, self.kill_signal.len);
        @memcpy(self.kill_signal[0..self.kill_signal_len], signal[0..self.kill_signal_len]);
        return self.kill_result;
    }

    fn tryNextFn(ctx: *anyopaque) ?system.AsyncHost.Completion {
        const self: *FakeProcAio = @ptrCast(@alignCast(ctx));
        self.try_next_calls += 1;
        if (self.poll_nulls_remaining > 0) {
            self.poll_nulls_remaining -= 1;
            return null;
        }
        if (self.queue.items.len == 0) return null;
        if (self.last_buf) |b| self.gpa.free(b);
        const e = self.queue.orderedRemove(0);
        self.last_buf = e.buf;
        return .{ .id = e.id, .outcome = .{ .bytes = e.buf } };
    }

    fn nextFn(ctx: *anyopaque) system.AsyncHost.Completion {
        const self: *FakeProcAio = @ptrCast(@alignCast(ctx));
        self.next_calls += 1;
        if (self.last_buf) |b| self.gpa.free(b);
        const e = self.queue.orderedRemove(0);
        self.last_buf = e.buf;
        return .{ .id = e.id, .outcome = .{ .bytes = e.buf } };
    }
};

const Run = struct {
    out: []u8,
    log: []u8,

    fn deinit(self: Run, gpa: std.mem.Allocator) void {
        gpa.free(self.out);
        gpa.free(self.log);
    }
};

const RunOpts = struct {
    host: ?*FakeHost = null,
    aio: ?system.AsyncHost = null,
    install_aio: bool = false,
    mode: EffectMode = .off,
    log: []const u8 = "",
    limit: ?usize = null,
    groups: system.Groups = .{ .proc = true },
    stress: bool = false,
};

fn run(gpa: std.mem.Allocator, opts: RunOpts, source: [:0]const u8) !Run {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var out_buf: [8192]u8 = undefined;
    var out = io.Writer.fixed(&out_buf);
    vm.out = &out;
    try vm.enableSystem(opts.groups);
    if (opts.host) |h| vm.system = h.system();
    if (opts.aio != null or opts.install_aio) try vm.enableAio(opts.aio);
    if (opts.limit) |l| vm.effect_log_limit = l;
    if (opts.stress) vm.heap.setGcStress(true);
    if (opts.mode == .replay) try effectser.decodeInto(vm.effect_log, gpa, opts.log);
    vm.effect_mode = opts.mode;
    try compileRun(gpa, &vm, source);
    if (opts.mode == .replay) try testing.expectEqual(vm.effect_log.entries.items.len, vm.effect_cursor);
    return .{
        .out = try gpa.dupe(u8, out.buffered()),
        .log = if (opts.mode == .record) try effectser.encodeFile(gpa, vm.effect_log) else try gpa.dupe(u8, ""),
    };
}

/// Record against `fake_aio`, replay with no host at all: same output and zero
/// host calls on replay.
fn recordReplayAio(fake_aio: *FakeProcAio, source: [:0]const u8) !Run {
    const gpa = testing.allocator;
    const rec = try run(gpa, .{ .aio = fake_aio.host(), .mode = .record }, source);
    errdefer rec.deinit(gpa);
    const spawns = fake_aio.spawn_calls;
    const kills = fake_aio.kill_calls;
    const rep = try run(gpa, .{ .install_aio = true, .mode = .replay, .log = rec.log }, source);
    defer rep.deinit(gpa);
    try testing.expectEqualStrings(rec.out, rep.out);
    try testing.expectEqual(spawns, fake_aio.spawn_calls);
    try testing.expectEqual(kills, fake_aio.kill_calls);
    return rec;
}

/// Record against `host`, replay with no host: same output, and the replay
/// must not start anything.
fn recordReplay(host: *FakeHost, source: [:0]const u8) !Run {
    const gpa = testing.allocator;
    const rec = try run(gpa, .{ .host = host, .mode = .record }, source);
    errdefer rec.deinit(gpa);
    const calls = host.calls;
    const rep = try run(gpa, .{ .mode = .replay, .log = rec.log }, source);
    defer rep.deinit(gpa);
    try testing.expectEqualStrings(rec.out, rep.out);
    try testing.expectEqual(calls, host.calls);
    return rec;
}

const stage_ok = [_]system.ProcStage{.{ .status = .{ .exited = 0 }, .stderr = "" }};
const stage_exit3 = [_]system.ProcStage{.{ .status = .{ .exited = 3 }, .stderr = "err" }};
const stage_segv = [_]system.ProcStage{.{ .status = .{ .signaled = "SIGSEGV" }, .stderr = "" }};
const stage_term = [_]system.ProcStage{.{ .status = .{ .signaled = "SIGTERM" }, .stderr = "" }};

const done_ok: system.ProcResult = .{ .done = .{ .stages = &stage_ok, .stdout = "hello\n", .timed_out = false, .truncated = false } };

test "[REQ-12.1] [REQ-17.3] proc: a finished program is a table of how it ended and what it wrote" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    const r = try recordReplay(&host,
        \\local r = proc.run({"echo", "hello"})
        \\print(r.ok, r.code, r.signal, string.decode(r.stdout), #r.stderr, r.truncated, r.timed_out)
        \\print(type(r.stdout), r.stdout[1], r.stdout[6])
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("true\t0\tnil\thello\n\t0\tfalse\tfalse\nbytes\t104\t10\n", r.out);
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
    try testing.expectEqual(@as(usize, 2), host.proc_argc);
}

test "[REQ-12.2] proc: each call hands back fresh byte arrays" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    const r = try recordReplay(&host,
        \\local a = proc.run({"x"})
        \\a.stdout[1] = 0
        \\print(proc.run({"x"}).stdout[1])
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("104\n", r.out);
}

test "[REQ-13.1] [REQ-13.3] proc: a failed exit raises a table that reads as a message" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &stage_exit3, .stdout = "out", .timed_out = false, .truncated = false } };
    const r = try recordReplay(&host,
        \\local ok, e = pcall(proc.run, {"tool", "arg"})
        \\print(ok, type(e), e.kind, e.code, e.program, string.decode(e.stdout), string.decode(e.stderr), e.ok)
        \\print(tostring(e))
        \\local r = proc.run({"tool", check = false})
        \\print(r.ok, r.code, r.kind)
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "false\ttable\texit\t3\ttool\tout\terr\tfalse\n" ++
            "command 'tool' exited with status 3\n" ++
            "false\t3\tnil\n",
        r.out,
    );
}

test "[REQ-13.2] [REQ-13.3] proc: a signal and a timeout are results too, and raise by default" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &stage_segv, .stdout = "", .timed_out = false, .truncated = false } };
    const sig = try recordReplay(&host,
        \\local r = proc.run({"x", check = false})
        \\print(r.ok, r.code, r.signal, r.timed_out)
        \\local ok, e = pcall(proc.run, {"x"})
        \\print(e.kind, e.signal, tostring(e))
    );
    defer sig.deinit(testing.allocator);
    try testing.expectEqualStrings("false\tnil\tSIGSEGV\tfalse\nsignal\tSIGSEGV\tcommand 'x' was killed by SIGSEGV\n", sig.out);

    host.proc_result = .{ .done = .{ .stages = &stage_term, .stdout = "part", .timed_out = true, .truncated = true } };
    const t = try recordReplay(&host,
        \\local r = proc.run({"x", timeout = 2.5, check = false})
        \\print(r.ok, r.code, r.signal, r.timed_out, r.truncated, string.decode(r.stdout))
        \\local ok, e = pcall(proc.run, {"x", timeout = 2})
        \\print(e.kind, e.timed_out, tostring(e))
    );
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("false\tnil\tnil\ttrue\ttrue\tpart\ntimeout\ttrue\tcommand 'x' timed out after 2 seconds\n", t.out);
    try testing.expectEqual(@as(?u64, 2_000_000_000), host.proc_timeout_ns);
}

test "[REQ-16.2] proc: streams that are not captured are absent" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &stage_ok, .stdout = "", .timed_out = false, .truncated = false, .stdout_captured = false, .stderr_captured = false } };
    const r = try recordReplay(&host,
        \\local r = proc.run({"x", stdout = "null", stderr = "merge"})
        \\print(r.stdout, r.stderr)
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("nil\tnil\n", r.out);
    host.proc_result = .{ .done = .{ .stages = &stage_ok, .stdout = "", .timed_out = false, .truncated = false, .stderr_captured = false } };
    const s = try recordReplay(&host,
        \\local s = proc.run({"x", stderr = "null"})
        \\print(type(s.stdout), s.stderr)
    );
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("bytes\tnil\n", s.out);
}

test "[REQ-14.1] proc: a program that cannot be started raises, whatever check says, and replays the same" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .fail = .{ .class = .not_found } };
    const r = try recordReplay(&host,
        \\print(pcall(proc.run, {"nope"}))
        \\print(pcall(proc.run, {"nope", check = false}))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("false\tcannot run 'nope': not found\nfalse\tcannot run 'nope': not found\n", r.out);
}

test "[REQ-15.1] proc: options are checked, and a typo is an error rather than ignored" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    const r = try run(testing.allocator, .{ .host = &host },
        \\local function bad(t) local ok, e = pcall(proc.run, t) print(e) end
        \\bad({})
        \\bad({"x", chekc = false})
        \\bad({"x", stdout = "everything"})
        \\bad({"x", stderr = "merge2"})
        \\bad({"x", timeout = 0})
        \\bad({"x", max_bytes = -1})
        \\bad({"x", env = {A = 1}})
        \\bad({"x", env = {["A=B"] = "1"}})
        \\bad({"x", stdin = 7})
        \\bad({"x", check = "yes"})
        \\bad({"x", 5})
        \\bad(7)
    );
    defer r.deinit(testing.allocator);
    const expected =
        "bad argument #1 to 'proc.run' (no program: the table needs the program name at [1])\n" ++
        "bad argument #1 to 'proc.run' (unknown option 'chekc')\n" ++
        "bad argument #1 to 'proc.run' ('stdout' must be \"capture\", \"null\", \"inherit\", or {file = path}, got \"everything\")\n" ++
        "bad argument #1 to 'proc.run' ('stderr' must be \"capture\", \"null\", \"inherit\", \"merge\", or {file = path}, got \"merge2\")\n" ++
        "bad argument #1 to 'proc.run' ('timeout' must be a positive number of seconds)\n" ++
        "bad argument #1 to 'proc.run' ('max_bytes' must be a non-negative integer)\n" ++
        "bad argument #1 to 'proc.run' ('env.A' must be a string, got number)\n" ++
        "bad argument #1 to 'proc.run' ('env' has an invalid variable name 'A=B')\n" ++
        "bad argument #1 to 'proc.run' ('stdin' must be a string, bytes, {file = path} or {inherit = true}, got number)\n" ++
        "bad argument #1 to 'proc.run' ('check' must be a boolean)\n" ++
        "bad argument #1 to 'proc.run' (argv[2] must be a string, got number)\n" ++
        "bad argument #1 to 'proc.run' (table expected, got number)\n";
    // The call site prefixes each message; compare the tails.
    var got = std.mem.splitScalar(u8, r.out, '\n');
    var want = std.mem.splitScalar(u8, expected, '\n');
    while (want.next()) |w| {
        const g = got.next() orelse return error.TestExpectedEqual;
        try testing.expect(std.mem.endsWith(u8, g, w));
    }
    try testing.expectEqual(@as(usize, 0), host.proc_calls);
}

test "[REQ-16.1] proc: max_bytes and timeout reach the host" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    const r = try run(testing.allocator, .{ .host = &host }, "proc.run({'x', max_bytes = 5, timeout = 1.5})");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 5), host.proc_max_bytes);
    try testing.expectEqual(@as(?u64, 1_500_000_000), host.proc_timeout_ns);
    const d = try run(testing.allocator, .{ .host = &host }, "proc.run({'x'})");
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 64 * 1024), host.proc_max_bytes);
    try testing.expectEqual(@as(?u64, null), host.proc_timeout_ns);
}

test "[REQ-17.1] proc: a call no recording could replay is fatal before anything runs, but runs when not recording" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    for ([_][:0]const u8{
        "proc.run({'x', stdout = 'inherit'})",
        "proc.run({'x', stderr = 'inherit'})",
        "proc.run({'x', stdin = {inherit = true}})",
        // Fatal, so a pcall does not catch it.
        "pcall(proc.run, {'x', stdout = 'inherit'})",
    }) |src| {
        try testing.expectError(error.ProcNotRecordable, run(testing.allocator, .{ .host = &host, .mode = .record }, src));
        const ran = try run(testing.allocator, .{ .host = &host }, src);
        ran.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 4), host.proc_calls);
}

test "[REQ-17.2] proc: a recording makes room for the worst case before the program runs" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    // 100 bytes of room, two captures of up to 64 KiB.
    try testing.expectError(error.EffectLogLimit, run(testing.allocator, .{ .host = &host, .mode = .record, .limit = 100 }, "proc.run({'x'})"));
    try testing.expectEqual(@as(usize, 0), host.proc_calls);
    // The same call with captures small enough to fit runs.
    const r = try run(testing.allocator, .{ .host = &host, .mode = .record, .limit = 400 }, "proc.run({'x', max_bytes = 16})");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
}

test "[REQ-17.4] proc: a replayed record that was not written by this recorder refuses the replay" {
    var log: interp.EffectLog = .{};
    defer log.deinit(testing.allocator);
    // Ended 'exited', then a record cut short.
    try log.appendBytes(testing.allocator, .proc_run, &.{ 0, 0, 0, 0, 0, 0 });
    const bad = try effectser.encodeFile(testing.allocator, &log);
    defer testing.allocator.free(bad);
    try testing.expectError(error.EffectKindMismatch, run(testing.allocator, .{ .mode = .replay, .log = bad }, "proc.run({'x'})"));
}

test "[REQ-18.1] proc: absent without the proc group" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    const r = try run(testing.allocator, .{ .host = &host, .groups = .{ .files = true, .env = true } }, "print(proc)");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("nil\n", r.out);
}

test "[REQ-18.1] proc: a host without proc cannot start anything" {
    const r = try run(testing.allocator, .{}, "print(pcall(proc.run, {'x'}))");
    defer r.deinit(testing.allocator);
    try testing.expect(std.mem.endsWith(u8, r.out, "cannot run 'x': input/output error\n"));
}

const pipe_exits_ok = [_]system.ProcStage{
    .{ .status = .{ .exited = 0 }, .stderr = "e1" },
    .{ .status = .{ .exited = 0 }, .stderr = "" },
    .{ .status = .{ .exited = 0 }, .stderr = "e3" },
};
const pipe_exits_mid = [_]system.ProcStage{
    .{ .status = .{ .exited = 1 }, .stderr = "e1" },
    .{ .status = .{ .exited = 0 }, .stderr = "" },
    .{ .status = .{ .exited = 3 }, .stderr = "e3" },
};
const pipe_last_fails = [_]system.ProcStage{
    .{ .status = .{ .exited = 0 }, .stderr = "" },
    .{ .status = .{ .exited = 0 }, .stderr = "" },
    .{ .status = .{ .exited = 2 }, .stderr = "" },
};
const pipe_sigpipe_first = [_]system.ProcStage{
    .{ .status = .{ .signaled = "SIGPIPE" }, .stderr = "" },
    .{ .status = .{ .exited = 0 }, .stderr = "" },
};
const pipe_sigpipe_last = [_]system.ProcStage{
    .{ .status = .{ .exited = 0 }, .stderr = "" },
    .{ .status = .{ .signaled = "SIGPIPE" }, .stderr = "" },
};

test "[REQ-19.1] proc.pipe: a pipeline is one result with the last stdout and each stage's story" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &pipe_exits_ok, .stdout = "42\n", .timed_out = false, .truncated = false } };
    const r = try recordReplay(&host,
        \\local r = proc.pipe({{"cat", "f"}, {"grep", "E"}, {"wc", "-l"}})
        \\print(r.ok, r.code, string.decode(r.stdout), #r.stages, r.stderr)
        \\print(r.stages[1].code, string.decode(r.stages[1].stderr), r.stages[1].ok, string.decode(r.stages[3].stderr))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("true\t0\t42\n\t3\tnil\n0\te1\ttrue\te3\n", r.out);
    try testing.expectEqual(@as(usize, 1), host.proc_calls);
    try testing.expectEqual(@as(usize, 3), host.proc_stages);
}

test "[REQ-20.1] proc.pipe: it fails like pipefail, on the rightmost failing stage" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &pipe_exits_mid, .stdout = "out", .timed_out = false, .truncated = false } };
    const r = try recordReplay(&host,
        \\local ok, e = pcall(proc.pipe, {{"a"}, {"b"}, {"c", "x"}})
        \\print(ok, e.kind, e.code, e.program, string.decode(e.stderr), string.decode(e.stdout), #e.stages)
        \\print(tostring(e))
        \\local r = proc.pipe({{"a"}, {"b"}, {"c"}, check = false})
        \\print(r.ok, r.code, r.stages[1].ok, r.stages[1].code, r.stages[3].ok)
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "false\texit\t3\tc\te3\tout\t3\n" ++
            "command 'c' exited with status 3\n" ++
            "false\t3\tfalse\t1\tfalse\n",
        r.out,
    );
}

test "[REQ-20.2] proc.pipe: a reader that stopped early is not a failure, but SIGPIPE at the end is" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &pipe_sigpipe_first, .stdout = "y\n", .timed_out = false, .truncated = false } };
    const a = try recordReplay(&host,
        \\local r = proc.pipe({{"yes"}, {"head", "-n", "1"}})
        \\print(r.ok, r.code, r.stages[1].signal, r.stages[1].ok)
    );
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("true\t0\tSIGPIPE\ttrue\n", a.out);

    host.proc_result = .{ .done = .{ .stages = &pipe_sigpipe_last, .stdout = "", .timed_out = false, .truncated = false } };
    const b = try recordReplay(&host,
        \\local ok, e = pcall(proc.pipe, {{"a"}, {"b"}})
        \\print(e.kind, e.signal, tostring(e))
    );
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("signal\tSIGPIPE\tcommand 'b' was killed by SIGPIPE\n", b.out);
}

test "[REQ-21.2] proc.pipe: a timeout names the whole pipeline" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{ .stages = &pipe_last_fails, .stdout = "", .timed_out = true, .truncated = false } };
    const r = try recordReplay(&host,
        \\local ok, e = pcall(proc.pipe, {{"a"}, {"b"}, {"c"}, timeout = 3})
        \\print(e.kind, e.program, e.code, tostring(e))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("timeout\ta | b | c\tnil\tcommand 'a | b | c' timed out after 3 seconds\n", r.out);
}

test "[REQ-21.1] proc.pipe: a stage that cannot start names itself, and a record of another shape refuses" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .fail = .{ .stage = 1, .class = .permission_denied } };
    const r = try recordReplay(&host, "print(pcall(proc.pipe, {{'a'}, {'locked'}, {'c'}}))");
    defer r.deinit(testing.allocator);
    try testing.expect(std.mem.endsWith(u8, r.out, "cannot run 'locked': permission denied\n"));

    // A recording of a one-program call is not a two-stage pipeline's.
    host.proc_result = done_ok;
    const rec = try run(testing.allocator, .{ .host = &host, .mode = .record }, "proc.run({'x'})");
    defer rec.deinit(testing.allocator);
    try testing.expectError(error.EffectKindMismatch, run(testing.allocator, .{ .mode = .replay, .log = rec.log }, "proc.pipe({{'x'}, {'y'}})"));
}

test "[REQ-21.3] [REQ-21.4] proc.pipe: the table is checked, and the shared rules apply to every stage" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = done_ok;
    const r = try run(testing.allocator, .{ .host = &host },
        \\local function bad(t) local ok, e = pcall(proc.pipe, t) print(e) end
        \\bad({})
        \\bad({{"a"}, "b"})
        \\bad({{"a"}, {}})
        \\bad({{"a"}, {"b", 5}})
        \\bad({{"a"}, {"b", cwd = "/"}})
        \\bad({{"a"}, {"b"}, chekc = 1})
        \\bad(7)
    );
    defer r.deinit(testing.allocator);
    const expected =
        "bad argument #1 to 'proc.pipe' (no stages: the table needs a table of argv for each stage at [1])\n" ++
        "bad argument #1 to 'proc.pipe' (stage 2 must be a table of strings, got string)\n" ++
        "bad argument #1 to 'proc.pipe' (stage 2 has no program: it needs the program name at [1])\n" ++
        "bad argument #1 to 'proc.pipe' (stage 2[2] must be a string, got number)\n" ++
        "bad argument #1 to 'proc.pipe' (stage 2 has an unexpected key; a stage is just its argv)\n" ++
        "bad argument #1 to 'proc.pipe' (unknown option 'chekc')\n" ++
        "bad argument #1 to 'proc.pipe' (table expected, got number)\n";
    var got = std.mem.splitScalar(u8, r.out, '\n');
    var want = std.mem.splitScalar(u8, expected, '\n');
    while (want.next()) |w| {
        const g = got.next() orelse return error.TestExpectedEqual;
        try testing.expect(std.mem.endsWith(u8, g, w));
    }
    try testing.expectEqual(@as(usize, 0), host.proc_calls);

    // Inherited stdio is fatal for the pipeline as a whole, before anything runs.
    try testing.expectError(error.ProcNotRecordable, run(testing.allocator, .{ .host = &host, .mode = .record }, "proc.pipe({{'a'}, {'b'}, stderr = 'inherit'})"));
    // The worst case grows with the stages: three stderr captures of 64 KiB.
    try testing.expectError(error.EffectLogLimit, run(testing.allocator, .{ .host = &host, .mode = .record, .limit = 3 * 1024 }, "proc.pipe({{'a'}, {'b'}, {'c'}, max_bytes = 1024, stdout = 'null'})"));
    try testing.expectEqual(@as(usize, 0), host.proc_calls);
}

const job_done_out = system.ProcDone{ .stages = &stage_exit3, .stdout = "out", .timed_out = false, .truncated = false, .stderr_captured = true };
const job_done_ok = system.ProcDone{ .stages = &stage_ok, .stdout = "fine\n", .timed_out = false, .truncated = false };

test "[REQ-22.1] [REQ-22.2] proc.spawn: a job has a pid and methods, defaults to capture, and records/replays" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};
    aio.poll_nulls_remaining = 2;
    const r = try recordReplayAio(&aio,
        \\local j = proc.spawn({"sleep", "1"})
        \\print(j.pid, j.program, j.check, j.timeout, type(j.wait), type(j.poll), type(j.kill))
        \\print(j:poll(), j:poll())
        \\local r = j:wait()
        \\print(r.ok, r.code, string.decode(r.stdout))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("4242\tsleep\ttrue\tnil\tfunction\tfunction\tfunction\nnil\tnil\ntrue\t0\tfine\n\n", r.out);
    try testing.expectEqual(@as(usize, 1), aio.next_calls);
    // Doc 95 Q4b: stdout and stderr default to "capture".
    try testing.expect(aio.last_stdout == .capture);
    try testing.expect(aio.last_stderr == .capture);
}

test "[REQ-22.2] proc.spawn: poll hands back the result once the job has ended (and replays)" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};
    aio.poll_nulls_remaining = 1;
    const r = try recordReplayAio(&aio,
        \\local j = proc.spawn({"x"})
        \\print(j:poll())
        \\local r = j:poll()
        \\print(r.ok, r.code, string.decode(r.stdout))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("nil\ntrue\t0\tfine\n\n", r.out);
}

test "[REQ-23.1] proc.spawn: a job that was signalled or timed out raises on wait too" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{.{ .stages = &stage_segv, .stdout = "", .timed_out = false, .truncated = false }};
    const sig = try recordReplayAio(&aio,
        \\local j = proc.spawn({"x"})
        \\local ok, e = pcall(j.wait, j)
        \\print(ok, e.kind, e.signal, tostring(e))
        \\print(proc.spawn({"x", check = false}):wait().signal)
    );
    defer sig.deinit(testing.allocator);
    try testing.expectEqualStrings("false\tsignal\tSIGSEGV\tcommand 'x' was killed by SIGSEGV\nSIGSEGV\n", sig.out);

    var aio2 = FakeProcAio.init(testing.allocator);
    defer aio2.deinit();
    aio2.done_results = &.{.{ .stages = &stage_term, .stdout = "", .timed_out = true, .truncated = false }};
    const t = try recordReplayAio(&aio2,
        \\local j = proc.spawn({"x", timeout = 2})
        \\local ok, e = pcall(j.wait, j)
        \\print(ok, e.kind, e.timed_out)
    );
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("false\ttimeout\ttrue\n", t.out);
}

test "[REQ-24.1] proc.spawn: kill sends TERM by default" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    const r = try recordReplayAio(&aio, "print(proc.spawn({'x'}):kill())");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("true\n", r.out);
    try testing.expectEqualStrings("TERM", aio.kill_signal[0..aio.kill_signal_len]);
}

test "[REQ-23.1] [REQ-23.2] proc.spawn: a job that ended badly raises on wait unless check is false" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{job_done_out};
    const r = try recordReplayAio(&aio,
        \\local j = proc.spawn({"tool", timeout = 5})
        \\local ok, e = pcall(j.wait, j)
        \\print(ok, e.kind, e.code, e.program, string.decode(e.stdout), tostring(e))
        \\local q = proc.spawn({"tool", check = false})
        \\print(q:wait().code, q.timeout, j.timeout)
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("false\texit\t3\ttool\tout\tcommand 'tool' exited with status 3\n3\tnil\t5\n", r.out);
    try testing.expectEqual(@as(?u64, null), aio.last_timeout_ns);
    const t = try run(testing.allocator, .{ .aio = aio.host() }, "proc.spawn({'x', timeout = 5})");
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(?u64, 5_000_000_000), aio.last_timeout_ns);
}

test "[REQ-24.1] [REQ-24.2] proc.spawn: kill names the signal, and says whether it was sent" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    const r = try recordReplayAio(&aio,
        \\local j = proc.spawn({"x"})
        \\print(j:kill(), j:kill("SIGINT"))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("true\ttrue\n", r.out);
    try testing.expectEqualStrings("SIGINT", aio.kill_signal[0..aio.kill_signal_len]);
    aio.kill_result = .finished;
    const f = try recordReplayAio(&aio, "print(proc.spawn({'x'}):kill())");
    defer f.deinit(testing.allocator);
    try testing.expectEqualStrings("false\n", f.out);
    aio.kill_result = .bad_signal;
    const b = try run(testing.allocator, .{ .aio = aio.host() }, "print(pcall(proc.spawn({'x'}).kill, proc.spawn({'x'}), 'NOPE'))");
    defer b.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, b.out, "unknown signal 'NOPE'") != null);
}

test "[REQ-25.1] [REQ-25.2] proc.spawn: spawn failure raises and replays; without AsyncHost raises clear error" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.spawn_result = .{ .fail = .{ .class = .not_found } };
    const f = try recordReplayAio(&aio, "print(pcall(proc.spawn, {'nope'}))");
    defer f.deinit(testing.allocator);
    try testing.expect(std.mem.endsWith(u8, f.out, "cannot run 'nope': not found\n"));

    // Without an AsyncHost (e.g. plain embedder with System::PROC), proc.spawn
    // and proc.spawn_pipe fail cleanly with doc 95 §9's message.
    const no_aio = try run(testing.allocator, .{},
        \\local ok1, e1 = pcall(proc.spawn, {"x"})
        \\local ok2, e2 = pcall(proc.spawn_pipe, {{"x"}, {"y"}})
        \\print(ok1, string.find(e1, "this host runs no asynchronous operations", 1, true) ~= nil)
        \\print(ok2, string.find(e2, "this host runs no asynchronous operations", 1, true) ~= nil)
    );
    defer no_aio.deinit(testing.allocator);
    try testing.expectEqualStrings("false\ttrue\nfalse\ttrue\n", no_aio.out);
}

test "[REQ-22.3] proc.spawn: inherit stdio is still fatal in record mode, while capture/file/null record and replay" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};
    try testing.expectError(error.ProcNotRecordable, run(testing.allocator, .{ .aio = aio.host(), .mode = .record }, "proc.spawn({'x', stdout = 'inherit'})"));
    try testing.expectEqual(@as(usize, 0), aio.spawn_calls);
    const r = try recordReplayAio(&aio, "local r = await proc.spawn({'x'}) print(r.ok, r.code)");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("true\t0\n", r.out);
}

test "doc 95 §3.2: stdout/stderr file redirection option checks, same-file refusal, and record/replay" {
    var host = FakeHost.init(testing.allocator);
    defer host.deinit();
    host.proc_result = .{ .done = .{
        .stages = &stage_ok,
        .stdout = "",
        .timed_out = false,
        .truncated = false,
        .stdout_captured = false,
        .stderr_captured = false,
    } };

    // Valid file redirection is recordable and replays without touching the host.
    const rec = try recordReplay(&host,
        \\local r = proc.run({"echo", "hi", stdout = { file = "a.out" }, stderr = { file = "a.err", append = true }})
        \\print(r.ok, r.code, r.stdout, r.stderr)
    );
    defer rec.deinit(testing.allocator);
    try testing.expectEqualStrings("true\t0\tnil\tnil\n", rec.out);
    try testing.expectEqual(@as(usize, 1), host.proc_calls);

    // Same-file refusal by path equality happens before calling the host (and works in replay too).
    const bad = try run(testing.allocator, .{ .host = &host },
        \\local function chk(t) local ok, e = pcall(proc.run, t) print(ok, e) end
        \\chk({"a", stdout = { file = "same.log" }, stderr = { file = "same.log" }})
        \\chk({"a", stdout = { file = "" }})
        \\chk({"a", stdout = { file = "a\0b" }})
        \\chk({"a", stdout = { file = "ok", append = "yes" }})
        \\chk({"a", stdout = { file = "ok", extra = 1 }})
        \\chk({"a", stdout = { append = true }})
    );
    defer bad.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, bad.out, "stdout and stderr cannot redirect to the same file; use stderr = \"merge\" instead") != null);
    try testing.expect(std.mem.indexOf(u8, bad.out, "'stdout.file' must not be empty") != null);
    try testing.expect(std.mem.indexOf(u8, bad.out, "'stdout.file' contains a NUL byte") != null);
    try testing.expect(std.mem.indexOf(u8, bad.out, "'stdout.append' must be a boolean") != null);
    try testing.expect(std.mem.indexOf(u8, bad.out, "unknown key 'extra' in 'stdout'") != null);
    try testing.expect(std.mem.indexOf(u8, bad.out, "'stdout' table requires a 'file' path") != null);
    try testing.expectEqual(@as(usize, 1), host.proc_calls);

    // Host-detected same-file error (e.g., symlink) raises the same message and replays identically.
    host.proc_result = .{ .fail = .{ .stage = 0, .class = .same_output_file } };
    const sym_rec = try recordReplay(&host,
        \\local ok, e = pcall(proc.run, {"a", stdout = { file = "a.txt" }, stderr = { file = "link.txt" }})
        \\print(ok, string.find(e, 'use stderr = "merge" instead', 1, true) ~= nil)
    );
    defer sym_rec.deinit(testing.allocator);
    try testing.expectEqualStrings("false\ttrue\n", sym_rec.out);
}

test "doc 95 §3.1: proc.spawn_pipe exposes pids/programs/stages and applies pipefail + SIGPIPE" {
    const stages_ok = [_]system.ProcStage{
        .{ .status = .{ .exited = 0 }, .stderr = "e1" },
        .{ .status = .{ .exited = 0 }, .stderr = "e2" },
    };
    const stages_sigpipe = [_]system.ProcStage{
        .{ .status = .{ .signaled = "SIGPIPE" }, .stderr = "" },
        .{ .status = .{ .exited = 0 }, .stderr = "" },
    };
    const stages_fail = [_]system.ProcStage{
        .{ .status = .{ .exited = 4 }, .stderr = "boom" },
        .{ .status = .{ .exited = 0 }, .stderr = "" },
    };
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{
        .{ .stages = &stages_ok, .stdout = "out", .timed_out = false, .truncated = false },
        .{ .stages = &stages_sigpipe, .stdout = "head", .timed_out = false, .truncated = false },
        .{ .stages = &stages_fail, .stdout = "", .timed_out = false, .truncated = false },
    };
    const r = try recordReplayAio(&aio,
        \\local j1 = proc.spawn_pipe({{"a", "1"}, {"b", "2"}, stdout = "capture", stderr = "capture"})
        \\print(j1.pipeline, j1.program, #j1.pids, #j1.programs, j1.programs[1], j1.programs[2])
        \\local r1 = j1:wait()
        \\print(r1.ok, r1.code, string.decode(r1.stdout), #r1.stages, string.decode(r1.stages[1].stderr), string.decode(r1.stages[2].stderr))
        \\local r2 = proc.spawn_pipe({{"yes"}, {"head"}, stdout = "capture", stderr = "capture"}):wait()
        \\print(r2.ok, r2.stages[1].ok, r2.stages[1].signal, string.decode(r2.stdout))
        \\local j3 = proc.spawn_pipe({{"fail1"}, {"ok2"}, stdout = "capture", stderr = "capture"})
        \\local ok3, e3 = pcall(j3.wait, j3)
        \\print(ok3, e3.kind, e3.program, e3.code, #e3.stages, string.decode(e3.stderr))
    );
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "true\ta\t2\t2\ta\tb\n" ++
            "true\t0\tout\t2\te1\te2\n" ++
            "true\ttrue\tSIGPIPE\thead\n" ++
            "false\texit\tfail1\t4\t2\tboom\n",
        r.out,
    );
}

test "doc 95 §2: job:wait() inside a plain Lua function and pcall yields only its task while siblings run" {
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{ job_done_ok, job_done_out };
    const r = try recordReplayAio(&aio,
        \\local log = {}
        \\local function helper(j)
        \\    return pcall(j.wait, j)
        \\end
        \\local async function worker(name, j)
        \\    log[#log + 1] = name .. ":before"
        \\    local ok, res = helper(j)
        \\    log[#log + 1] = name .. ":" .. tostring(ok) .. ":" .. tostring(res.code)
        \\end
        \\local j1 = proc.spawn({"first"})
        \\local j2 = proc.spawn({"second"})
        \\local t1 = worker("A", j1)
        \\local t2 = worker("B", j2)
        \\await t1
        \\await t2
        \\print(table.concat(log, ","))
    );
    defer r.deinit(testing.allocator);
    // Both workers reach `before` before either job settles — proving `j:wait()`
    // yielded through both `helper` and `pcall` instead of blocking the VM.
    try testing.expectEqualStrings("A:before,B:before,A:true:0,B:false:3\n", r.out);
}

test "doc 95 §2 & §7: un-awaited background jobs do not block drain or raise unobserved errors, and reservations refund on settlement" {
    // 1. Un-awaited lingering job (even one that fails when polled) does not
    // block drain() or raise an unobserved task error.
    {
        var aio = FakeProcAio.init(testing.allocator);
        defer aio.deinit();
        aio.done_results = &.{job_done_out};
        const r = try run(testing.allocator, .{ .aio = aio.host() },
            \\local _ = proc.spawn({"daemon"})
            \\print("exited")
        );
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings("exited\n", r.out);
        try testing.expectEqual(@as(usize, 0), aio.next_calls);
    }

    // 2. Refundable effect-log reservation: 20 sequential captured jobs with
    // default 64 KiB max_bytes (worst-case 2.5 MiB total if never refunded!)
    // fit comfortably inside the default 1 MiB limit when each output is small.
    {
        var aio = FakeProcAio.init(testing.allocator);
        defer aio.deinit();
        aio.done_results = &.{job_done_ok};
        const r = try run(testing.allocator, .{ .aio = aio.host(), .mode = .record },
            \\local total = 0
            \\for i = 1, 20 do
            \\    local res = await proc.spawn({"echo", "hi"})
            \\    total = total + #res.stdout
            \\end
            \\print(total)
        );
        defer r.deinit(testing.allocator);
        try testing.expectEqualStrings("100\n", r.out);
        try testing.expectEqual(@as(usize, 20), aio.spawn_calls);
    }

    // 3. Too many *concurrent* captured jobs exceed the effect-log limit BEFORE
    // spawning the one that would cross the cap.
    {
        var aio = FakeProcAio.init(testing.allocator);
        defer aio.deinit();
        aio.done_results = &.{job_done_ok};
        try testing.expectError(error.EffectLogLimit, run(testing.allocator, .{
            .aio = aio.host(),
            .mode = .record,
            .limit = 200 * 1024,
        },
            \\local j1 = proc.spawn({"a"})
            \\local j2 = proc.spawn({"b"})
            \\await j1
            \\await j2
        ));
        // Only j1 (~128 KiB reserved) spawned; j2 (~256 KiB total) failed before spawn.
        try testing.expectEqual(@as(usize, 1), aio.spawn_calls);
    }
}

test "doc 95 §7: keyframe restore with in-flight proc.spawn replays cleanly and refuses live continuation" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\local j = proc.spawn({"work"})
        \\local r = await j
        \\print(r.ok, r.code, string.decode(r.stdout))
    ;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();

    var fake = FakeProcAio.init(gpa);
    defer fake.deinit();
    fake.done_results = &.{job_done_ok};

    var rec_buf: [512]u8 = undefined;
    var rec_sink = io.Writer.fixed(&rec_buf);
    var rec_vm = try Vm.init(gpa);
    defer rec_vm.deinit();
    rec_vm.out = &rec_sink;
    try rec_vm.enableSystem(.{ .proc = true });
    try rec_vm.enableAio(fake.host());
    rec_vm.effect_mode = .record;
    var chunk = try compiler.compile(gpa, rec_vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    _ = try rec_vm.run(chunk.proto);
    const log = try effectser.encodeFile(gpa, rec_vm.effect_log);
    defer gpa.free(log);
    const safepoints = rec_vm.safepoint_seq;
    try testing.expectEqualStrings("true\t0\tfine\n\n", rec_sink.buffered());

    var tested_inflight = false;
    var cut: u64 = 1;
    while (cut <= safepoints) : (cut += 1) {
        var b1: [512]u8 = undefined;
        var s1 = io.Writer.fixed(&b1);
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.out = &s1;
        try vm.enableSystem(.{ .proc = true });
        try vm.enableAio(null);
        try effectser.decodeInto(vm.effect_log, gpa, log);
        vm.effect_mode = .replay;
        var ch = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
        defer ch.deinit();
        vm.setSuspendCtl(.{ .after_safepoints = cut });
        if ((try vm.start(ch.proto)) != .suspended or vm.aio_inflight == 0) continue;
        tested_inflight = true;

        const snap = try keyframeser.encodeSnapshot(gpa, &vm);
        defer gpa.free(snap);

        // Replay from keyframe succeeds without a host.
        const vm_rep = try keyframeser.restore(gpa, snap, .of(src), keyframeser.NativeRegistry.base());
        defer {
            vm_rep.deinit();
            gpa.destroy(vm_rep);
        }
        var b2: [512]u8 = undefined;
        var s2 = io.Writer.fixed(&b2);
        vm_rep.out = &s2;
        try effectser.decodeInto(vm_rep.effect_log, gpa, log);
        vm_rep.effect_mode = .replay;
        try testing.expect((try vm_rep.exec()) == .finished);
        try testing.expectEqualStrings("true\t0\tfine\n\n", s2.buffered());

        // Live continuation from keyframe refuses at the wait.
        const vm_live = try keyframeser.restore(gpa, snap, .of(src), keyframeser.NativeRegistry.base());
        defer {
            vm_live.deinit();
            gpa.destroy(vm_live);
        }
        vm_live.aio = fake.host();
        try testing.expectError(error.LuaError, vm_live.exec());
        const msg = interp.strBytes(vm_live.pending_error orelse return error.TestExpectedEqual) orelse return error.TestExpectedEqual;
        try testing.expect(std.mem.indexOf(u8, msg, "cannot continue live") != null);
        break;
    }
    try testing.expect(tested_inflight);
}

test "doc 95 §2 & §6: real AioHost background jobs, grandchild holding pipe timeout, and aio.any timer cancellation" {
    if (comptime !proc_host.supported or @import("builtin").os.tag == .windows) return;
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var real_sys = host_system.RealSystem.init(gpa, threaded.io(), null);
    defer real_sys.deinit();
    var host = aio_host.AioHost.init(gpa, threaded.io());
    defer host.deinit();
    host.env_sys = &real_sys;

    // 1. Grandchild holding captured pipe + timeout matches proc.run behavior.
    // 2. Concurrent proc.spawn + proc.spawn_pipe + aio.any with 10s timeout
    //    cancels timer immediately (timers.count() == 0) on early win.
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var out_buf: [4096]u8 = undefined;
    var out = io.Writer.fixed(&out_buf);
    vm.out = &out;
    try vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
    vm.system = real_sys.system();
    try vm.enableAio(host.host());

    try compileRun(gpa, &vm,
        \\local p1 = proc.spawn({"/bin/sh", "-c", "printf hello"})
        \\local p2 = proc.spawn_pipe({{"/bin/sh", "-c", "printf 'a\\nb\\nc\\n'"}, {"/bin/sh", "-c", "wc -l"}})
        \\local winner = await aio.any({p1, p2}, 10)
        \\assert(winner == 1 or winner == 2)
        \\local r1 = await p1
        \\local r2 = await p2
        \\print(string.decode(r1.stdout), tonumber(string.decode(r2.stdout)), #r2.stages)
        \\local g = proc.spawn({"/bin/sh", "-c", "sleep 60 & printf hi", timeout = 0.2, check = false})
        \\local rg = await g
        \\print(rg.timed_out, string.decode(rg.stdout))
    );
    try testing.expectEqual(@as(usize, 0), host.timers.count());
    try testing.expectEqual(@as(u32, 0), vm.aio_inflight);
    try testing.expectEqualStrings("hello\t3\t2\ntrue\thi\n", out.buffered());
}

test "doc 95 §3.3: streaming option validation and single-reader enforcement" {
    var fake_host = FakeHost.init(testing.allocator);
    defer fake_host.deinit();
    fake_host.proc_result = done_ok;
    var aio = FakeProcAio.init(testing.allocator);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};

    const r = try run(testing.allocator, .{ .host = &fake_host, .aio = aio.host() },
        \\local function chk(fn, ...)
        \\    local ok, e = pcall(fn, ...)
        \\    print(ok, tostring(e))
        \\end
        \\-- "stream" rejected on blocking proc.run and proc.pipe
        \\chk(proc.run, {"x", stdout = "stream"})
        \\chk(proc.run, {"x", stderr = "stream"})
        \\chk(proc.pipe, {{"x"}, {"y"}, stdout = "stream"})
        \\-- stderr = "stream" rejected on proc.spawn_pipe
        \\chk(proc.spawn_pipe, {{"x"}, {"y"}, stderr = "stream"})
        \\-- non-stream job rejects read/close methods
        \\local j = proc.spawn({"x"})
        \\chk(j.read_stdout, j)
        \\chk(j.read_stderr, j)
        \\chk(j.close_stdout, j)
        \\chk(j.close_stderr, j)
        \\-- bad chunk sizes rejected
        \\local s = proc.spawn({"x", stdout = "stream"})
        \\chk(s.read_stdout, s, 0)
        \\chk(s.read_stdout, s, -5)
        \\chk(s.read_stdout, s, 1.5)
        \\chk(s.read_stdout, s, "abc")
        \\-- single reader per stream
        \\local r1 = s:read_stdout(64)
        \\chk(s.read_stdout, s, 64)
        \\-- close_stdout settles in-flight read with nil and is idempotent
        \\s:close_stdout()
        \\s:close_stdout()
        \\print("after-close", await r1, await s:read_stdout())
    );
    defer r.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, r.out, "'stdout' = \"stream\" is only supported on proc.spawn and proc.spawn_pipe") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "'stderr' = \"stream\" is only supported on proc.spawn") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "'stderr' = \"stream\" is not supported on pipelines") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "stdout was not opened with stdout = \"stream\"") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "stderr was not opened with stderr = \"stream\"") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "chunk size must be an integer >= 1") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "a read is already in flight on stdout") != null);
    try testing.expect(std.mem.indexOf(u8, r.out, "after-close\tnil\tnil\n") != null);
}

test "doc 95 §3.3 & §7: real AioHost streaming reads, large back-pressure, close_stdout SIGPIPE, post-exit drain, record/replay, and keyframe" {
    if (comptime !proc_host.supported or @import("builtin").os.tag == .windows) return;
    const gpa = testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var real_sys = host_system.RealSystem.init(gpa, threaded.io(), null);
    defer real_sys.deinit();

    // 1. Chunked stdout + stderr streaming, spawn_pipe stdout="stream" + stderr="merge",
    //    large > pipe-buffer stream (512 KiB), post-exit buffered drain, and close_stdout SIGPIPE.
    {
        var host = aio_host.AioHost.init(gpa, threaded.io());
        defer host.deinit();
        host.env_sys = &real_sys;
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var out_buf: [4096]u8 = undefined;
        var out = io.Writer.fixed(&out_buf);
        vm.out = &out;
        try vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
        vm.system = real_sys.system();
        try vm.enableAio(host.host());

        try compileRun(gpa, &vm,
            \\-- (a) stdout + stderr streaming in small chunks
            \\local j = proc.spawn({"/bin/sh", "-c", "printf 'abcdefghij'; printf 'ERR123' >&2", stdout = "stream", stderr = "stream"})
            \\local out_parts, err_parts = {}, {}
            \\while true do
            \\    local c = await j:read_stdout(4)
            \\    if c == nil then break end
            \\    assert(#c >= 1 and #c <= 4)
            \\    out_parts[#out_parts + 1] = string.decode(c)
            \\end
            \\-- repeated read after EOF returns nil immediately
            \\assert(await j:read_stdout() == nil)
            \\while true do
            \\    local c = await j:read_stderr(3)
            \\    if c == nil then break end
            \\    err_parts[#err_parts + 1] = string.decode(c)
            \\end
            \\local r = await j
            \\print(table.concat(out_parts), table.concat(err_parts), r.ok, r.stdout, r.stderr)
            \\
            \\-- (b) spawn_pipe with stdout="stream" + stderr="merge"
            \\local jp = proc.spawn_pipe({
            \\    {"/bin/sh", "-c", "printf 'hello '"},
            \\    {"/bin/sh", "-c", "cat; printf 'world' >&2"},
            \\    stdout = "stream",
            \\    stderr = "merge",
            \\})
            \\local p_parts = {}
            \\while true do
            \\    local c = await jp:read_stdout(64)
            \\    if c == nil then break end
            \\    p_parts[#p_parts + 1] = string.decode(c)
            \\end
            \\local rp = await jp
            \\print(table.concat(p_parts), rp.ok, rp.stdout, #rp.stages)
            \\
            \\-- (c) 512 KiB stream (> pipe buffer) with back-pressure
            \\local jbig = proc.spawn({"/bin/sh", "-c", "dd if=/dev/zero bs=65536 count=8 status=none", stdout = "stream", stderr = "null"})
            \\local total = 0
            \\while true do
            \\    local c = await jbig:read_stdout(16384)
            \\    if c == nil then break end
            \\    total = total + #c
            \\end
            \\local rbig = await jbig
            \\print("big", total, rbig.ok)
            \\
            \\-- (d) await job BEFORE draining buffered pipe bytes (buffered bytes preserved)
            \\local ja = proc.spawn({"/bin/sh", "-c", "printf 'buffered-after-exit'", stdout = "stream", stderr = "null"})
            \\local ra = await ja
            \\local rem = {}
            \\while true do
            \\    local c = await ja:read_stdout(64)
            \\    if c == nil then break end
            \\    rem[#rem + 1] = string.decode(c)
            \\end
            \\print("after-exit", ra.ok, table.concat(rem))
            \\
            \\-- (e) close_stdout() on infinite writer causes prompt exit (SIGPIPE / EPIPE)
            \\local jw = proc.spawn({"/bin/sh", "-c", "while printf 'xxxxxxxx\\n'; do :; done", stdout = "stream", stderr = "null", check = false, timeout = 5})
            \\local first = await jw:read_stdout(16)
            \\assert(first ~= nil and #first > 0)
            \\jw:close_stdout()
            \\jw:close_stdout()
            \\local rw = await jw
            \\print("closed-writer", rw.timed_out, rw.ok)
        );
        try testing.expectEqual(@as(u32, 0), vm.aio_inflight);
        try testing.expectEqualStrings(
            "abcdefghij\tERR123\ttrue\tnil\tnil\n" ++
                "hello world\ttrue\tnil\t2\n" ++
                "big\t524288\ttrue\n" ++
                "after-exit\ttrue\tbuffered-after-exit\n" ++
                "closed-writer\tfalse\tfalse\n",
            out.buffered(),
        );
    }

    // 2. Record + replay of streaming reads, close_stdout with in-flight read,
    //    refundable reservation under a tight effect-log limit, and keyframe restore mid-stream.
    {
        const stream_src: [:0]const u8 =
            \\local j = proc.spawn({"/bin/sh", "-c", "printf '0123456789abcdef'", stdout = "stream", stderr = "null"})
            \\local acc = {}
            \\while true do
            \\    local c = await j:read_stdout(4)
            \\    if c == nil then break end
            \\    acc[#acc + 1] = string.decode(c)
            \\end
            \\local r = await j
            \\-- Also exercise close_stdout cancelling an in-flight read identically in record & replay
            \\local j2 = proc.spawn({"/bin/sh", "-c", "sleep 5", stdout = "stream", stderr = "null", check = false})
            \\local pend = j2:read_stdout(64)
            \\j2:close_stdout()
            \\local got_nil = await pend
            \\j2:kill("KILL")
            \\local r2 = await j2
            \\print(table.concat(acc), r.ok, got_nil, r2.signal ~= nil)
        ;
        var host = aio_host.AioHost.init(gpa, threaded.io());
        defer host.deinit();
        host.env_sys = &real_sys;

        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, stream_src, &diags);
        defer tree.deinit();

        var rec_buf: [512]u8 = undefined;
        var rec_sink = io.Writer.fixed(&rec_buf);
        var rec_vm = try Vm.init(gpa);
        defer rec_vm.deinit();
        rec_vm.out = &rec_sink;
        try rec_vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
        rec_vm.system = real_sys.system();
        try rec_vm.enableAio(host.host());
        rec_vm.effect_mode = .record;
        // Tight limit: verifies reservations are refunded across chunks & cancelled read.
        rec_vm.effect_log_limit = 8 * 1024;
        var ch = try compiler.compile(gpa, rec_vm.heap, stream_src, tree.root, &diags);
        defer ch.deinit();
        _ = try rec_vm.run(ch.proto);
        const log = try effectser.encodeFile(gpa, rec_vm.effect_log);
        defer gpa.free(log);
        const safepoints = rec_vm.safepoint_seq;
        try testing.expectEqualStrings("0123456789abcdef\ttrue\tnil\ttrue\n", rec_sink.buffered());
        try testing.expectEqual(@as(usize, 0), rec_vm.effect_log_reserved);

        // Pure replay with no host reproduces identical output.
        const rep = try run(gpa, .{ .install_aio = true, .mode = .replay, .log = log, .groups = .{ .proc = true, .clock = true, .files = true } }, stream_src);
        defer rep.deinit(gpa);
        try testing.expectEqualStrings(rec_sink.buffered(), rep.out);

        // Keyframe capture & restore mid-stream replays cleanly with zero OS calls.
        var tested_mid = false;
        var cut: u64 = 1;
        while (cut <= safepoints) : (cut += 1) {
            var b1: [512]u8 = undefined;
            var s1 = io.Writer.fixed(&b1);
            var vm = try Vm.init(gpa);
            defer vm.deinit();
            vm.out = &s1;
            try vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
            try vm.enableAio(null);
            try effectser.decodeInto(vm.effect_log, gpa, log);
            vm.effect_mode = .replay;
            var c2 = try compiler.compile(gpa, vm.heap, stream_src, tree.root, &diags);
            defer c2.deinit();
            vm.setSuspendCtl(.{ .after_safepoints = cut });
            if ((try vm.start(c2.proto)) != .suspended or vm.aio_inflight < 2) continue;
            tested_mid = true;

            const snap = try keyframeser.encodeSnapshot(gpa, &vm);
            defer gpa.free(snap);
            const vm_r = try keyframeser.restore(gpa, snap, .of(stream_src), keyframeser.NativeRegistry.base());
            defer {
                vm_r.deinit();
                gpa.destroy(vm_r);
            }
            var b2: [512]u8 = undefined;
            var s2 = io.Writer.fixed(&b2);
            vm_r.out = &s2;
            try effectser.decodeInto(vm_r.effect_log, gpa, log);
            vm_r.effect_mode = .replay;
            try testing.expect((try vm_r.exec()) == .finished);
            try testing.expectEqualStrings(rec_sink.buffered(), s2.buffered());
            break;
        }
        try testing.expect(tested_mid);
    }
}

test "doc 95: proc.spawn, proc.spawn_pipe, aio.any, and stream reads survive GC stress at every safepoint" {
    const gpa = testing.allocator;
    var fake = FakeProcAio.init(gpa);
    defer fake.deinit();
    const pipe_stages = [_]system.ProcStage{
        .{ .status = .{ .exited = 0 }, .stderr = "" },
        .{ .status = .{ .exited = 0 }, .stderr = "" },
    };
    fake.done_results = &.{
        .{ .stages = &stage_ok, .stdout = "one", .timed_out = false, .truncated = false },
        .{ .stages = &pipe_stages, .stdout = "two", .timed_out = false, .truncated = false },
    };
    const src: [:0]const u8 =
        \\local j1 = proc.spawn({ "x" })
        \\local j2 = proc.spawn_pipe({ { "a" }, { "b" } })
        \\local win = await aio.any({ j1, j2 })
        \\local r1 = await j1
        \\local r2 = await j2
        \\print(win, r1.ok, string.decode(r1.stdout), #r2.stages, string.decode(r2.stdout))
    ;
    const rec = try run(gpa, .{ .aio = fake.host(), .mode = .record, .stress = true }, src);
    defer rec.deinit(gpa);
    try testing.expectEqualStrings("1\ttrue\tone\t2\ttwo\n", rec.out);
    const rep = try run(gpa, .{ .install_aio = true, .mode = .replay, .log = rec.log, .stress = true }, src);
    defer rep.deinit(gpa);
    try testing.expectEqualStrings(rec.out, rep.out);

    // Also exercise streaming reads + close_stdout under GC stress on the real OS host.
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        var real_sys = host_system.RealSystem.init(gpa, threaded.io(), null);
        defer real_sys.deinit();
        var host = aio_host.AioHost.init(gpa, threaded.io());
        defer host.deinit();
        host.env_sys = &real_sys;

        const stream_src: [:0]const u8 =
            \\local j = proc.spawn({"/bin/sh", "-c", "printf 'hello-gc-stress'", stdout = "stream", stderr = "stream"})
            \\local chunks = {}
            \\while true do
            \\    local c = await j:read_stdout(5)
            \\    if c == nil then break end
            \\    chunks[#chunks + 1] = string.decode(c)
            \\end
            \\j:close_stderr()
            \\local r = await j
            \\print(table.concat(chunks), r.ok)
        ;
        const srec = try run(gpa, .{ .aio = host.host(), .mode = .record, .stress = true }, stream_src);
        defer srec.deinit(gpa);
        try testing.expectEqualStrings("hello-gc-stress\ttrue\n", srec.out);
        const srep = try run(gpa, .{ .install_aio = true, .mode = .replay, .log = srec.log, .stress = true }, stream_src);
        defer srep.deinit(gpa);
        try testing.expectEqualStrings(srec.out, srep.out);
    }
}

test "doc 95 review H5: invalid kill signal and missing async host record and replay deterministically" {
    const gpa = testing.allocator;

    // H5a: `job:kill("NOPE")` raises before touching the host or effect log in both record & replay.
    {
        var aio = FakeProcAio.init(gpa);
        defer aio.deinit();
        aio.done_results = &.{job_done_ok};
        const r = try recordReplayAio(&aio,
            \\local j = proc.spawn({"x"})
            \\local ok, err = pcall(j.kill, j, "NOPE")
            \\local res = j:wait()
            \\print(ok, string.find(tostring(err), "unknown signal 'NOPE'", 1, true) ~= nil, res.ok)
        );
        defer r.deinit(gpa);
        try testing.expectEqualStrings("false\ttrue\ttrue\n", r.out);
        try testing.expectEqual(@as(usize, 0), aio.kill_calls);
    }

    // H5b: `proc.spawn` / `proc.spawn_pipe` without an async host logs `proc_tag_no_async_host`
    // and replays identically without registering an op or hitting EffectKindMismatch.
    {
        const src: [:0]const u8 =
            \\local ok1, e1 = pcall(proc.spawn, {"x"})
            \\local ok2, e2 = pcall(proc.spawn_pipe, {{"a"}, {"b"}})
            \\print(ok1, string.find(tostring(e1), "no asynchronous operations", 1, true) ~= nil)
            \\print(ok2, string.find(tostring(e2), "no asynchronous operations", 1, true) ~= nil)
        ;
        const rec = try run(gpa, .{ .mode = .record }, src);
        defer rec.deinit(gpa);
        try testing.expectEqualStrings("false\ttrue\nfalse\ttrue\n", rec.out);
        const rep = try run(gpa, .{ .mode = .replay, .log = rec.log }, src);
        defer rep.deinit(gpa);
        try testing.expectEqualStrings(rec.out, rep.out);
    }

    // H5b (partial host): AsyncHost with `procSpawn == null` also records and replays cleanly.
    {
        const NoProcAio = struct {
            fn start(_: *anyopaque, _: system.AsyncHost.OpId, _: system.AsyncHost.Request) bool {
                return true;
            }
            fn next(_: *anyopaque) system.AsyncHost.Completion {
                unreachable;
            }
            const vt: system.AsyncHost.VTable = .{
                .start = &start,
                .next = &next,
                .procSpawn = null,
            };
        };
        var dummy: u8 = 0;
        const partial_host: system.AsyncHost = .{ .ctx = &dummy, .vtable = &NoProcAio.vt };
        const src: [:0]const u8 =
            \\local ok, e = pcall(proc.spawn, {"x"})
            \\print(ok, string.find(tostring(e), "no asynchronous operations", 1, true) ~= nil)
        ;
        const rec = try run(gpa, .{ .aio = partial_host, .mode = .record }, src);
        defer rec.deinit(gpa);
        try testing.expectEqualStrings("false\ttrue\n", rec.out);
        const rep = try run(gpa, .{ .install_aio = true, .mode = .replay, .log = rec.log }, src);
        defer rep.deinit(gpa);
        try testing.expectEqualStrings(rec.out, rep.out);
    }
}

test "doc 95 review M2: StackOverflow inside proc.spawn never spawns an OS child or leaks aio_ops" {
    const gpa = testing.allocator;
    var aio = FakeProcAio.init(gpa);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};

    // Call `proc.spawn` at increasing recursion depth until `task.pending` hits
    // StackOverflow inside `pcall`, then verify a fresh `proc.spawn`:wait() works.
    // Because `registerOp` runs BEFORE `procSpawn`, the failing call must NOT
    // invoke `procSpawn` or leave an orphan op in `Vm.aio_ops`.
    const src: [:0]const u8 =
        \\-- Warm up task_lib once
        \\proc.spawn({"warm"}):wait()
        \\local spawned = 1
        \\local overflowed = false
        \\local function try_spawn()
        \\    local ok, res = pcall(proc.spawn, {"probe"})
        \\    if ok then
        \\        spawned = spawned + 1
        \\        return true, res
        \\    end
        \\    return false, tostring(res)
        \\end
        \\local function descend(n)
        \\    if n == 0 then return try_spawn() end
        \\    local a, b = descend(n - 1)
        \\    return a, b
        \\end
        \\-- Step up until `task.pending` inside `proc.spawn` trips StackOverflow;
        \\-- wait on each successful job at top-level depth so `res:wait()` never overflows first.
        \\local d = 1
        \\while d < 512 do
        \\    local ok, r, val = pcall(descend, d)
        \\    if not ok then break end
        \\    if r then
        \\        val:wait()
        \\    else
        \\        overflowed = string.find(val or "", "stack overflow", 1, true) ~= nil
        \\        break
        \\    end
        \\    d = d + 1
        \\end
        \\local after = proc.spawn({"after"}):wait()
        \\spawned = spawned + 1
        \\print(overflowed, spawned, after.ok)
    ;
    const r = try recordReplayAio(&aio, src);
    defer r.deinit(gpa);
    // Parse `spawned` count from output and confirm `aio.spawn_calls == spawned`
    // (zero wasted host spawns on the StackOverflow call!).
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.out, "\n"), '\t');
    try testing.expectEqualStrings("true", it.next().?);
    const lua_spawned = try std.fmt.parseInt(usize, it.next().?, 10);
    try testing.expectEqualStrings("true", it.next().?);
    try testing.expectEqual(lua_spawned, aio.spawn_calls);
}

test "doc 95 review M3: mutating or wiping a job handle table never corrupts settlement or methods" {
    const gpa = testing.allocator;

    // 1. Mutating public fields (`mutate.lua` shape + protected metatable + pipeline failure).
    {
        var aio = FakeProcAio.init(gpa);
        defer aio.deinit();
        aio.done_results = &.{ job_done_ok, .{ .stages = &pipe_exits_mid, .stdout = "out", .timed_out = false, .truncated = false } };
        const r = try recordReplayAio(&aio,
            \\local j = proc.spawn({"true"})
            \\local mt_name = getmetatable(j)
            \\local ok_setmt = pcall(setmetatable, j, {})
            \\j.program = nil
            \\j.id = "bogus"
            \\j.check = false
            \\j.pipeline = true
            \\local ok, res = pcall(j.wait, j)
            \\-- Pipeline with check=true whose public fields are clobbered still raises the proper failure table.
            \\local p = proc.spawn_pipe({{"a"}, {"b"}, {"c"}})
            \\p.programs[1] = nil
            \\p.programs = nil
            \\p.program = nil
            \\p.check = false
            \\local ok2, err2 = pcall(p.wait, p)
            \\print(mt_name, ok_setmt, ok, res.ok, ok2, err2.kind, err2.program, err2.code)
        );
        defer r.deinit(gpa);
        try testing.expectEqualStrings("job\tfalse\ttrue\ttrue\tfalse\texit\tc\t3\n", r.out);
    }

    // 2. Wiping ALL keys via `pairs(j)`: `j:poll()`, `j:kill()`, `j:close_stdout()`,
    //    and background settlement still succeed via the protected `meta_rec` (no EffectKindMismatch).
    {
        var aio = FakeProcAio.init(gpa);
        defer aio.deinit();
        aio.done_results = &.{ job_done_ok, job_done_ok };
        aio.poll_nulls_remaining = 1;
        const r = try recordReplayAio(&aio,
            \\local j1 = proc.spawn({"first", stdout = "stream"})
            \\local j2 = proc.spawn({"second"})
            \\for k in pairs(j1) do j1[k] = nil end
            \\-- `j1:kill()` and `j1:close_stdout()` and `j1:poll()` still work via protected metatable
            \\local k_ok = j1:kill("TERM")
            \\j1:close_stdout()
            \\local p1 = j1:poll()
            \\local p2 = j1:poll()
            \\local r2 = j2:wait()
            \\print(k_ok, p1 == nil, p2 ~= nil and p2.ok, r2.ok)
        );
        defer r.deinit(gpa);
        try testing.expectEqualStrings("true\ttrue\ttrue\ttrue\n", r.out);
    }
}

test "doc 95 review L1: aio.any ignores __len and __index metamethods" {
    const gpa = testing.allocator;
    var aio = FakeProcAio.init(gpa);
    defer aio.deinit();
    aio.done_results = &.{job_done_ok};
    const r = try recordReplayAio(&aio,
        \\local j = proc.spawn({"x"})
        \\local list = setmetatable({ j }, {
        \\    __len = function() return 3 end,
        \\    __index = function() return "not-an-awaitable" end,
        \\})
        \\local idx = await aio.any(list)
        \\local res = await list[idx]
        \\print(idx, res.ok)
    );
    defer r.deinit(gpa);
    try testing.expectEqualStrings("1\ttrue\n", r.out);
}

test "doc 95 review L2: aio.poll patches exact logged count when interrupted mid-drain" {
    const gpa = testing.allocator;
    const InterruptPollAio = struct {
        gpa: std.mem.Allocator,
        done_buf: []u8,
        job_id: system.AsyncHost.OpId = 0,
        try_calls: usize = 0,

        fn start(_: *anyopaque, _: system.AsyncHost.OpId, _: system.AsyncHost.Request) bool {
            return true;
        }
        fn next(_: *anyopaque) system.AsyncHost.Completion {
            return .{ .id = 0, .outcome = .interrupted };
        }
        fn tryNext(ctx: *anyopaque) ?system.AsyncHost.Completion {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.try_calls += 1;
            if (self.try_calls == 1) {
                return .{ .id = self.job_id, .outcome = .{ .bytes = self.done_buf } };
            }
            if (self.try_calls == 2) {
                return .{ .id = 0, .outcome = .interrupted };
            }
            return null;
        }
        fn procSpawn(ctx: *anyopaque, id: system.AsyncHost.OpId, _: system.ProcRequest) system.ProcSpawned {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.job_id = id;
            return .{ .job = .{ .pid = 100 } };
        }
        const vt: system.AsyncHost.VTable = .{
            .start = &start,
            .next = &next,
            .tryNext = &tryNext,
            .procSpawn = &procSpawn,
        };
    };

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    try system.encodeProcDone(gpa, job_done_ok, &encoded);
    var fake: InterruptPollAio = .{ .gpa = gpa, .done_buf = encoded.items };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
    try vm.enableAio(.{ .ctx = &fake, .vtable = &InterruptPollAio.vt });
    vm.effect_mode = .record;

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    const src: [:0]const u8 =
        \\local j = proc.spawn({"x"})
        \\j:poll()
    ;
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expectError(error.Interrupted, vm.run(chunk.proto));

    // Find the `.aio_poll` entry and assert its count was patched to 1 (not 0).
    var found_poll = false;
    var complete_count: usize = 0;
    for (vm.effect_log.entries.items) |e| {
        if (e.kind == .aio_poll) {
            found_poll = true;
            try testing.expectEqual(@as(i64, 1), e.result.value.asInt());
        } else if (e.kind == .aio_complete) {
            complete_count += 1;
        }
    }
    try testing.expect(found_poll);
    try testing.expectEqual(@as(usize, 1), complete_count);
}

test "doc 95 review L4 and L6: failed stream start aborts without cancel, and aio_ops records stay 3-slot in record and replay" {
    const gpa = testing.allocator;

    // L4: `job:read_stdout` when `host.start` returns `false` must NOT call `host.cancel`,
    // and must refund the stream-read reservation and remove the op from `aio_ops`.
    {
        const FailStartAio = struct {
            cancel_calls: usize = 0,
            fn start(_: *anyopaque, _: system.AsyncHost.OpId, _: system.AsyncHost.Request) bool {
                return false;
            }
            fn cancel(ctx: *anyopaque, _: system.AsyncHost.OpId) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.cancel_calls += 1;
            }
            fn next(_: *anyopaque) system.AsyncHost.Completion {
                unreachable;
            }
            fn procSpawn(_: *anyopaque, _: system.AsyncHost.OpId, _: system.ProcRequest) system.ProcSpawned {
                return .{ .job = .{ .pid = 77 } };
            }
            const vt: system.AsyncHost.VTable = .{
                .start = &start,
                .cancel = &cancel,
                .next = &next,
                .procSpawn = &procSpawn,
            };
        };
        var fake: FailStartAio = .{};
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.{ .proc = true, .clock = true, .files = true });
        try vm.enableAio(.{ .ctx = &fake, .vtable = &FailStartAio.vt });
        vm.effect_mode = .record;

        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        const src: [:0]const u8 =
            \\local j = proc.spawn({"x", stdout = "stream", stderr = "null"})
            \\j:read_stdout(64)
        ;
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
        defer chunk.deinit();
        try testing.expectError(error.OutOfMemory, vm.run(chunk.proto));
        try testing.expectEqual(@as(usize, 0), fake.cancel_calls);
        try testing.expectEqual(@as(u32, 1), vm.aio_inflight);
        // L6: job record in `Vm.aio_ops[1]` has length 3 (reservation kept off-heap in `vm.aio_reserved`).
        const rec_v = vm.aio_ops.?.getInt(1);
        const rec_t = @import("table.zig").Table.fromHeader(rec_v.asHeap());
        try testing.expectEqual(@as(i64, 3), rec_t.length());
        try testing.expect(rec_t.getInt(4).isNil());
        try testing.expect(vm.effect_log.aio_reserved.get(1) != null);
        try testing.expect(vm.effect_log.aio_reserved.get(2) == null);
    }

    // L6: verify `Vm.aio_ops[1]` has identical 3-slot shape in both `.record` and `.replay`.
    {
        var fake = FakeProcAio.init(gpa);
        defer fake.deinit();
        fake.done_results = &.{job_done_ok};
        const src: [:0]const u8 =
            \\local j = proc.spawn({"x"})
            \\local r = j:wait()
            \\print(r.ok)
        ;
        const rec = try run(gpa, .{ .aio = fake.host(), .mode = .record }, src);
        defer rec.deinit(gpa);

        var diags = Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();

        var vm_rep = try Vm.init(gpa);
        defer vm_rep.deinit();
        try vm_rep.enableSystem(.{ .proc = true, .clock = true, .files = true });
        try vm_rep.enableAio(null);
        try effectser.decodeInto(vm_rep.effect_log, gpa, rec.log);
        vm_rep.effect_mode = .replay;
        var ch = try compiler.compile(gpa, vm_rep.heap, src, tree.root, &diags);
        defer ch.deinit();
        // Step until `proc.spawn` has registered op 1 and before it settles.
        var step: u64 = 1;
        var checked = false;
        while (step <= 64) : (step += 1) {
            vm_rep.setSuspendCtl(.{ .after_safepoints = 1 });
            const st = if (step == 1) try vm_rep.start(ch.proto) else try vm_rep.exec();
            if (vm_rep.aio_inflight == 1) {
                const rec_v = vm_rep.aio_ops.?.getInt(1);
                const rec_t = @import("table.zig").Table.fromHeader(rec_v.asHeap());
                try testing.expectEqual(@as(i64, 3), rec_t.length());
                try testing.expect(rec_t.getInt(4).isNil());
                try testing.expectEqual(@as(usize, 0), vm_rep.effect_log.aio_reserved.count());
                checked = true;
                break;
            }
            if (st == .finished) break;
        }
        try testing.expect(checked);
    }
}

test "doc 95 Phase 5b: proc.spawn/spawn_pipe use bytes for stdin (copied eagerly), captured outputs, and streaming reads in record and replay" {
    const gpa = testing.allocator;
    // Plain byte-array tables are rejected for stdin on proc.spawn and proc.spawn_pipe.
    {
        var fake = FakeProcAio.init(gpa);
        defer fake.deinit();
        const r = try run(gpa, .{ .aio = fake.host() },
            \\local ok1, e1 = pcall(proc.spawn, { "cat", stdin = { 65, 66 } })
            \\local ok2, e2 = pcall(proc.spawn_pipe, { { "cat" }, { "cat" }, stdin = { 65, 66 } })
            \\print(ok1, string.find(e1, "bytes", 1, true) ~= nil, ok2, string.find(e2, "bytes", 1, true) ~= nil)
        );
        defer r.deinit(gpa);
        try testing.expectEqualStrings("false\ttrue\tfalse\ttrue\n", r.out);
    }

    // Real AioHost end-to-end: mutable `bytes` stdin is copied eagerly at
    // `proc.spawn` and `proc.spawn_pipe`, captured stdout/stderr/stages[i].stderr
    // and streaming read_stdout/read_stderr all return `bytes`, in record & replay.
    if (comptime proc_host.supported and @import("builtin").os.tag != .windows) {
        var threaded = io.signalSafeThreaded(gpa);
        defer threaded.deinit();
        var sys = host_system.RealSystem.init(gpa, threaded.io(), null);
        defer sys.deinit();
        var aio = aio_host.AioHost.init(gpa, threaded.io());
        defer aio.deinit();
        aio.env_sys = &sys;

        const src: [:0]const u8 =
            \\local b1 = string.encode("hello-spawn")
            \\local j1 = proc.spawn({ "/bin/sh", "-c", "cat; printf e1 >&2", stdin = b1 })
            \\b1[1] = 0x58
            \\local r1 = await j1
            \\
            \\local b2 = string.encode("hello-pipe")
            \\local j2 = proc.spawn_pipe({
            \\    { "/bin/sh", "-c", "cat; printf s1e >&2" },
            \\    { "/bin/sh", "-c", "cat; printf s2e >&2" },
            \\    stdin = b2,
            \\})
            \\b2[1] = 0x59
            \\local r2 = await j2
            \\
            \\local j3 = proc.spawn({ "/bin/sh", "-c", "printf out-s; printf err-s >&2", stdout = "stream", stderr = "stream" })
            \\local out_parts = {}
            \\local out_is_bytes = true
            \\while true do
            \\    local c = await j3:read_stdout(64)
            \\    if c == nil then break end
            \\    if type(c) ~= "bytes" then out_is_bytes = false end
            \\    out_parts[#out_parts + 1] = c:decode()
            \\end
            \\local err_parts = {}
            \\local err_is_bytes = true
            \\while true do
            \\    local c = await j3:read_stderr(64)
            \\    if c == nil then break end
            \\    if type(c) ~= "bytes" then err_is_bytes = false end
            \\    err_parts[#err_parts + 1] = c:decode()
            \\end
            \\await j3
            \\print(
            \\    type(r1.stdout), r1.stdout:decode(),
            \\    type(r1.stderr), r1.stderr:decode(),
            \\    type(r2.stdout), r2.stdout:decode(),
            \\    type(r2.stages[1].stderr), r2.stages[1].stderr:decode(),
            \\    type(r2.stages[2].stderr), r2.stages[2].stderr:decode(),
            \\    out_is_bytes, table.concat(out_parts),
            \\    err_is_bytes, table.concat(err_parts)
            \\)
        ;
        const rec = try run(gpa, .{ .aio = aio.host(), .mode = .record }, src);
        defer rec.deinit(gpa);
        try testing.expectEqualStrings(
            "bytes\thello-spawn\tbytes\te1\tbytes\thello-pipe\tbytes\ts1e\tbytes\ts2e\ttrue\tout-s\ttrue\terr-s\n",
            rec.out,
        );

        const rep = try run(gpa, .{ .mode = .replay, .log = rec.log }, src);
        defer rep.deinit(gpa);
        try testing.expectEqualStrings(rec.out, rep.out);
    }
}

test "doc 92 §8 + doc 95: MAHINA_TOKEN and MAHINA_TOKEN_ORIGIN are stripped from job API children" {
    if (!proc_host.supported or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("MAHINA_TOKEN", "secret-job-token");
    try env_map.put("MAHINA_TOKEN_ORIGIN", "https://gothab.io");
    try env_map.put("VISIBLE_VAR", "ok");
    try env_map.put("PATH", "/usr/bin:/bin");

    var threaded = io.signalSafeThreaded(gpa);
    defer threaded.deinit();
    var sys = host_system.RealSystem.init(gpa, threaded.io(), &env_map);
    defer sys.deinit();
    var aio = aio_host.AioHost.init(gpa, threaded.io());
    defer aio.deinit();
    aio.env_sys = &sys;

    const src: [:0]const u8 =
        \\local probe = 'printf "%s|%s|%s|%s" "${MAHINA_TOKEN:-UNSET}" "${MAHINA_TOKEN_ORIGIN:-UNSET}" "${VISIBLE_VAR:-UNSET}" "${EXTRA:-UNSET}"'
        \\local r_run = proc.run({ "/bin/sh", "-c", probe })
        \\local r_pipe = proc.pipe({
        \\    { "/bin/sh", "-c", probe .. "; printf ';'" },
        \\    { "/bin/sh", "-c", "cat; " .. probe },
        \\})
        \\local j_spawn = proc.spawn({ "/bin/sh", "-c", probe })
        \\local r_spawn = await j_spawn
        \\local j_spipe = proc.spawn_pipe({
        \\    { "/bin/sh", "-c", probe .. "; printf ';'" },
        \\    { "/bin/sh", "-c", "cat; " .. probe },
        \\})
        \\local r_spipe = await j_spipe
        \\local j_stream = proc.spawn({ "/bin/sh", "-c", probe, stdout = "stream" })
        \\local parts = {}
        \\while true do
        \\    local c = await j_stream:read_stdout(256)
        \\    if c == nil then break end
        \\    parts[#parts + 1] = c:decode()
        \\end
        \\await j_stream
        \\os.setenv("EXTRA", "yes")
        \\local j_after = proc.spawn({ "/bin/sh", "-c", probe })
        \\local r_after = await j_after
        \\print(
        \\    r_run.stdout:decode(),
        \\    r_pipe.stdout:decode(),
        \\    r_spawn.stdout:decode(),
        \\    r_spipe.stdout:decode(),
        \\    table.concat(parts),
        \\    r_after.stdout:decode()
        \\)
    ;

    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();
    var out = io.Writer.Allocating.init(gpa);
    defer out.deinit();
    vm.out = &out.writer;
    vm.system = sys.system();
    try vm.enableSystem(.all);
    try vm.enableAio(aio.host());

    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    try testing.expect(!diags.hasErrors());
    var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    try testing.expectEqualStrings(
        "UNSET|UNSET|ok|UNSET\t" ++
            "UNSET|UNSET|ok|UNSET;UNSET|UNSET|ok|UNSET\t" ++
            "UNSET|UNSET|ok|UNSET\t" ++
            "UNSET|UNSET|ok|UNSET;UNSET|UNSET|ok|UNSET\t" ++
            "UNSET|UNSET|ok|UNSET\t" ++
            "UNSET|UNSET|ok|yes\n",
        out.written(),
    );
    // Original CLI env map stays intact for host package commands.
    try testing.expectEqualStrings("secret-job-token", env_map.get("MAHINA_TOKEN").?);
    try testing.expectEqualStrings("https://gothab.io", env_map.get("MAHINA_TOKEN_ORIGIN").?);
}
