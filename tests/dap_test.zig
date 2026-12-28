//! `mahina dap` from outside the process (doc 86 §8.3, P5): each
//! `tests/dap/<name>.dap` script drives the real adapter over its stdio, and
//! everything the adapter sends is compared with `<name>.out`.
//!
//! A script is one command per line (`#` starts a comment):
//!
//!     > command {"json":"arguments"}    send a request (seq is numbered)
//!     < response command                read until this response arrives
//!     < event name                      read until this event arrives
//!     ! hold stdin                      keep the adapter's stdin open at the end
//!
//! In a request's arguments `$DIR` is the `tests/dap` directory, and
//! `$command.path.to.field` is that field of the last response to
//! `command` (`$stackTrace.body.stackFrames.0.id`), as JSON; `$event.path`
//! names the last event of that name (`$stopped.body.threadId`). When the script
//! ends, the adapter's stdin is closed (unless the script holds it, as a
//! client that keeps the pipe open after `disconnect`) and the rest of what
//! it sends is read to the end, then its exit status.
//!
//! The transcript is one line per message received, in order, as JSON
//! without `seq`, with the directory written `$DIR`. `output` events of one
//! category in a row are joined into one, since the adapter flushes output on
//! a timer and where it splits is not part of the protocol. On a difference
//! the transcript is written to `<name>.out.actual`; once it has been read
//! and found right, it becomes the new `<name>.out`.
//!
//! Linux only (raw `fork`/`execve`, as `cli_stdio_test.zig`). `build.zig`
//! runs this test in the directory the CLI was built into.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const testing = std.testing;
const json = std.json;
const dap_options = @import("dap_options");

const Allocator = std.mem.Allocator;

const exe_path: [*:0]const u8 = "./mahina";
/// How long to wait for the adapter's next message before calling it hung.
/// A guard against a hang, not a speed check.
const wait_ms: i32 = 60_000;

fn expectOk(rc: usize) !usize {
    if (linux.errno(rc) != .SUCCESS) return error.SyscallFailed;
    return rc;
}

