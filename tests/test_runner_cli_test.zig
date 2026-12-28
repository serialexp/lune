//! End-to-end CLI tests for `mahina test` and standalone `mahina foo_test.mah`
//! (doc 96 §3.1–§3.6).
//!
//! `build.zig` runs this test in the directory the CLI was built into (`./mahina`).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const exe_path: []const u8 = if (builtin.os.tag == .windows) ".\\mahina.exe" else "./mahina";

fn runMahina(argv: []const []const u8, cwd_path: ?[]const u8) !std.process.RunResult {
    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(testing.allocator);
    try full.append(testing.allocator, exe_path);
    try full.appendSlice(testing.allocator, argv);
    return std.process.run(testing.allocator, testing.io, .{
        .argv = full.items,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
    });
}

fn freeRun(res: std.process.RunResult) void {
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
}

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |c| c,
        else => null,
    };
}

fn writeText(dir: std.Io.Dir, rel: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| {
        try dir.createDirPath(testing.io, parent);
    }
    try dir.writeFile(testing.io, .{ .sub_path = rel, .data = content });
}

test "mahina test: discovery, skip dirs, filter, list, verbose, json, parallel" {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_abs);

    // Matching files
    try writeText(tmp.dir, "a_test.mah",
        \\local t = require("testing")
        \\t.test("add", function()
        \\    print("hello from add")
        \\    t.eq(1 + 2, 3)
        \\end)
        \\t.skip("deferred", function()
        \\    t.fail("must not run")
        \\end)
    );
    try writeText(tmp.dir, "sub/test_b.mah",
        \\local t = require("testing")
        \\t.test("async sleep", async function()
        \\    await aio.sleep(0.001)
        \\    t.ok(true)
        \\end)
        \\t.test("skip body", function()
        \\    t.skip("optional")
        \\end)
    );
    // Must be ignored by discovery
    try writeText(tmp.dir, "helper.mah", "error('should not run')\n");
    try writeText(tmp.dir, "ignored_test.lua", "error('should not run')\n");
    try writeText(tmp.dir, ".hidden/bad_test.mah", "error('should not run')\n");
    try writeText(tmp.dir, "node_modules/bad_test.mah", "error('should not run')\n");
    // Built-in `testing` must not be shadowed by a local ./testing.mah!
    try writeText(tmp.dir, "testing.mah", "error('local testing.mah must not shadow builtin')\n");

    const exe_abs = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, exe_path, testing.allocator);
    defer testing.allocator.free(exe_abs);

    // 1. Default discovery with -j 2
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "-j", "2", tmp_abs },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "2 passed, 0 failed, 2 skipped (2 files") != null);
        // Non-verbose suppresses captured stdout on pass
        try testing.expect(std.mem.indexOf(u8, res.stdout, "hello from add") == null);
    }

    // 2. --verbose includes captured stdout on pass
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "-v", tmp_abs },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "hello from add") != null);
    }

    // 3. --list with -f filter (repeatable OR)
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--list", "-f", "add", "-f", "async", tmp_abs },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "a_test.mah::add") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "test_b.mah::async sleep") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "skip body") == null);
    }

    // 4. --format json produces parseable JSONL with summary
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--format", "json", tmp_abs },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        var saw_summary = false;
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer parsed.deinit();
            const ev = parsed.value.object.get("event").?.string;
            if (std.mem.eql(u8, ev, "summary")) {
                try testing.expectEqual(@as(i64, 2), parsed.value.object.get("passed").?.integer);
                try testing.expectEqual(@as(i64, 0), parsed.value.object.get("failed").?.integer);
                try testing.expectEqual(@as(i64, 2), parsed.value.object.get("skipped").?.integer);
                saw_summary = true;
            }
        }
        try testing.expect(saw_summary);
    }
}

