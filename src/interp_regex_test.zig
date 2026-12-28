//! Integration tests for the `regex` built-in library (doc 96 Phase 2):
//! - 8-mode determinism across full API & Match table shape
//! - UTF-8 code-point indexing & Unicode Simple Case Folding (`C + S`)
//! - Coroutine yield inside `re:replace(s, fn)` resumable activation
//! - `unicode_version` effect pinning (zero effects when case-sensitive)
//! - Keyframe capture/restore for `Regex`, mid-`matches`, and mid-`replace`
//! - Cache-invisible GC pacing debt (`Regex.charged` identical on hit & miss)
//! - `Vm.pollInterrupt` interruption & debugger pause/terminate mid-match
//! - LSP hover, completion, and signature help for `regex` & `require("regex")`

const std = @import("std");
const testing = std.testing;
const interp = @import("interp.zig");
const gc = @import("gc.zig");
const testutil = @import("interp_testutil.zig");
const io = @import("io.zig");
const parser = @import("parser.zig");
const compiler = @import("compiler.zig");
const diag = @import("diag.zig");
const keyframeser = @import("keyframeser.zig");
const regex = @import("regex.zig");
const value = @import("value.zig");
const Value = value.Value;
const regex_obj = @import("regex_obj.zig");
const session_mod = @import("debug/session.zig");
const dbg_testutil = @import("debug/testutil.zig");
const lsp_analysis = @import("lsp/analysis.zig");
const lsp_library = @import("lsp/library.zig");
const lsp_completion = @import("lsp/completion.zig");

const Vm = interp.Vm;