/// The adapter process, its stdin and stdout as pipes, its stderr in a
/// memory file.
const Peer = struct {
    pid: linux.pid_t,
    to: i32,
    from: i32,
    err: i32,
    pending: std.ArrayList(u8) = .empty,
    /// `wait` has collected its status: the pid may name another process.
    reaped: bool = false,

    fn start() !Peer {
        var in_pipe: [2]i32 = undefined;
        var out_pipe: [2]i32 = undefined;
        _ = try expectOk(linux.pipe2(&in_pipe, .{ .CLOEXEC = true }));
        _ = try expectOk(linux.pipe2(&out_pipe, .{ .CLOEXEC = true }));
        const err: i32 = @intCast(try expectOk(linux.memfd_create("dap-stderr", 0)));
        var argv: [3:null]?[*:0]const u8 = @splat(null);
        argv[0] = exe_path;
        argv[1] = "dap";
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/local/bin:/usr/bin:/bin", "HOME=/tmp" };
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
        if (rc == 0) {
            _ = linux.dup2(in_pipe[0], 0);
            _ = linux.dup2(out_pipe[1], 1);
            _ = linux.dup2(err, 2);
            _ = linux.execve(exe_path, &argv, &envp);
            linux.exit(127);
        }
        _ = linux.close(in_pipe[0]);
        _ = linux.close(out_pipe[1]);
        return .{ .pid = @intCast(rc), .to = in_pipe[1], .from = out_pipe[0], .err = err };
    }

    fn deinit(self: *Peer, gpa: Allocator) void {
        if (self.to >= 0) _ = linux.close(self.to);
        _ = linux.close(self.from);
        _ = linux.close(self.err);
        self.pending.deinit(gpa);
    }

    fn send(self: *Peer, gpa: Allocator, body: []const u8) !void {
        const frame = try std.fmt.allocPrint(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        defer gpa.free(frame);
        var at: usize = 0;
        while (at < frame.len) at += try expectOk(linux.write(self.to, frame[at..].ptr, frame.len - at));
    }

    /// No more requests: the adapter reads end of input.
    fn closeInput(self: *Peer) void {
        if (self.to >= 0) _ = linux.close(self.to);
        self.to = -1;
    }

    /// The next message's body (owned), or null at the end of output.
    fn recv(self: *Peer, gpa: Allocator) !?[]u8 {
        while (true) {
            if (try self.take(gpa)) |body| return body;
            var fds = [_]linux.pollfd{.{ .fd = self.from, .events = linux.POLL.IN }};
            const ready = try expectOk(linux.poll(&fds, 1, wait_ms));
            if (ready == 0) return error.AdapterHung;
            var buf: [65536]u8 = undefined;
            const n = try expectOk(linux.read(self.from, &buf, buf.len));
            if (n == 0) {
                if (self.pending.items.len != 0) return error.TruncatedMessage;
                return null;
            }
            try self.pending.appendSlice(gpa, buf[0..n]);
        }
    }

    fn take(self: *Peer, gpa: Allocator) !?[]u8 {
        const items = self.pending.items;
        const end = std.mem.indexOf(u8, items, "\r\n\r\n") orelse return null;
        const header = items[0..end];
        const prefix = "Content-Length: ";
        if (!std.mem.startsWith(u8, header, prefix)) return error.BadHeader;
        const len = std.fmt.parseUnsigned(usize, header[prefix.len..], 10) catch return error.BadHeader;
        const start_at = end + 4;
        if (items.len < start_at + len) return null;
        const body = try gpa.dupe(u8, items[start_at .. start_at + len]);
        self.pending.replaceRangeAssumeCapacity(0, start_at + len, &.{});
        return body;
    }

    fn kill(self: *Peer) void {
        if (!self.reaped) _ = linux.kill(self.pid, .KILL);
    }

    fn wait(self: *Peer) !u8 {
        if (self.reaped) return error.AlreadyReaped;
        var status: i32 = 0;
        _ = try expectOk(linux.waitpid(self.pid, &status, 0));
        self.reaped = true;
        const s: u32 = @bitCast(status);
        if (!linux.W.IFEXITED(s)) {
            std.debug.print("dap: the adapter ended by signal {d}\n", .{linux.W.TERMSIG(s)});
            return error.EndedBySignal;
        }
        return linux.W.EXITSTATUS(s);
    }

    fn stderr(self: *Peer, gpa: Allocator) ![]u8 {
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(gpa);
        var buf: [4096]u8 = undefined;
        var at: i64 = 0;
        while (true) {
            const n = try expectOk(linux.pread(self.err, &buf, buf.len, at));
            if (n == 0) break;
            try all.appendSlice(gpa, buf[0..n]);
            at += @intCast(n);
        }
        return all.toOwnedSlice(gpa);
    }
};

/// One script's run: what was received, and the last response per command
/// and event.
const Run = struct {
    arena: Allocator,
    dir: []const u8,
    received: std.ArrayList(json.Value) = .empty,
    last: std.StringHashMapUnmanaged(json.Value) = .empty,
    seq: i64 = 0,

    /// Parse and keep one message; `output` events of one category in a
    /// row become one.
    fn note(self: *Run, body: []const u8) !json.Value {
        var v = try json.parseFromSliceLeaky(json.Value, self.arena, body, .{});
        if (v != .object) return error.NotAnObject;
        _ = v.object.orderedRemove("seq");
        const kind = v.object.get("type") orelse return error.NoType;
        if (std.mem.eql(u8, kind.string, "response")) {
            try self.last.put(self.arena, v.object.get("command").?.string, v);
        } else if (v.object.get("event")) |ev| {
            try self.last.put(self.arena, ev.string, v);
        }
        if (outputOf(v)) |o| if (self.received.items.len > 0) {
            const prev = &self.received.items[self.received.items.len - 1];
            if (outputOf(prev.*)) |p| if (std.mem.eql(u8, p.category, o.category)) {
                const joined = try std.mem.concat(self.arena, u8, &.{ p.text, o.text });
                prev.object.getPtr("body").?.object.getPtr("output").?.* = .{ .string = joined };
                return v;
            };
        };
        try self.received.append(self.arena, v);
        return v;
    }

    const Output = struct { category: []const u8, text: []const u8 };

    fn outputOf(v: json.Value) ?Output {
        const ev = v.object.get("event") orelse return null;
        if (!std.mem.eql(u8, ev.string, "output")) return null;
        const body = v.object.get("body").?.object;
        const cat = if (body.get("category")) |c| c.string else "console";
        return .{ .category = cat, .text = body.get("output").?.string };
    }

    /// `text` with `$DIR` and `$command.path` filled in.
    fn substitute(self: *Run, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != '$') {
                try out.append(self.arena, text[i]);
                i += 1;
                continue;
            }
            var j = i + 1;
            while (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_' or text[j] == '.')) j += 1;
            // A trailing '.' ends a sentence, not the path.
            while (j > i + 1 and text[j - 1] == '.') j -= 1;
            const path = text[i + 1 .. j];
            if (std.mem.eql(u8, path, "DIR")) {
                try out.appendSlice(self.arena, self.dir);
            } else {
                var it = std.mem.splitScalar(u8, path, '.');
                const command = it.next() orelse return error.BadReference;
                var cur = self.last.get(command) orelse {
                    std.debug.print("dap script: no response to `{s}` yet for ${s}\n", .{ command, path });
                    return error.BadReference;
                };
                while (it.next()) |seg| {
                    cur = switch (cur) {
                        .object => |o| o.get(seg),
                        .array => |a| if (std.fmt.parseUnsigned(usize, seg, 10)) |k| (if (k < a.items.len) a.items[k] else null) else |_| null,
                        else => null,
                    } orelse {
                        std.debug.print("dap script: ${s} names nothing\n", .{path});
                        return error.BadReference;
                    };
                }
                try out.appendSlice(self.arena, try json.Stringify.valueAlloc(self.arena, cur, .{}));
            }
            i = j;
        }
        return out.items;
    }

    /// The transcript; `status` null marks a run that failed part way.
    fn transcript(self: *Run, status: ?u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.received.items) |v| {
            const line = try json.Stringify.valueAlloc(self.arena, v, .{});
            const normal = try std.mem.replaceOwned(u8, self.arena, line, self.dir, "$DIR");
            try out.appendSlice(self.arena, normal);
            try out.append(self.arena, '\n');
        }
        if (status) |s| {
            try out.print(self.arena, "exit {d}\n", .{s});
        } else try out.appendSlice(self.arena, "(the script failed here)\n");
        return out.items;
    }
};