test "mahina test: failure, crash isolation, fail-fast, timeout, and standalone exit codes" {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_abs);

    const exe_abs = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, exe_path, testing.allocator);
    defer testing.allocator.free(exe_abs);

    try writeText(tmp.dir, "pass_test.mah",
        \\local t = require("testing")
        \\t.test("ok", function() t.eq(1, 1) end)
    );
    try writeText(tmp.dir, "fail_test.mah",
        \\local t = require("testing")
        \\t.test("boom", function()
        \\    print("diagnostic output before fail")
        \\    t.eq(1, 2)
        \\end)
        \\t.test("after boom", function()
        \\    t.ok(true)
        \\end)
    );
    try writeText(tmp.dir, "crash_test.mah",
        \\local t = require("testing")
        \\t.test("exit mid test", function()
        \\    os.exit(2)
        \\end)
    );
    try writeText(tmp.dir, "hang_test.mah",
        \\local t = require("testing")
        \\t.test("infinite loop", function()
        \\    local i = 0
        \\    while true do i = i + 1 end
        \\end)
    );
    try writeText(tmp.dir, "exit42_test.mah",
        \\local t = require("testing")
        \\t.test("fail then custom exit", function() t.fail("nope") end)
        \\os.exit(42)
    );

    const pass_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "pass_test.mah" });
    defer testing.allocator.free(pass_p);
    const fail_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "fail_test.mah" });
    defer testing.allocator.free(fail_p);
    const crash_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "crash_test.mah" });
    defer testing.allocator.free(crash_p);
    const hang_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "hang_test.mah" });
    defer testing.allocator.free(hang_p);
    const exit42_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "exit42_test.mah" });
    defer testing.allocator.free(exit42_p);

    // 1. Crash isolation: crash_test exits 2, pass_test still runs and passes
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", crash_p, pass_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "PASS ") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "1 passed") != null);
    }

    // 2. Fail-fast inside file: stops after first failure, shows captured output on fail
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "-x", fail_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "diagnostic output before fail") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "0 passed, 1 failed") != null);
    }

    // 3. --timeout 1 gracefully interrupts an infinite loop via VM interrupt
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--timeout", "1", "--format", "json", hang_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"timed_out\":true") != null or
            std.mem.indexOf(u8, res.stdout, "timed out") != null);
    }

    // 4. Standalone `mahina <file>`: exit 0 on pass, exit 1 on fail, explicit os.exit(42) wins
    {
        const r_pass = try runMahina(&.{pass_p}, null);
        defer freeRun(r_pass);
        try testing.expectEqual(@as(?u8, 0), exitCode(r_pass.term));

        const r_fail = try runMahina(&.{fail_p}, null);
        defer freeRun(r_fail);
        try testing.expectEqual(@as(?u8, 1), exitCode(r_fail.term));
        try testing.expect(std.mem.indexOf(u8, r_fail.stderr, "FAIL ") != null);

        const r_42 = try runMahina(&.{exit42_p}, null);
        defer freeRun(r_42);
        try testing.expectEqual(@as(?u8, 42), exitCode(r_42.term));
    }
}

fn appendDapFrame(buf: *std.ArrayList(u8), body: []const u8) !void {
    var hdr: [64]u8 = undefined;
    const h = try std.fmt.bufPrint(&hdr, "Content-Length: {d}\r\n\r\n", .{body.len});
    try buf.appendSlice(testing.allocator, h);
    try buf.appendSlice(testing.allocator, body);
}

fn runDapSession(exe_abs: []const u8, init_frames: []const u8, wait_for: []const u8, end_frames: []const u8) ![]u8 {
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ exe_abs, "dap" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(testing.io);

    try child.stdin.?.writeStreamingAll(testing.io, init_frames);

    var acc: std.ArrayList(u8) = .empty;
    errdefer acc.deinit(testing.allocator);

    var chunk: [4096]u8 = undefined;
    while (std.mem.indexOf(u8, acc.items, wait_for) == null) {
        const bufs = [_][]u8{&chunk};
        const n = child.stdout.?.readStreaming(testing.io, &bufs) catch break;
        if (n == 0) break;
        try acc.appendSlice(testing.allocator, chunk[0..n]);
    }

    if (end_frames.len > 0) {
        try child.stdin.?.writeStreamingAll(testing.io, end_frames);
    }
    child.stdin.?.close(testing.io);
    child.stdin = null;

    while (true) {
        const bufs = [_][]u8{&chunk};
        const n = child.stdout.?.readStreaming(testing.io, &bufs) catch break;
        if (n == 0) break;
        try acc.appendSlice(testing.allocator, chunk[0..n]);
    }

    var err_buf: [1024]u8 = undefined;
    var err_reader = child.stderr.?.reader(testing.io, &err_buf);
    const stderr = try err_reader.interface.allocRemaining(testing.allocator, .limited(1024 * 1024));
    testing.allocator.free(stderr);

    _ = try child.wait(testing.io);
    return acc.toOwnedSlice(testing.allocator);
}