test "regex: 8-mode full API, lean Match shape, UTF-8, and CaseFolding" {
    const src: [:0]const u8 =
        \\assert(require("regex") == regex)
        \\local re = regex.compile("(\\w+)=(?:\"([^\"]*)\"|(\\S+))")
        \\assert(regex.is_regex(re))
        \\assert(not regex.is_regex("abc"))
        \\assert(type(re) == "userdata")
        \\assert(getmetatable(re) == "regex")
        \\assert(tostring(re) == "regex((\\w+)=(?:\"([^\"]*)\"|(\\S+)))")
        \\assert(re:pattern() == "(\\w+)=(?:\"([^\"]*)\"|(\\S+))")
        \\assert(re:flags() == "")
        \\assert(re:group_count() == 3)
        \\assert(#re:group_names() == 0)
        \\
        \\local m = re:find('k="v 1"')
        \\assert(m.start == 1 and m.finish == 7 and m.text == 'k="v 1"')
        \\assert(m.group_count == 3)
        \\assert(m.groups[1] == "k" and m.groups[2] == "v 1" and m.groups[3] == nil)
        \\assert(m.starts[1] == 1 and m.finishes[1] == 1)
        \\assert(m.starts[2] == 4 and m.finishes[2] == 6)
        \\assert(m.starts[3] == nil and m.finishes[3] == nil)
        \\assert(m.named == nil)
        \\
        \\-- 0-group Match table omits groups/starts/finishes/named
        \\local m0 = regex.find("\\d+", "abc123def")
        \\assert(m0.start == 4 and m0.finish == 6 and m0.text == "123")
        \\assert(m0.group_count == 0)
        \\assert(m0.groups == nil and m0.starts == nil and m0.finishes == nil and m0.named == nil)
        \\
        \\-- Named groups
        \\local nr = regex.compile("(?<k>[a-z]+)=(?<v>\\d+)", "mi")
        \\assert(nr:flags() == "im")
        \\local names = nr:group_names()
        \\assert(#names == 2 and names[1] == "k" and names[2] == "v")
        \\local nm = nr:find("FOO=42")
        \\assert(nm.named.k == "FOO" and nm.named.v == "42")
        \\
        \\-- match() returns captures or full match
        \\local a, b, c = re:match('k="v 1"')
        \\assert(a == "k" and b == "v 1" and c == nil)
        \\assert(regex.match("\\d+", "x99y") == "99")
        \\assert(regex.match("\\d+", "xyz") == nil)
        \\
        \\-- UTF-8 code-point indices and empty match
        \\local s = "café"
        \\local me = regex.find("é", s)
        \\assert(me.start == 4 and me.finish == 4 and s:sub(me.start, me.finish) == "é")
        \\local memp = regex.find("", s, 3)
        \\assert(memp.start == 3 and memp.finish == 2 and memp.text == "")
        \\assert(s:sub(memp.start, memp.finish) == "")
        \\
        \\-- Unicode Simple Case Folding C+S
        \\assert(regex.is_match("(?i)s", "ſ"))
        \\assert(regex.is_match("(?i)k", "K"))
        \\assert(regex.is_match("(?i)σ", "ς"))
        \\assert(regex.is_match("(?i)ß", "ẞ"))
        \\assert(not regex.is_match("(?i)^ß$", "ss"))
        \\assert(not regex.is_match("(?i)[^s]", "ſ"))
        \\
        \\-- matches() iterator
        \\local words = {}
        \\for wm in regex.matches("\\w+", "one two three") do
        \\    words[#words + 1] = wm.text .. "@" .. wm.start .. "-" .. wm.finish
        \\end
        \\print(table.concat(words, ","))
        \\
        \\-- replace() string template + empty-match rules + limit
        \\local r1, c1 = regex.replace("a*", "ab", "X")
        \\assert(r1 == "XbX" and c1 == 2)
        \\local r2, c2 = regex.replace("a*", "bb", "X")
        \\assert(r2 == "XbXbX" and c2 == 3)
        \\local r3, c3 = nr:replace("a=1 b=2 c=3", "$v:${k}:$$", 2)
        \\assert(r3 == "1:a:$ 2:b:$ c=3" and c3 == 2)
        \\local r4, c4 = nr:replace("a=1", "$k", 0)
        \\assert(r4 == "a=1" and c4 == 0)
        \\
        \\-- replace() function callback (string, number, nil/false keep original)
        \\local r5, c5 = regex.replace("(\\w+)=(\\d+)", "a=1 b=2 c=3", function(m)
        \\    if m.groups[1] == "b" then return nil end
        \\    if m.groups[1] == "c" then return false end
        \\    return tonumber(m.groups[2]) * 10
        \\end)
        \\assert(r5 == "10 b=2 c=3" and c5 == 3)
        \\
        \\-- split() empty match, trailing delimiter, limit
        \\local sp1 = regex.split("", "ab")
        \\assert(#sp1 == 4 and sp1[1] == "" and sp1[2] == "a" and sp1[3] == "b" and sp1[4] == "")
        \\local sp2 = regex.split(",", "a,b,")
        \\assert(#sp2 == 3 and sp2[1] == "a" and sp2[2] == "b" and sp2[3] == "")
        \\local sp3 = regex.split(",", "a,b,c,d", 2)
        \\assert(#sp3 == 2 and sp3[1] == "a" and sp3[2] == "b,c,d")
        \\
        \\-- escape()
        \\local esc = regex.escape("a.b+c*(d)?[e]{1}^$\\|")
        \\assert(regex.is_match("^" .. esc .. "$", "a.b+c*(d)?[e]{1}^$\\|"))
        \\
        \\-- Catchable error checks
        \\assert(not pcall(regex.compile, "(a)\\1"))
        \\assert(not pcall(regex.compile, "a", "z"))
        \\assert(not pcall(regex.replace, "(a)", "a", "$2"))
        \\assert(not pcall(regex.replace, "(a)", "a", "$missing"))
        \\assert(not pcall(regex.replace, "(a)", "a", "bad$"))
        \\assert(not pcall(regex.replace, "a", "a", function() return true end))
        \\assert(not pcall(regex.replace, "a", "a", "b", -1))
        \\assert(not pcall(regex.split, ",", "a,b", 0))
        \\print("OK")
    ;
    try testutil.expectProgram(src, "one@1-3,two@5-7,three@9-13\nOK\n");
}

test "regex: coroutine can yield inside regex.replace function callback" {
    const src: [:0]const u8 =
        \\local co = coroutine.create(function()
        \\    local out, n = regex.replace("\\d+", "x1y22z333", function(m)
        \\        local v = coroutine.yield(m.text)
        \\        return "[" .. v .. "]"
        \\    end)
        \\    return out, n
        \\end)
        \\local ok, v1 = coroutine.resume(co)
        \\assert(ok and v1 == "1")
        \\local ok2, v2 = coroutine.resume(co, "A")
        \\assert(ok2 and v2 == "22")
        \\local ok3, v3 = coroutine.resume(co, "B")
        \\assert(ok3 and v3 == "333")
        \\local ok4, res, cnt = coroutine.resume(co, "C")
        \\assert(ok4 and res == "x[A]y[B]z[C]" and cnt == 3)
        \\print(res, cnt)
    ;
    try testutil.expectProgram(src, "x[A]y[B]z[C]\t3\n");
}

test "regex: unicode_version effect pinned iff case-insensitive flag is active" {
    const gpa = testing.allocator;

    // Case-sensitive: zero effects recorded.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.effect_mode = .record;
        const src =
            \\local r = regex.compile("\\w+")
            \\assert(r:is_match("hello"))
            \\return regex.find("\\d+", "a123b").text
        ;
        var prog = try dbg_testutil.Program.init(gpa, &vm, src);
        defer prog.deinit();
        _ = try vm.run(prog.chunk.proto);
        try testing.expectEqual(@as(usize, 0), vm.effect_log.len());
    }

    // Case-insensitive via flags or inline (?i): pins unicode_version effect.
    for ([_][:0]const u8{
        "local r = regex.compile('abc', 'i'); return r:is_match('ABC')",
        "return regex.is_match('(?i)abc', 'ABC')",
    }) |src| {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.effect_mode = .record;
        var prog = try dbg_testutil.Program.init(gpa, &vm, src);
        defer prog.deinit();
        const res = try vm.run(prog.chunk.proto);
        try testing.expect(res.asBool());
        try testing.expect(vm.unicode_version_pinned);
        try testing.expectEqual(@as(usize, 1), vm.effect_log.len());
    }
}

test "regex: GC pacing charge is identical on cache hit and cache miss" {
    const gpa = testing.allocator;
    const pat = "(?:[a-z]+|[0-9]+|[A-Z]+){50}";

    var vm_cold = try Vm.init(gpa);
    defer vm_cold.deinit();
    var vm_warm = try Vm.init(gpa);
    defer vm_warm.deinit();

    // Warm vm_warm's off-heap cache with a one-shot call that creates NO GC Regex object.
    {
        const warm_prog = try vm_warm.regex_cache.getOrCompile(gpa, pat, .{}, null);
        warm_prog.release();
    }

    const src =
        \\local list = {}
        \\for i = 1, 20 do
        \\    list[i] = regex.compile("(?:[a-z]+|[0-9]+|[A-Z]+){50}")
        \\end
        \\return #list
    ;

    var p1 = try dbg_testutil.Program.init(gpa, &vm_cold, src);
    defer p1.deinit();
    _ = try vm_cold.run(p1.chunk.proto);

    var p2 = try dbg_testutil.Program.init(gpa, &vm_warm, src);
    defer p2.deinit();
    _ = try vm_warm.run(p2.chunk.proto);

    // Identical GC pacing debt, object ids, and collection counts regardless of cache warmth!
    try testing.expectEqual(vm_cold.heap.string_debt, vm_warm.heap.string_debt);
    try testing.expectEqual(vm_cold.heap.collections, vm_warm.heap.collections);
    try testing.expectEqual(vm_cold.heap.next_obj_id, vm_warm.heap.next_obj_id);
    try testing.expect(vm_cold.heap.string_debt > 0);
}

test "regex: keyframe capture and restore mid-matches and mid-replace" {
    const gpa = testing.allocator;

    const programs = [_][:0]const u8{
        // Live Regex + mid-matches iteration
        \\local re = regex.compile("(?<w>[a-z]+)", "i")
        \\local out = {}
        \\for m in re:matches("Alpha Beta Gamma Delta") do
        \\    out[#out + 1] = m.named.w .. ":" .. m.start
        \\end
        \\print(table.concat(out, ","))
        ,
        // Live Regex + mid-replace function callback
        \\local re = regex.compile("\\d+")
        \\local out, n = re:replace("a1b22c333d4444", function(m)
        \\    return "(" .. m.text .. "@" .. m.start .. ")"
        \\end)
        \\print(out, n)
        ,
    };

    for (programs) |src| {
        // 1. Reference uninterrupted output
        var ref_buf: [512]u8 = undefined;
        var ref_sink = io.Writer.fixed(&ref_buf);
        try testutil.runOut(src, &ref_sink);

        // 2. Suspend mid-execution, capture keyframe, restore, and resume
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf1: [512]u8 = undefined;
        var sink1 = io.Writer.fixed(&buf1);
        vm.out = &sink1;

        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var chunk = try compiler.compile(gpa, vm.heap, src, tree.root, &diags);
        defer chunk.deinit();

        vm.setSuspendCtl(.{ .after_safepoints = 25 });
        const st = try vm.start(chunk.proto);
        try testing.expect(st == .suspended);

        const snap_bytes = try keyframeser.encodeSnapshot(gpa, &vm);
        defer gpa.free(snap_bytes);

        // Confirm the cut actually captured a live HeapRegex mid-execution.
        {
            var check_arena = std.heap.ArenaAllocator.init(gpa);
            defer check_arena.deinit();
            const decoded = try keyframeser.schema.SnapshotFile.decode(check_arena.allocator(), snap_bytes);
            var has_regex = false;
            for (decoded.keyframe.objects) |o| {
                if (o.body == .HeapRegex) {
                    has_regex = true;
                    break;
                }
            }
            try testing.expect(has_regex);
        }

        const restored = try keyframeser.restore(gpa, snap_bytes, .of(src), keyframeser.NativeRegistry.base());
        defer {
            restored.deinit();
            gpa.destroy(restored);
        }
        // Round-trip byte-identity mid-execution!
        {
            const snap_bytes2 = try keyframeser.encodeSnapshot(gpa, restored);
            defer gpa.free(snap_bytes2);
            try testing.expectEqualSlices(u8, snap_bytes, snap_bytes2);
        }

        var buf2: [512]u8 = undefined;
        var sink2 = io.Writer.fixed(&buf2);
        restored.out = &sink2;
        restored.setSuspendCtl(null);
        const fin = try restored.exec();
        try testing.expect(fin == .finished);

        // Combine pre-cut output + post-restore output = uninterrupted reference!
        var combined: [512]u8 = undefined;
        const p1_len = sink1.buffered().len;
        const p2_len = sink2.buffered().len;
        @memcpy(combined[0..p1_len], sink1.buffered());
        @memcpy(combined[p1_len .. p1_len + p2_len], sink2.buffered());
        try testing.expectEqualStrings(ref_sink.buffered(), combined[0 .. p1_len + p2_len]);
    }
}

test "regex: HeapRegex snapshot restore rejects corrupt flags and bad patterns" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\local re = regex.compile("abc", "i")
        \\local bad = "("
        \\local s = 0
        \\for i = 1, 10 do s = s + i end
        \\return re:is_match("ABC"), bad, s
    ;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var prog = try dbg_testutil.Program.init(gpa, &vm, src);
    defer prog.deinit();
    vm.setSuspendCtl(.{ .after_safepoints = 12 });
    const st = try vm.start(prog.chunk.proto);
    try testing.expect(st == .suspended);

    const bytes = try keyframeser.encodeSnapshot(gpa, &vm);
    defer gpa.free(bytes);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var snap = try keyframeser.schema.SnapshotFile.decode(aa, bytes);

    // Find the HeapRegex object and the bad-pattern string "(" object.
    const objs = try aa.dupe(keyframeser.schema.HeapObject, snap.keyframe.objects);
    var regex_idx: ?usize = null;
    var bad_str_id: ?u32 = null;
    for (objs, 0..) |o, idx| {
        if (o.body == .HeapRegex) regex_idx = idx;
        if (o.body == .HeapString and std.mem.eql(u8, o.body.HeapString.bytes, "(")) {
            bad_str_id = o.id;
        }
    }
    try testing.expect(regex_idx != null);
    try testing.expect(bad_str_id != null);
    const orig = objs[regex_idx.?].body.HeapRegex;

    // 1. Corrupt flags bit -> must fail with InvalidRegex.
    objs[regex_idx.?].body.HeapRegex.flags = 0x80;
    snap.keyframe.objects = objs;
    const bad_flags_bytes = try snap.encode(gpa);
    defer gpa.free(bad_flags_bytes);
    try testing.expectError(
        error.InvalidRegex,
        keyframeser.restore(gpa, bad_flags_bytes, .of(src), keyframeser.NativeRegistry.base()),
    );

    // 2. Corrupt pattern_id pointing to invalid syntax "(" -> must fail with InvalidRegex.
    objs[regex_idx.?].body.HeapRegex = .{ .pattern_id = bad_str_id.?, .flags = orig.flags };
    const bad_pat_bytes = try snap.encode(gpa);
    defer gpa.free(bad_pat_bytes);
    try testing.expectError(
        error.InvalidRegex,
        keyframeser.restore(gpa, bad_pat_bytes, .of(src), keyframeser.NativeRegistry.base()),
    );
}

test "regex: Vm.pollInterrupt interrupts long match and cannot be caught by pcall" {
    const gpa = testing.allocator;
    var vm = try Vm.init(gpa);
    defer vm.deinit();

    // Deterministic mid-DFA interrupt (no threads/races): the native arms
    // `vm.heap.requestInterrupt()` right before entering `regex.isMatch` over
    // 12,000 bytes, so the DFA poll fires at byte 4,096 and unwinds uncatchably
    // out of `pcall`.
    const Helper = struct {
        var scanned: u64 = 0;
        fn pollCheck(raw: *anyopaque) regex.PollError!void {
            const v: *Vm = @ptrCast(@alignCast(raw));
            v.pollInterrupt() catch |e| switch (e) {
                interp.Error.Interrupted => return error.Interrupted,
                interp.Error.DebugTerminated => return error.DebugTerminated,
                else => unreachable,
            };
        }
        fn runMatch(ctx: *anyopaque, _: []const Value) anyerror!Value {
            const v: *Vm = @ptrCast(@alignCast(ctx));
            const prog = try regex.compile(v.gpa, "(a+)+b", .{}, null);
            defer prog.release();
            const subj = try v.gpa.alloc(u8, 12_000);
            defer v.gpa.free(subj);
            @memset(subj, 'a');
            v.heap.requestInterrupt();
            var st = regex.Stats{};
            defer scanned = st.dfa_bytes;
            const hit = regex.isMatch(v.gpa, prog, subj, 0, .{
                .poll = .{ .ctx = v, .check = pollCheck },
                .stats = &st,
            }) catch |e| switch (e) {
                error.Interrupted => return interp.Error.Interrupted,
                error.DebugTerminated => return interp.Error.DebugTerminated,
                error.OutOfMemory => return interp.Error.OutOfMemory,
            };
            return Value.boolean(hit);
        }
    };
    Helper.scanned = 0;
    const nat = try vm.heap.newNative(&Helper.runMatch, "test_interrupted_match");
    try vm.globals.set(vm.gpa, try vm.heap.internValue("test_interrupted_match"), Value.heap(&nat.header));

    const src: [:0]const u8 =
        \\local ok = pcall(test_interrupted_match)
        \\return ok
    ;
    var prog = try dbg_testutil.Program.init(gpa, &vm, src);
    defer prog.deinit();

    const res = vm.run(prog.chunk.proto);
    try testing.expectError(interp.Error.Interrupted, res);
    try testing.expectEqual(@as(u64, regex.Limits.poll_interval), Helper.scanned);
}

test "regex: debugger Session.nativePoll pauses, resumes, and terminates mid-match" {
    const gpa = testing.allocator;

    const Helper = struct {
        var active_session: ?*session_mod.Session = null;
        var scanned: u64 = 0;
        fn pollCheck(raw: *anyopaque) regex.PollError!void {
            const v: *Vm = @ptrCast(@alignCast(raw));
            v.pollInterrupt() catch |e| switch (e) {
                interp.Error.Interrupted => return error.Interrupted,
                interp.Error.DebugTerminated => return error.DebugTerminated,
                else => unreachable,
            };
        }
        fn runMatch(ctx: *anyopaque, _: []const Value) anyerror!Value {
            const v: *Vm = @ptrCast(@alignCast(ctx));
            const prog = try regex.compile(v.gpa, "(a+)+b", .{}, null);
            defer prog.release();
            const subj = try v.gpa.alloc(u8, 12_000);
            defer v.gpa.free(subj);
            @memset(subj, 'a');
            // Arm pause strictly inside the native before the DFA scan loop so
            // `Session.nativePoll` handles it at byte 4,096.
            active_session.?.requestPause();
            var st = regex.Stats{};
            defer scanned = st.dfa_bytes;
            const hit = regex.isMatch(v.gpa, prog, subj, 0, .{
                .poll = .{ .ctx = v, .check = pollCheck },
                .stats = &st,
            }) catch |e| switch (e) {
                error.Interrupted => return interp.Error.Interrupted,
                error.DebugTerminated => return interp.Error.DebugTerminated,
                error.OutOfMemory => return interp.Error.OutOfMemory,
            };
            return Value.boolean(hit);
        }
    };

    // 1. Pause mid-DFA-match and resume to completion (all 12,000 bytes scanned).
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        const nat = try vm.heap.newNative(&Helper.runMatch, "test_paused_match");
        try vm.globals.set(vm.gpa, try vm.heap.internValue("test_paused_match"), Value.heap(&nat.header));

        const src: [:0]const u8 = "return test_paused_match()";
        var prog = try dbg_testutil.Program.init(gpa, &vm, src);
        defer prog.deinit();

        var script: dbg_testutil.Script = .{ .gpa = gpa, .decide = &dbg_testutil.alwaysContinue };
        defer script.deinit();
        var s: session_mod.Session = undefined;
        s.attach(gpa, &vm, script.driver(), .{});
        defer s.detach();

        Helper.active_session = &s;
        Helper.scanned = 0;
        const r1 = try s.run(prog.chunk.proto);
        try testing.expect(r1.isBool() and !r1.asBool());
        try testing.expectEqual(@as(u64, 12_000), Helper.scanned);
        var saw_pause = false;
        for (script.seen.items) |st| {
            if (st.reason == .pause) saw_pause = true;
        }
        try testing.expect(saw_pause);
    }

    // 2. Pause mid-DFA-match and terminate immediately at byte 4,096.
    {
        var vm2 = try Vm.init(gpa);
        defer vm2.deinit();
        const nat = try vm2.heap.newNative(&Helper.runMatch, "test_paused_match");
        try vm2.globals.set(vm2.gpa, try vm2.heap.internValue("test_paused_match"), Value.heap(&nat.header));

        const src: [:0]const u8 = "return test_paused_match()";
        var prog = try dbg_testutil.Program.init(gpa, &vm2, src);
        defer prog.deinit();

        const TermDecide = struct {
            fn decide(_: *dbg_testutil.Script, _: *session_mod.Session, stop: session_mod.Stop) session_mod.Resume {
                if (stop.reason == .pause) return .terminate;
                return .@"continue";
            }
        };
        var sc2: dbg_testutil.Script = .{ .gpa = gpa, .decide = &TermDecide.decide };
        defer sc2.deinit();
        var s2: session_mod.Session = undefined;
        s2.attach(gpa, &vm2, sc2.driver(), .{});
        defer s2.detach();

        Helper.active_session = &s2;
        Helper.scanned = 0;
        const r2 = s2.run(prog.chunk.proto);
        try testing.expectError(interp.Error.DebugTerminated, r2);
        try testing.expectEqual(@as(u64, regex.Limits.poll_interval), Helper.scanned);
    }
}

test "regex: LSP hover, completion, and signature help for regex and require('regex')" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Direct global `regex.find`
    {
        const src = "local m = regex.find(\"a\", \"ab\")";
        var an = try lsp_analysis.analyse(a, src, &.{}, .{});
        defer an.deinit();
        const pos: u32 = @intCast(std.mem.indexOf(u8, src, "find").? + 2);
        const hov = (try lsp_library.hoverAt(a, &an, pos)).?;
        try testing.expectEqualStrings("regex.find", hov.entry.name);

        const call_pos: u32 = @intCast(std.mem.indexOf(u8, src, "\"ab\"").?);
        const call = (try lsp_library.callAt(a, &an, call_pos)).?;
        try testing.expectEqualStrings("regex.find", call.entry.name);
        try testing.expectEqual(@as(u32, 1), call.active);
    }

    // `local re = require("regex"); re.compile(`
    {
        const src = "local re = require(\"regex\")\nlocal r = re.compile(\"a\", \"i\")\nlocal x = re.";
        var an = try lsp_analysis.analyse(a, src, &.{}, .{});
        defer an.deinit();

        const hov_pos: u32 = @intCast(std.mem.indexOf(u8, src, "compile").? + 2);
        const hov = (try lsp_library.hoverAt(a, &an, hov_pos)).?;
        try testing.expectEqualStrings("regex.compile", hov.entry.name);

        const sig_pos: u32 = @intCast(std.mem.indexOf(u8, src, "\"i\"").?);
        const call = (try lsp_library.callAt(a, &an, sig_pos)).?;
        try testing.expectEqualStrings("regex.compile", call.entry.name);
        try testing.expectEqual(@as(u32, 1), call.active);

        const comp_pos: u32 = @intCast(src.len);
        const items = try lsp_completion.complete(a, &an, &.{}, .none, comp_pos);
        var saw_compile = false;
        var saw_escape = false;
        for (items) |it| {
            if (std.mem.eql(u8, it.label, "compile")) saw_compile = true;
            if (std.mem.eql(u8, it.label, "escape")) saw_escape = true;
        }
        try testing.expect(saw_compile);
        try testing.expect(saw_escape);
    }
}