fn matches(v: json.Value, kind: []const u8, name: []const u8) bool {
    const t = v.object.get("type") orelse return false;
    if (!std.mem.eql(u8, t.string, kind)) return false;
    const key = if (std.mem.eql(u8, kind, "response")) "command" else "event";
    const n = v.object.get(key) orelse return false;
    return std.mem.eql(u8, n.string, name);
}

/// Run `<name>.dap`; its transcript, or an error with what went wrong
/// printed.
fn runScript(gpa: Allocator, arena: Allocator, dir: std.Io.Dir, dir_path: []const u8, name: []const u8) ![]u8 {
    const script_path = try std.fmt.allocPrint(arena, "{s}.dap", .{name});
    const script = try dir.readFileAlloc(testing.io, script_path, arena, .limited(1 << 20));
    var peer = try Peer.start();
    defer peer.deinit(gpa);
    errdefer {
        peer.kill();
        _ = peer.wait() catch {};
        if (peer.stderr(gpa)) |text| {
            defer gpa.free(text);
            if (text.len > 0) std.debug.print("dap {s}: adapter stderr:\n{s}\n", .{ name, text });
        } else |_| {}
    }
    var run: Run = .{ .arena = arena, .dir = dir_path };
    // On a failure, what arrived since the last request was sent.
    var since: usize = 0;
    errdefer {
        for (run.received.items[since..]) |v| {
            const text = json.Stringify.valueAlloc(arena, v, .{}) catch break;
            std.debug.print("dap {s}: received {s}\n", .{ name, text });
        }
        // What arrived up to the failure, to read beside the script.
        if (run.transcript(null)) |partial| {
            if (std.fmt.allocPrint(arena, "{s}.out.actual", .{name})) |actual_path| {
                dir.writeFile(testing.io, .{ .sub_path = actual_path, .data = partial }) catch {};
            } else |_| {}
        } else |_| {}
    }
    var lines = std.mem.splitScalar(u8, script, '\n');
    var line_no: usize = 0;
    var hold_stdin = false;
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        errdefer std.debug.print("dap {s}.dap:{d}: {s}\n", .{ name, line_no, line });
        if (std.mem.eql(u8, line, "! hold stdin")) {
            hold_stdin = true;
        } else if (std.mem.startsWith(u8, line, "> ")) {
            const rest = std.mem.trim(u8, line[2..], " ");
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            const command = rest[0..sp];
            const args = if (sp < rest.len) try run.substitute(std.mem.trim(u8, rest[sp..], " ")) else "{}";
            run.seq += 1;
            since = run.received.items.len;
            const body = try std.fmt.allocPrint(arena, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{s}}}", .{ run.seq, command, args });
            try peer.send(gpa, body);
        } else if (std.mem.startsWith(u8, line, "< ")) {
            var parts = std.mem.tokenizeScalar(u8, line[2..], ' ');
            const kind = parts.next() orelse return error.BadScriptLine;
            const want = parts.next() orelse return error.BadScriptLine;
            if (!std.mem.eql(u8, kind, "response") and !std.mem.eql(u8, kind, "event")) return error.BadScriptLine;
            while (true) {
                const body = (try peer.recv(gpa)) orelse return error.AdapterEnded;
                defer gpa.free(body);
                const v = try run.note(body);
                if (matches(v, kind, want)) break;
            }
        } else return error.BadScriptLine;
    }
    if (!hold_stdin) peer.closeInput();
    while (try peer.recv(gpa)) |body| {
        defer gpa.free(body);
        _ = try run.note(body);
    }
    const status = try peer.wait();
    return run.transcript(status);
}