test "mahina test: --record saves failing and timed-out runs, skips passing, replays via DAP, refuses modified source" {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_abs);

    const exe_abs = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, exe_path, testing.allocator);
    defer testing.allocator.free(exe_abs);

    try writeText(tmp.dir, "pass_test.mah",
        \\local t = require("testing")
        \\t.test("ok", function()
        \\    t.eq(2 + 2, 4)
        \\end)
    );
    try writeText(tmp.dir, "fail_rand_test.mah",
        \\local t = require("testing")
        \\t.test("nondet fail", function()
        \\    local r = math.random()
        \\    local c = os.clock()
        \\    local tag = "RAND=" .. tostring(r) .. " CLOCK=" .. tostring(c)
        \\    print(tag)
        \\    t.fail(tag)
        \\end)
    );
    try writeText(tmp.dir, "hang_rec_test.mah",
        \\local t = require("testing")
        \\t.test("spin", function()
        \\    local i = 0
        \\    while true do i = i + 1 end
        \\end)
    );

    const pass_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "pass_test.mah" });
    defer testing.allocator.free(pass_p);
    const fail_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "fail_rand_test.mah" });
    defer testing.allocator.free(fail_p);
    const hang_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "hang_rec_test.mah" });
    defer testing.allocator.free(hang_p);
    const rec_pass_dir = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "rec_pass" });
    defer testing.allocator.free(rec_pass_dir);
    const rec_fail_dir = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "rec_fail" });
    defer testing.allocator.free(rec_fail_dir);
    const rec_hang_dir = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "rec_hang" });
    defer testing.allocator.free(rec_hang_dir);

    // 1. Passing file with --record creates zero files/dirs under --record-dir.
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--record", "--record-dir", rec_pass_dir, pass_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(testing.io, rec_pass_dir, .{}));
    }

    // 2. Failing file with --record saves effects.mahinaeff + run.json, prints hints, captures RAND=...
    var saved_rec_dir: []u8 = undefined;
    var recorded_rand_line: []u8 = undefined;
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--record", "--record-dir", rec_fail_dir, "--format", "json", fail_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));

        var found_dir: ?[]u8 = null;
        errdefer if (found_dir) |d| testing.allocator.free(d);
        var found_rand: ?[]u8 = null;
        errdefer if (found_rand) |r| testing.allocator.free(r);
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer parsed.deinit();
            const ev = parsed.value.object.get("event").?.string;
            if (std.mem.eql(u8, ev, "case_fail")) {
                if (parsed.value.object.get("message")) |msg| {
                    if (std.mem.indexOf(u8, msg.string, "RAND=")) |idx| {
                        const rest = msg.string[idx..];
                        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                        found_rand = try testing.allocator.dupe(u8, rest[0..nl]);
                    }
                }
            } else if (std.mem.eql(u8, ev, "file_done")) {
                if (parsed.value.object.get("recording_dir")) |rd| {
                    found_dir = try testing.allocator.dupe(u8, rd.string);
                }
            }
        }
        try testing.expect(found_dir != null);
        try testing.expect(found_rand != null);
        saved_rec_dir = found_dir.?;
        recorded_rand_line = found_rand.?;
    }
    defer testing.allocator.free(saved_rec_dir);
    defer testing.allocator.free(recorded_rand_line);

    // Also verify human output prints recording + viz + DAP hints.
    {
        const rec_human_dir = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "rec_human" });
        defer testing.allocator.free(rec_human_dir);
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--record", "--record-dir", rec_human_dir, fail_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "recording: ") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "mahina viz --replay ") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "effectsFile") != null);
    }

    // Verify run.json fields and effects.mahinaeff existence.
    {
        const man_path = try std.fs.path.join(testing.allocator, &.{ saved_rec_dir, "run.json" });
        defer testing.allocator.free(man_path);
        const eff_path = try std.fs.path.join(testing.allocator, &.{ saved_rec_dir, "effects.mahinaeff" });
        defer testing.allocator.free(eff_path);

        const man_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, man_path, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(man_bytes);
        const eff_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, eff_path, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(eff_bytes);
        try testing.expect(eff_bytes.len > 0);

        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, man_bytes, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try testing.expectEqual(@as(i64, 1), obj.get("schema").?.integer);
        try testing.expectEqual(false, obj.get("timed_out").?.bool);
        const failed_cases = obj.get("failed_cases").?.array.items;
        try testing.expectEqual(@as(usize, 1), failed_cases.len);
        try testing.expect(failed_cases[0].object.get("fail_safepoint").?.integer > 0);
        try testing.expect(obj.get("sources").?.array.items.len >= 1);
    }

    // 3. Timeout with --record gracefully interrupts and STILL saves recording with timed_out=true.
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--timeout", "1", "--record", "--record-dir", rec_hang_dir, "--format", "json", hang_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));

        var hang_rec: ?[]u8 = null;
        defer if (hang_rec) |h| testing.allocator.free(h);
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.object.get("event").?.string, "file_done")) {
                if (parsed.value.object.get("recording_dir")) |rd| {
                    hang_rec = try testing.allocator.dupe(u8, rd.string);
                }
            }
        }
        try testing.expect(hang_rec != null);
        const man_path = try std.fs.path.join(testing.allocator, &.{ hang_rec.?, "run.json" });
        defer testing.allocator.free(man_path);
        const man_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, man_path, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(man_bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, man_bytes, .{});
        defer parsed.deinit();
        try testing.expectEqual(true, parsed.value.object.get("timed_out").?.bool);
        const hang_cases = parsed.value.object.get("failed_cases").?.array.items;
        try testing.expect(hang_cases.len >= 1);
        try testing.expect(hang_cases[0].object.get("fail_safepoint").?.integer > 0);
    }

    // 4. Replay the failing test via `mahina dap` with recordingDir:
    //    reproduces the exact recorded RAND/CLOCK output and stops at fail_safepoint!
    {
        var reqs: std.ArrayList(u8) = .empty;
        defer reqs.deinit(testing.allocator);

        var rec_escaped: std.ArrayList(u8) = .empty;
        defer rec_escaped.deinit(testing.allocator);
        for (saved_rec_dir) |c| {
            if (c == '\\' or c == '"') try rec_escaped.append(testing.allocator, '\\');
            try rec_escaped.append(testing.allocator, c);
        }
        const launch_body = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"seq\":2,\"type\":\"request\",\"command\":\"launch\",\"arguments\":{{\"recordingDir\":\"{s}\"}}}}",
            .{rec_escaped.items},
        );
        defer testing.allocator.free(launch_body);

        try appendDapFrame(&reqs, "{\"seq\":1,\"type\":\"request\",\"command\":\"initialize\",\"arguments\":{\"adapterID\":\"mahina\"}}");
        try appendDapFrame(&reqs, launch_body);
        try appendDapFrame(&reqs, "{\"seq\":3,\"type\":\"request\",\"command\":\"configurationDone\"}");

        var end_reqs: std.ArrayList(u8) = .empty;
        defer end_reqs.deinit(testing.allocator);
        try appendDapFrame(&end_reqs, "{\"seq\":4,\"type\":\"request\",\"command\":\"disconnect\"}");

        const dap_out = try runDapSession(exe_abs, reqs.items, "\"event\":\"stopped\"", end_reqs.items);
        defer testing.allocator.free(dap_out);

        // Must emit a stopped event (at fail_safepoint) and reproduce exact recorded RAND=... CLOCK=...
        try testing.expect(std.mem.indexOf(u8, dap_out, "\"success\":true,\"command\":\"launch\"") != null);
        try testing.expect(std.mem.indexOf(u8, dap_out, "\"event\":\"stopped\"") != null);
        try testing.expect(std.mem.indexOf(u8, dap_out, recorded_rand_line) != null);
    }

    // 5. Modify the failing test source on disk: both `mahina viz --replay` and `mahina dap` MUST refuse!
    try writeText(tmp.dir, "fail_rand_test.mah", "-- modified after recording\n");
    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "viz", "--replay", saved_rec_dir },
        });
        defer freeRun(res);
        try testing.expect(exitCode(res.term) != 0);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "fail_rand_test.mah") != null);
    }
    {
        var reqs: std.ArrayList(u8) = .empty;
        defer reqs.deinit(testing.allocator);

        var rec_escaped: std.ArrayList(u8) = .empty;
        defer rec_escaped.deinit(testing.allocator);
        for (saved_rec_dir) |c| {
            if (c == '\\' or c == '"') try rec_escaped.append(testing.allocator, '\\');
            try rec_escaped.append(testing.allocator, c);
        }
        const launch_body = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"seq\":2,\"type\":\"request\",\"command\":\"launch\",\"arguments\":{{\"recordingDir\":\"{s}\"}}}}",
            .{rec_escaped.items},
        );
        defer testing.allocator.free(launch_body);

        try appendDapFrame(&reqs, "{\"seq\":1,\"type\":\"request\",\"command\":\"initialize\",\"arguments\":{\"adapterID\":\"mahina\"}}");
        try appendDapFrame(&reqs, launch_body);

        var end_reqs: std.ArrayList(u8) = .empty;
        defer end_reqs.deinit(testing.allocator);
        try appendDapFrame(&end_reqs, "{\"seq\":3,\"type\":\"request\",\"command\":\"disconnect\"}");

        const dap_out = try runDapSession(exe_abs, reqs.items, "\"command\":\"launch\"", end_reqs.items);
        defer testing.allocator.free(dap_out);
        try testing.expect(std.mem.indexOf(u8, dap_out, "\"success\":false,\"command\":\"launch\"") != null);
        try testing.expect(std.mem.indexOf(u8, dap_out, "fail_rand_test.mah") != null);
    }
}

test "mahina test: strips MAHINA_TOKEN from workers and interrupts async proc.spawn on timeout" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const exe_abs = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, exe_path, testing.allocator);
    defer testing.allocator.free(exe_abs);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_abs);

    // 1. Verify MAHINA_TOKEN & MAHINA_TOKEN_ORIGIN are absent in worker OS env, os.getenv, proc.run, and proc.spawn.
    try writeText(tmp.dir, "token_env_test.mah",
        \\local T = require("testing")
        \\T.test("tokens hidden from worker and children", async function()
        \\    T.eq(os.getenv("MAHINA_TOKEN"), nil)
        \\    T.eq(os.getenv("MAHINA_TOKEN_ORIGIN"), nil)
        \\    T.eq(os.getenv("MAHINA_TEST_VISIBLE"), "yes")
        \\    local r1 = proc.run({ "sh", "-c", "printf '%s|%s|%s' \"$MAHINA_TOKEN\" \"$MAHINA_TOKEN_ORIGIN\" \"$MAHINA_TEST_VISIBLE\"" })
        \\    T.eq(r1.code, 0)
        \\    T.eq(r1.stdout:decode("replace"), "||yes")
        \\    local job = proc.spawn({ "sh", "-c", "printf '%s|%s|%s' \"$MAHINA_TOKEN\" \"$MAHINA_TOKEN_ORIGIN\" \"$MAHINA_TEST_VISIBLE\"" })
        \\    local r2 = await job:wait()
        \\    T.eq(r2.code, 0)
        \\    T.eq(r2.stdout:decode("replace"), "||yes")
        \\    -- Also verify aio.any works inside an async test.
        \\    local winner = await aio.any({ aio.sleep(0.01), aio.sleep(5) })
        \\    T.eq(winner, 1)
        \\end)
        \\
    );
    const token_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "token_env_test.mah" });
    defer testing.allocator.free(token_p);

    {
        var env = std.process.Environ.Map.init(testing.allocator);
        defer env.deinit();
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        try env.put("MAHINA_TOKEN", "secret-tok-123");
        try env.put("MAHINA_TOKEN_ORIGIN", "https://registry.example");
        try env.put("MAHINA_TEST_VISIBLE", "yes");

        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", token_p },
            .environ_map = &env,
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 0), exitCode(res.term));
        try testing.expect(std.mem.indexOf(u8, res.stdout, "1 passed, 0 failed") != null);
    }

    // 2. Verify a test blocked in `await proc.spawn({"sleep", "60"}):wait()` interrupts gracefully
    //    on `--timeout 1 --record`, saves run.json with timed_out=true, and tears down its child.
    try writeText(tmp.dir, "async_proc_hang_test.mah",
        \\local T = require("testing")
        \\T.test("hangs awaiting proc.spawn", async function()
        \\    local j = proc.spawn({ "sleep", "60" })
        \\    await j:wait()
        \\end)
        \\
    );
    const hang_p = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "async_proc_hang_test.mah" });
    defer testing.allocator.free(hang_p);
    const rec_dir = try std.fs.path.join(testing.allocator, &.{ tmp_abs, "rec_async_hang" });
    defer testing.allocator.free(rec_dir);

    {
        const res = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ exe_abs, "test", "--timeout", "1", "--record", "--record-dir", rec_dir, "--format", "json", hang_p },
        });
        defer freeRun(res);
        try testing.expectEqual(@as(?u8, 1), exitCode(res.term));

        var saved_rec: ?[]u8 = null;
        defer if (saved_rec) |s| testing.allocator.free(s);
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.object.get("event").?.string, "file_done")) {
                if (parsed.value.object.get("recording_dir")) |rd| {
                    saved_rec = try testing.allocator.dupe(u8, rd.string);
                }
            }
        }
        try testing.expect(saved_rec != null);
        const man_path = try std.fs.path.join(testing.allocator, &.{ saved_rec.?, "run.json" });
        defer testing.allocator.free(man_path);
        const man_bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, man_path, testing.allocator, .limited(1024 * 1024));
        defer testing.allocator.free(man_bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, man_bytes, .{});
        defer parsed.deinit();
        try testing.expectEqual(true, parsed.value.object.get("timed_out").?.bool);
    }
}