test "doc 86 P5: mahina dap answers each tests/dap script as its transcript records" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    const dir_path = dap_options.dir;
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, dir_path, .{ .iterate = true });
    defer dir.close(testing.io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".dap")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name[0 .. entry.name.len - 4]));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    try testing.expect(names.items.len > 0);

    var failed: usize = 0;
    for (names.items) |name| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const got = runScript(gpa, arena, dir, dir_path, name) catch |e| {
            std.debug.print("dap {s}: {s}\n", .{ name, @errorName(e) });
            failed += 1;
            continue;
        };
        const out_path = try std.fmt.allocPrint(arena, "{s}.out", .{name});
        const actual_path = try std.fmt.allocPrint(arena, "{s}.out.actual", .{name});
        const want = dir.readFileAlloc(testing.io, out_path, arena, .limited(16 << 20)) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        if (std.mem.eql(u8, want, got)) {
            dir.deleteFile(testing.io, actual_path) catch {};
            continue;
        }
        failed += 1;
        try dir.writeFile(testing.io, .{ .sub_path = actual_path, .data = got });
        var want_lines = std.mem.splitScalar(u8, want, '\n');
        var got_lines = std.mem.splitScalar(u8, got, '\n');
        var n: usize = 1;
        while (true) : (n += 1) {
            const w = want_lines.next();
            const g = got_lines.next();
            if (w == null and g == null) break;
            if (w != null and g != null and std.mem.eql(u8, w.?, g.?)) continue;
            std.debug.print("dap {s}: transcript differs at line {d}\n  want: {s}\n  got:  {s}\n  (all of it: tests/dap/{s})\n", .{ name, n, w orelse "(nothing)", g orelse "(nothing)", actual_path });
            break;
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

fn sha256Hex(data: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(data);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn dapReq(peer: *Peer, gpa: Allocator, arena: Allocator, run: *Run, command: []const u8, args_json: []const u8) !json.Value {
    run.seq += 1;
    const body = try std.fmt.allocPrint(arena, "{{\"seq\":{d},\"type\":\"request\",\"command\":\"{s}\",\"arguments\":{s}}}", .{ run.seq, command, args_json });
    try peer.send(gpa, body);
    while (true) {
        const msg = (try peer.recv(gpa)) orelse return error.AdapterEnded;
        defer gpa.free(msg);
        const v = try run.note(msg);
        if (matches(v, "response", command)) return v;
    }
}

fn dapWaitEvent(peer: *Peer, gpa: Allocator, run: *Run, name: []const u8) !json.Value {
    while (true) {
        const msg = (try peer.recv(gpa)) orelse return error.AdapterEnded;
        defer gpa.free(msg);
        const v = try run.note(msg);
        if (matches(v, "event", name)) return v;
    }
}

test "doc 92 H1: mahina dap loads project packages, Rule 1 from project root, history stepBack, and restart" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    // Project with a path dependency `util` and a project-root Rule 1 helper.
    try tmp.dir.createDirPath(testing.io, "proj/sub");
    try tmp.dir.createDirPath(testing.io, "proj/deps/util");
    try tmp.dir.createDirPath(testing.io, "other_cwd");

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "proj/mahina.toml",
        .data = "version = 1\n\n[dependencies]\nutil = \"path:deps/util\"\n",
    });
    const inputs_hash = sha256Hex("mahina-lock-inputs-v1\nproject\nD 4:util path 9:deps/util\nP 9:deps/util\n");
    const lock_text = try std.fmt.allocPrint(arena,
        \\version = 1
        \\inputs = "{s}"
        \\
        \\[[package]]
        \\path = "deps/util"
        \\
    , .{inputs_hash});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/mahina-packages.lock", .data = lock_text });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/deps/util/mahina.toml", .data = "version = 1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/deps/util/init.mah", .data = "return 'DEP_UTIL'\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/helper.mah", .data = "return 'ROOT_HELPER'\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other_cwd/helper.mah", .data = "return 'WRONG_CWD'\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "proj/sub/main.mah",
        .data =
        \\local u = require("util")
        \\local h = require("helper.mah")
        \\local out = u .. ":" .. h
        \\print(out)
        ,
    });

    const prog_abs = try std.fmt.allocPrint(arena, "{s}/proj/sub/main.mah", .{root_abs});
    const cwd_abs = try std.fmt.allocPrint(arena, "{s}/other_cwd", .{root_abs});
    const launch_args = try std.fmt.allocPrint(
        arena,
        "{{\"program\":{f},\"cwd\":{f},\"verifyFrontier\":true}}",
        .{ json.fmt(prog_abs, .{}), json.fmt(cwd_abs, .{}) },
    );

    // 1. Successful launch from a different cwd: Rule 1 uses project root,
    // Rule 3 loads `util`, history stepBack works across the require, and
    // `restart` re-installs the package map cleanly.
    {
        var peer = try Peer.start();
        defer peer.deinit(gpa);
        var run: Run = .{ .arena = arena, .dir = root_abs };

        _ = try dapReq(&peer, gpa, arena, &run, "initialize", "{}");
        const launch_res = try dapReq(&peer, gpa, arena, &run, "launch", launch_args);
        if (!launch_res.object.get("success").?.bool) {
            std.debug.print("dap launch failed: {s}\n", .{if (launch_res.object.get("message")) |m| m.string else "(no message)"});
            return error.TestUnexpectedResult;
        }
        _ = try dapReq(&peer, gpa, arena, &run, "configurationDone", "{}");

        // End stop (history is on by default): stdout has the dep + project-root Rule 1 result.
        _ = try dapWaitEvent(&peer, gpa, &run, "stopped");

        // Step back through history across the package requires.
        _ = try dapReq(&peer, gpa, arena, &run, "stepBack", "{\"threadId\":1}");
        _ = try dapWaitEvent(&peer, gpa, &run, "stopped");
        const eval_res = try dapReq(&peer, gpa, arena, &run, "evaluate", "{\"expression\":\"out\",\"context\":\"watch\"}");
        try testing.expect(eval_res.object.get("success").?.bool);
        try testing.expect(std.mem.indexOf(u8, eval_res.object.get("body").?.object.get("result").?.string, "DEP_UTIL:ROOT_HELPER") != null);

        // Restart: rebuilds VM, reloads project packages, and runs cleanly again.
        const restart_res = try dapReq(&peer, gpa, arena, &run, "restart", "{}");
        try testing.expect(restart_res.object.get("success").?.bool);
        _ = try dapWaitEvent(&peer, gpa, &run, "stopped");
        _ = try dapReq(&peer, gpa, arena, &run, "continue", "{\"threadId\":1}");
        _ = try dapWaitEvent(&peer, gpa, &run, "terminated");
        _ = try dapReq(&peer, gpa, arena, &run, "disconnect", "{}");
        peer.closeInput();
        while (try peer.recv(gpa)) |body| {
            defer gpa.free(body);
            _ = try run.note(body);
        }
        try testing.expectEqual(@as(u8, 0), try peer.wait());

        // Count stdout events: both runs printed DEP_UTIL:ROOT_HELPER (never WRONG_CWD).
        var stdout_all: std.ArrayList(u8) = .empty;
        for (run.received.items) |v| {
            if (Run.outputOf(v)) |o| {
                if (std.mem.eql(u8, o.category, "stdout")) try stdout_all.appendSlice(arena, o.text);
            }
        }
        try testing.expectEqualStrings("DEP_UTIL:ROOT_HELPER\nDEP_UTIL:ROOT_HELPER\n", stdout_all.items);
    }

    // 2. Missing lockfile fails `launch` with "run `mahina install`".
    {
        try tmp.dir.deleteFile(testing.io, "proj/mahina-packages.lock");
        var peer = try Peer.start();
        defer peer.deinit(gpa);
        var run: Run = .{ .arena = arena, .dir = root_abs };

        _ = try dapReq(&peer, gpa, arena, &run, "initialize", "{}");
        const launch_res = try dapReq(&peer, gpa, arena, &run, "launch", launch_args);
        try testing.expect(!launch_res.object.get("success").?.bool);
        const msg = launch_res.object.get("message").?.string;
        try testing.expect(std.mem.indexOf(u8, msg, "run `mahina install`") != null);
        _ = try dapReq(&peer, gpa, arena, &run, "disconnect", "{}");
        peer.closeInput();
        while (try peer.recv(gpa)) |body| {
            defer gpa.free(body);
            _ = try run.note(body);
        }
        try testing.expectEqual(@as(u8, 0), try peer.wait());
    }
}
