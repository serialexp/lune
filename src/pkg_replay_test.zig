//! Doc 92 §5.5: recording, keyframe/effect serialization, replay without
//! manifests or disk, and untrusted-input validation for PackageMap,
//! LoadedChunk.owner, and in-flight `.require` activations.

const std = @import("std");
const testing = std.testing;

const interp = @import("interp.zig");
const compiler = @import("compiler.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const io_mod = @import("io.zig");
const pkg_map = @import("pkg_map.zig");
const pkg = @import("pkg.zig");
const effectser = @import("effectser.zig");
const effectlog = @import("effectlog.zig");
const keyframeser = @import("keyframeser.zig");
const native_act = @import("native_act.zig");
const value = @import("value.zig");

const Vm = interp.Vm;
const Value = value.Value;
const schema = keyframeser.schema;

fn compileChunk(gpa: std.mem.Allocator, heap: *@import("gc.zig").Heap, source: [:0]const u8, name: []const u8) !compiler.Chunk {
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    if (diags.hasErrors()) return error.ParseFailed;
    const chunk = try compiler.compileWithOptions(gpa, heap, source, tree.root, &diags, .{
        .known_globals = &interp.builtin_global_names,
        .chunk_name = name,
    });
    if (diags.hasErrors()) return error.CompileFailed;
    return chunk;
}

const MemFile = struct {
    owner: pkg_map.OwnerId,
    rel_path: []const u8,
    content: []const u8,
};

const MemReader = struct {
    files: []const MemFile,
    reads: usize = 0,

    fn readFn(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel_path: []const u8) pkg_map.ReadResult {
        const self: *MemReader = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        for (self.files) |f| {
            if (f.owner == owner and std.mem.eql(u8, f.rel_path, rel_path)) return .{ .found = f.content };
        }
        return .not_found;
    }

    fn reader(self: *MemReader) pkg_map.PackageReader {
        return .{ .ctx = self, .read = &readFn };
    }
};

fn writeFile(dir: std.Io.Dir, io: std.Io, sub: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| {
        try dir.createDirPath(io, parent);
    }
    try dir.writeFile(io, .{ .sub_path = sub, .data = content });
}

test "pkg_replay: EffectFile and Keyframe replay identically after packages folder is deleted" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const root_toml =
        \\version = 1
        \\
        \\[dependencies]
        \\a = "path:packages/dep_a"
        \\
    ;
    const dep_a_toml =
        \\version = 1
        \\
        \\[dependencies]
        \\b = "path:../dep_b"
        \\
    ;
    const dep_a_init =
        \\local h = require("./helper.mah")
        \\local b = require("b")
        \\local dyn = load("return require('b').tag")
        \\return { from_h = h.val, from_b = b.tag, from_load = dyn() }
        \\
    ;
    const dep_a_helper = "return { val = 'HELP' }\n";
    const dep_b_init = "return { tag = 'B_TAG' }\n";
    const main_src: [:0]const u8 =
        \\local a = require("a")
        \\local x = a.from_h .. ":" .. a.from_b .. ":" .. a.from_load
        \\local a2 = require("a")
        \\print(x, a == a2, package.loaded["path:packages/dep_a:init.mah"] == a, package.loaded["a"] == nil)
        \\
    ;

    try writeFile(tmp.dir, io, "mahina.toml", root_toml);
    try writeFile(tmp.dir, io, "packages/dep_a/mahina.toml", dep_a_toml);
    try writeFile(tmp.dir, io, "packages/dep_a/init.mah", dep_a_init);
    try writeFile(tmp.dir, io, "packages/dep_a/helper.mah", dep_a_helper);
    try writeFile(tmp.dir, io, "packages/dep_b/init.mah", dep_b_init);
    try writeFile(tmp.dir, io, "main.mah", main_src);

    // Build a valid lockfile using the real lockfile writer + inputs hash.
    var p_root = try pkg.manifest.parseOwned(gpa, root_toml, .project);
    defer p_root.deinit();
    var p_a = try pkg.manifest.parseOwned(gpa, dep_a_toml, .project);
    defer p_a.deinit();
    const m_root = p_root.result.ok;
    const m_a = p_a.result.ok;

    const hash = try pkg.lockfile.computeInputsHash(gpa, .{
        .dependencies = m_root.dependencies,
        .registries = m_root.registries,
    }, &.{
        .{ .path = "packages/dep_a", .inputs = .{
            .dependencies = m_a.dependencies,
            .registries = m_a.registries,
        } },
        .{ .path = "packages/dep_b", .inputs = .{} },
    });
    const lock_bytes = try pkg.lockfile.write(gpa, .{
        .inputs = hash,
        .entries = &.{
            .{ .path = .{
                .path = "packages/dep_a",
                .deps = &.{.{ .key = "b", .target = .{ .path = "packages/dep_b" } }},
            } },
            .{ .path = .{
                .path = "packages/dep_b",
                .deps = &.{},
            } },
        },
    });
    defer gpa.free(lock_bytes);
    try writeFile(tmp.dir, io, "mahina-packages.lock", lock_bytes);

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const main_abs = try std.fs.path.join(gpa, &.{ root_abs, "main.mah" });
    defer gpa.free(main_abs);

    // --- Record run ---
    var rec_out_buf: [1024]u8 = undefined;
    var rec_out = io_mod.Writer.fixed(&rec_out_buf);
    var eff_bytes: []u8 = undefined;
    var mid_snap: []u8 = undefined;
    var mid_cursor: usize = 0;

    {
        var loaded = try pkg.project.loadForScript(gpa, io, main_abs, .{});
        defer loaded.deinit(gpa);
        var proj = switch (loaded) {
            .loaded => |*p| p,
            else => return error.UnexpectedProjectLoadResult,
        };

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.out = &rec_out;
        vm.effect_mode = .record;
        try vm.setPackageMap(proj.map, proj.reader());

        var chunk = try compileChunk(gpa, vm.heap, main_src, "main.mah");
        defer chunk.deinit();

        // Pause halfway through execution (after `require("a")` loads chunks)
        // to capture a mid-execution keyframe, then finish to get the full log.
        vm.setSuspendCtl(.{ .after_safepoints = 25 });
        const out1 = try vm.start(chunk.proto);
        try testing.expect(out1 == .suspended);
        try testing.expect(vm.loaded_chunks.items.len >= 1);
        mid_snap = try keyframeser.encodeSnapshot(gpa, &vm);
        mid_cursor = vm.effect_log.len();

        vm.setSuspendCtl(null);
        const out2 = try vm.exec();
        try testing.expect(out2 == .finished);

        eff_bytes = try effectser.encodeFile(gpa, vm.effect_log);
        // `EffectLog.encoded` must match exact serialized length including `pkg_map`.
        try testing.expectEqual(eff_bytes.len, vm.effect_log.encoded);
    }
    defer gpa.free(eff_bytes);
    defer gpa.free(mid_snap);

    const expected_out = rec_out.buffered();
    try testing.expectEqualStrings("HELP:B_TAG:B_TAG\ttrue\ttrue\ttrue\n", expected_out);

    // --- Delete packages folder, manifest, and lockfile from disk ---
    try tmp.dir.deleteTree(io, "packages");
    try tmp.dir.deleteFile(io, "mahina.toml");
    try tmp.dir.deleteFile(io, "mahina-packages.lock");

    // --- Replay 1: from scratch using ONLY the EffectFile (no reader, no disk) ---
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var rep_buf: [1024]u8 = undefined;
        var rep_out = io_mod.Writer.fixed(&rep_buf);
        vm.out = &rep_out;
        vm.effect_mode = .replay;
        try effectser.decodeInto(vm.effect_log, gpa, eff_bytes);

        var chunk = try compileChunk(gpa, vm.heap, main_src, "main.mah");
        defer chunk.deinit();

        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings(expected_out, rep_out.buffered());
        // Verify recorded pkg_map was adopted and loaded chunks have non-zero owners.
        try testing.expectEqual(@as(usize, 3), vm.pkg_map.owners.len);
        var saw_pkg_owner = false;
        for (vm.loaded_chunks.items) |lc| {
            if (lc.chunk.proto.owner >= 1) saw_pkg_owner = true;
        }
        try testing.expect(saw_pkg_owner);
    }

    // --- Replay 2: restore mid-execution Keyframe + EffectFile (no reader, no disk) ---
    {
        var vm: Vm = undefined;
        try keyframeser.restoreInto(&vm, gpa, mid_snap, .{ .source = .{
            .text = main_src,
            .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
        } }, keyframeser.NativeRegistry.base());
        defer vm.deinit();

        var rep_buf: [1024]u8 = undefined;
        var rep_out = io_mod.Writer.fixed(&rep_buf);
        vm.out = &rep_out;
        vm.effect_mode = .replay;
        try effectser.decodeInto(vm.effect_log, gpa, eff_bytes);
        try testing.expectEqual(mid_cursor, vm.effect_cursor);
        try testing.expect(vm.package_reader == null);
        try testing.expectEqual(@as(usize, 3), vm.pkg_map.owners.len);

        const done = try vm.exec();
        try testing.expect(done == .finished);
        try testing.expectEqualStrings(expected_out, rep_out.buffered());
    }
}

test "pkg_replay: mid-require keyframe inside yielding coroutine preserves loaded_key and chunk owner" {
    const gpa = testing.allocator;

    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "alpha", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/alpha",
            .shown_prefix = "acme/alpha@1.0.0",
            .deps = &.{.{ .key = "beta", .owner = 2 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/beta",
            .shown_prefix = "acme/beta@2.0.0",
            .deps = &.{},
        },
    };
    const pm: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &owners };

    var mem = MemReader{
        .files = &.{
            .{
                .owner = 1,
                .rel_path = "init.mah",
                .content =
                \\coroutine.yield("mid-load")
                \\local b = require("beta")
                \\return { val = "ALPHA_DONE", beta = b }
                ,
            },
            .{
                .owner = 2,
                .rel_path = "init.mah",
                .content = "return 'BETA_OK'\n",
            },
        },
    };

    const main_src: [:0]const u8 =
        \\local co = coroutine.create(function()
        \\  return require("alpha")
        \\end)
        \\local ok1, y = coroutine.resume(co)
        \\-- checkpoint here: co is suspended inside alpha's loader with a live .require frame!
        \\local marker = y
        \\local ok2, mod, shown = coroutine.resume(co)
        \\print(marker, ok2, mod.val, mod.beta, shown, package.loaded["pkg:acme/alpha/init.mah"] == mod, package.loaded["alpha"] == nil)
        \\
    ;

    var rec_buf: [1024]u8 = undefined;
    var rec_out = io_mod.Writer.fixed(&rec_buf);
    var mid_snap: []u8 = undefined;
    var eff_bytes: []u8 = undefined;

    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.out = &rec_out;
        vm.effect_mode = .record;
        try vm.setPackageMap(pm, mem.reader());

        var chunk = try compileChunk(gpa, vm.heap, main_src, "main.mah");
        defer chunk.deinit();

        // Stop right after `local ok1, y = coroutine.resume(co)` has yielded,
        // while `co` is suspended inside `alpha/init.mah` above `.require`.
        var captured = false;
        var steps: u64 = 1;
        while (steps < 200) : (steps += 1) {
            vm.setSuspendCtl(.{ .after_safepoints = 1 });
            const outcome = if (steps == 1) try vm.start(chunk.proto) else try vm.exec();
            if (outcome == .finished) break;
            // Once alpha is compiled (loaded_chunks.len == 1) and we're back on
            // the main stack (vm.current == null), `co` is suspended mid-require!
            if (!captured and vm.loaded_chunks.items.len == 1 and vm.current == null) {
                mid_snap = try keyframeser.encodeSnapshot(gpa, &vm);
                captured = true;
                vm.setSuspendCtl(null);
                const fin = try vm.exec();
                try testing.expect(fin == .finished);
                break;
            }
        }
        try testing.expect(captured);
        eff_bytes = try effectser.encodeFile(gpa, vm.effect_log);
    }
    defer gpa.free(mid_snap);
    defer gpa.free(eff_bytes);

    const expected = "mid-load\ttrue\tALPHA_DONE\tBETA_OK\tacme/alpha@1.0.0/init.mah\ttrue\ttrue\n";
    try testing.expectEqualStrings(expected, rec_out.buffered());

    // Restore from the mid-require keyframe with NO PackageReader at all.
    // After resume, `alpha` calls `require("beta")` (must use restored owner=1!)
    // and `.require` finishes caching under `pkg:acme/alpha/init.mah` (from R5!).
    var vm: Vm = undefined;
    try keyframeser.restoreInto(&vm, gpa, mid_snap, .{ .source = .{
        .text = main_src,
        .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
    } }, keyframeser.NativeRegistry.base());
    defer vm.deinit();

    var rep_buf: [1024]u8 = undefined;
    var rep_out = io_mod.Writer.fixed(&rep_buf);
    vm.out = &rep_out;
    vm.effect_mode = .replay;
    try effectser.decodeInto(vm.effect_log, gpa, eff_bytes);
    try testing.expect(vm.package_reader == null);
    try testing.expectEqual(@as(usize, 1), vm.loaded_chunks.items.len);
    try testing.expectEqual(@as(pkg_map.OwnerId, 1), vm.loaded_chunks.items[0].chunk.proto.owner);

    const fin = try vm.exec();
    try testing.expect(fin == .finished);
    try testing.expectEqualStrings(expected, rep_out.buffered());
}

test "pkg_replay: untrusted EffectFile validation rejects invalid pkg_map and old version" {
    const gpa = testing.allocator;

    // Previous wire version (v12) refused.
    {
        const old_file: schema.EffectFile = .{
            .version = effectser.effect_format_version - 1,
            .effects = &.{},
            .pkg_map = effectser.no_pkg_map,
        };
        const bytes = try old_file.encode(gpa);
        defer gpa.free(bytes);
        var log: effectlog.EffectLog = .{};
        defer log.deinit(gpa);
        try testing.expectError(error.UnsupportedVersion, effectser.decodeInto(&log, gpa, bytes));
    }

    // Invalid has_project_root byte (> 1).
    {
        const bad: schema.EffectFile = .{
            .version = effectser.effect_format_version,
            .effects = &.{},
            .pkg_map = .{ .has_project_root = 2, .owners = &.{} },
        };
        const bytes = try bad.encode(gpa);
        defer gpa.free(bytes);
        var log: effectlog.EffectLog = .{};
        defer log.deinit(gpa);
        try testing.expectError(error.InvalidPackageMap, effectser.decodeInto(&log, gpa, bytes));
    }

    // Out-of-range dependency target owner in EffectFile.pkg_map leaves log untouched.
    {
        const bad: schema.EffectFile = .{
            .version = effectser.effect_format_version,
            .effects = &.{
                .{ .kind = @intFromEnum(effectlog.EffectKind.clock), .result = .{ .tag = 2, .body = .{ .ConstInt = .{ .v = 1 } } } },
            },
            .pkg_map = .{
                .has_project_root = 1,
                .owners = &.{
                    .{
                        .kind = 0,
                        .key_prefix = "",
                        .shown_prefix = "",
                        .deps = &.{.{ .key = "ghost", .owner = 99 }},
                    },
                },
            },
        };
        const bytes = try bad.encode(gpa);
        defer gpa.free(bytes);
        var log: effectlog.EffectLog = .{};
        defer log.deinit(gpa);
        try testing.expectError(error.InvalidPackageMap, effectser.decodeInto(&log, gpa, bytes));
        try testing.expectEqual(@as(usize, 0), log.len());
    }
}

test "pkg_replay: untrusted Keyframe rejects invalid pkg_map, out-of-range chunk owner, and tampered .require activation" {
    const gpa = testing.allocator;

    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "alpha", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/alpha",
            .shown_prefix = "acme/alpha@1.0.0",
            .deps = &.{},
        },
    };
    const pm: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &owners };

    var mem = MemReader{
        .files = &.{
            .{
                .owner = 1,
                .rel_path = "init.mah",
                .content =
                \\coroutine.yield("mid")
                \\return 1
                ,
            },
        },
    };

    const main_src: [:0]const u8 =
        \\local co = coroutine.create(function() return require("alpha") end)
        \\coroutine.resume(co)
        \\return 0
        \\
    ;

    var base_snap: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.setPackageMap(pm, mem.reader());
        var chunk = try compileChunk(gpa, vm.heap, main_src, "main.mah");
        defer chunk.deinit();

        var captured = false;
        var steps: u64 = 1;
        while (steps < 200) : (steps += 1) {
            vm.setSuspendCtl(.{ .after_safepoints = 1 });
            const outcome = if (steps == 1) try vm.start(chunk.proto) else try vm.exec();
            if (outcome == .finished) break;
            if (vm.loaded_chunks.items.len == 1 and vm.current == null) {
                base_snap = try keyframeser.encodeSnapshot(gpa, &vm);
                captured = true;
                break;
            }
        }
        try testing.expect(captured);
    }
    defer gpa.free(base_snap);

    const prog: keyframeser.Program = .{ .source = .{
        .text = main_src,
        .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
    } };

    // 1. Previous snapshot version (v30) rejected.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var file = try schema.SnapshotFile.decode(arena.allocator(), base_snap);
        file.version = keyframeser.snapshot_format_version - 1;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.UnsupportedVersion, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }

    // 2. Corrupt Keyframe.pkg_map (invalid owner kind) rejected.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var file = try schema.SnapshotFile.decode(arena.allocator(), base_snap);
        const bad_owners = try arena.allocator().dupe(schema.PkgOwner, file.keyframe.pkg_map.owners);
        bad_owners[1].kind = 77;
        file.keyframe.pkg_map.owners = bad_owners;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.InvalidPackageMap, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }

    // 3. Out-of-range LoadedChunk.owner rejected.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var file = try schema.SnapshotFile.decode(arena.allocator(), base_snap);
        const bad_chunks = try arena.allocator().dupe(schema.LoadedChunk, file.keyframe.loaded_chunks);
        bad_chunks[0].owner = 99;
        file.keyframe.loaded_chunks = bad_chunks;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.InvalidChunkOwner, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }

    // 4. Tampered in-flight `.require` activation registers on the suspended coroutine:
    //    (a) R5 (loaded_key) replaced by an int -> InvalidRequireActivation
    //    (b) R5 (loaded_key) replaced by a bogus `pkg:` string not in pkg_map -> InvalidRequireActivation
    //    (c) R1 (phase) replaced by 99 -> InvalidRequireActivation
    const req_proto_id = native_act.protoOf(.require).id;
    const at = native_act.wordReg(.require);

    for ([_]u8{ 0, 1, 2 }) |case_id| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var file = try schema.SnapshotFile.decode(a, base_snap);

        // Find the closure id for `.require` activation proto.
        var req_closure_id: ?u32 = null;
        for (file.keyframe.objects) |o| {
            if (o.body == .HeapClosure and o.body.HeapClosure.proto_id == req_proto_id) {
                req_closure_id = o.id;
                break;
            }
        }
        try testing.expect(req_closure_id != null);

        // Find a bogus string object or add one for case 1.
        var objs = try a.dupe(schema.HeapObject, file.keyframe.objects);
        var bogus_str_id: u32 = 0;
        if (case_id == 1) {
            bogus_str_id = file.keyframe.next_obj_id;
            file.keyframe.next_obj_id += 1;
            var bigger = try a.alloc(schema.HeapObject, objs.len + 1);
            @memcpy(bigger[0..objs.len], objs);
            bigger[objs.len] = .{
                .id = bogus_str_id,
                .obj_type = 0,
                .body = .{ .HeapString = .{ .bytes = "pkg:evil/ghost/init.mah" } },
            };
            objs = bigger;
        }

        // Locate the suspended coroutine containing the `.require` frame and tamper it.
        var tampered = false;
        for (objs) |*o| {
            if (o.body != .HeapThread) continue;
            if (o.body.HeapThread.context.len == 0) continue;
            const ctx_slice = try a.dupe(schema.ThreadContext, o.body.HeapThread.context);
            for (ctx_slice[0].frames) |fr| {
                if (fr.closure_id != req_closure_id.?) continue;
                const stack = try a.dupe(schema.StackValue, ctx_slice[0].stack);
                switch (case_id) {
                    0 => stack[fr.base + at + 4] = .{ .tag = 2, .body = .{ .ConstInt = .{ .v = 42 } } },
                    1 => stack[fr.base + at + 4] = .{ .tag = 4, .body = .{ .HeapRef = .{ .id = bogus_str_id } } },
                    2 => stack[fr.base + at] = .{ .tag = 2, .body = .{ .ConstInt = .{ .v = 99 } } },
                    else => unreachable,
                }
                ctx_slice[0].stack = stack;
                o.body.HeapThread.context = ctx_slice;
                tampered = true;
                break;
            }
        }
        try testing.expect(tampered);
        file.keyframe.objects = objs;

        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.InvalidRequireActivation, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }

    // 5. Tampered R6 (caller_owner) on in-flight `.require` activation -> InvalidRequireActivation.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var file = try schema.SnapshotFile.decode(a, base_snap);

        var req_closure_id: ?u32 = null;
        for (file.keyframe.objects) |o| {
            if (o.body == .HeapClosure and o.body.HeapClosure.proto_id == req_proto_id) {
                req_closure_id = o.id;
                break;
            }
        }
        const objs = try a.dupe(schema.HeapObject, file.keyframe.objects);
        for (objs) |*o| {
            if (o.body != .HeapThread or o.body.HeapThread.context.len == 0) continue;
            const ctx_slice = try a.dupe(schema.ThreadContext, o.body.HeapThread.context);
            for (ctx_slice[0].frames) |fr| {
                if (fr.closure_id != req_closure_id.?) continue;
                const stack = try a.dupe(schema.StackValue, ctx_slice[0].stack);
                stack[fr.base + at + 5] = .{ .tag = 2, .body = .{ .ConstInt = .{ .v = 99 } } };
                ctx_slice[0].stack = stack;
                o.body.HeapThread.context = ctx_slice;
                break;
            }
        }
        file.keyframe.objects = objs;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.InvalidRequireActivation, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }

    // 6. Untrusted `Keyframe.pkg_resolved` entries: bad owner, empty name, bad key, duplicate (owner, name).
    const bad_resolved_cases = [_][]const schema.PkgResolvedEntry{
        &.{.{ .owner = 99, .name = "alpha", .key = "pkg:acme/alpha/init.mah" }},
        &.{.{ .owner = 0, .name = "", .key = "pkg:acme/alpha/init.mah" }},
        &.{.{ .owner = 0, .name = "alpha", .key = "pkg:evil/ghost/init.mah" }},
        &.{
            .{ .owner = 0, .name = "alpha", .key = "pkg:acme/alpha/init.mah" },
            .{ .owner = 0, .name = "alpha", .key = "pkg:acme/alpha/init.mah" },
        },
    };
    for (bad_resolved_cases) |bad_entries| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var file = try schema.SnapshotFile.decode(arena.allocator(), base_snap);
        file.keyframe.pkg_resolved = bad_entries;
        const bad_bytes = try file.encode(gpa);
        defer gpa.free(bad_bytes);
        var vm: Vm = undefined;
        try testing.expectError(error.InvalidPackageResolved, keyframeser.restoreInto(&vm, gpa, bad_bytes, prog, keyframeser.NativeRegistry.base()));
    }
}

test "pkg_replay: pkg_resolved survives keyframe capture/restore with zero repeat probes" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "csv", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/csv",
            .shown_prefix = "acme/csv@1.0.0",
            .deps = &.{},
        },
    };
    const pm: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &owners };

    var mem = MemReader{
        .files = &.{
            .{ .owner = 1, .rel_path = "write/init.mah", .content = "return { v = 77 }" },
        },
    };
    // First require resolves `csv.write` -> `write/init.mah` (2 probes).
    // After a pause marker (where we cut a keyframe), the second require MUST
    // hit `vm.pkg_resolved` and make ZERO disk probes / consume ZERO effects!
    const src: [:0]const u8 =
        \\local a = require("csv.write")
        \\local cut = 0
        \\for i = 1, 5 do cut = cut + i end
        \\local b = require("csv.write")
        \\print(a.v, a == b, cut)
    ;

    var rec_out_buf: [128]u8 = undefined;
    var snap_bytes: []u8 = undefined;
    var log_bytes: []u8 = undefined;
    var cut_effect_count: usize = 0;

    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sink = io_mod.Writer.fixed(&rec_out_buf);
        vm.out = &sink;
        vm.effect_mode = .record;
        try vm.setPackageMap(pm, mem.reader());
        var chunk = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer chunk.deinit();

        var captured = false;
        var steps: u64 = 1;
        while (steps < 200) : (steps += 1) {
            vm.setSuspendCtl(.{ .after_safepoints = 1 });
            const outcome = if (steps == 1) try vm.start(chunk.proto) else try vm.exec();
            if (!captured and vm.pkg_resolved.entries.items.len == 1) {
                snap_bytes = try keyframeser.encodeSnapshot(gpa, &vm);
                cut_effect_count = vm.effect_log.entries.items.len;
                captured = true;
            }
            if (outcome == .finished) break;
        }
        try testing.expect(captured);
        // No additional effects were logged after the first require!
        try testing.expectEqual(cut_effect_count, vm.effect_log.entries.items.len);
        try testing.expectEqual(@as(usize, 2), cut_effect_count);
        try testing.expectEqualStrings("77\ttrue\t15\n", sink.buffered());
        log_bytes = try effectser.encodeFile(gpa, vm.effect_log);
    }
    defer gpa.free(snap_bytes);
    defer gpa.free(log_bytes);

    // Restore from the keyframe with NO package_reader and NO remaining effects:
    // if `pkg_resolved` were lost, the second `require("csv.write")` would try
    // to consume `file_read` from the exhausted log and fail!
    const prog: keyframeser.Program = .{ .source = .{
        .text = src,
        .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
    } };
    var rep_out_buf: [128]u8 = undefined;
    var vm: Vm = undefined;
    try keyframeser.restoreInto(&vm, gpa, snap_bytes, prog, keyframeser.NativeRegistry.base());
    defer vm.deinit();
    var sink = io_mod.Writer.fixed(&rep_out_buf);
    vm.out = &sink;
    try effectser.decodeInto(vm.effect_log, gpa, log_bytes);
    vm.effect_mode = .replay;
    try testing.expectEqual(@as(usize, 1), vm.pkg_resolved.entries.items.len);
    const outcome = try vm.exec();
    try testing.expect(outcome == .finished);
    try testing.expectEqualStrings("77\ttrue\t15\n", sink.buffered());
}

test "pkg_replay: ambiguous require error reproduces identically on replay with files gone" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "csv", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/csv",
            .shown_prefix = "acme/csv@1.0.0",
            .deps = &.{},
        },
    };
    const pm: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &owners };

    var mem = MemReader{
        .files = &.{
            .{ .owner = 1, .rel_path = "write.mah", .content = "return 'F'" },
            .{ .owner = 1, .rel_path = "write/init.mah", .content = "return 'I'" },
        },
    };
    const util = @import("interp_testutil.zig");
    var ffs = util.FakeFs{ .entries = &.{
        .{ .path = "./dup.mah", .content = "return 1" },
        .{ .path = "./dup/init.mah", .content = "return 2" },
    } };
    const src: [:0]const u8 =
        \\local ok1, e1 = pcall(require, "dup")
        \\local ok2, e2 = pcall(require, "csv.write")
        \\print(ok1, e1)
        \\print(ok2, e2)
    ;

    var rec_buf: [1024]u8 = undefined;
    var rec_len: usize = 0;
    var log_bytes: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sink = io_mod.Writer.fixed(&rec_buf);
        vm.out = &sink;
        vm.system = ffs.system();
        vm.effect_mode = .record;
        try vm.setPackageMap(pm, mem.reader());
        var chunk = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer chunk.deinit();
        _ = try vm.run(chunk.proto);
        rec_len = sink.buffered().len;
        try testing.expect(std.mem.indexOf(u8, sink.buffered(), "ambiguous module 'dup'") != null);
        try testing.expect(std.mem.indexOf(u8, sink.buffered(), "ambiguous module 'csv.write' in package 'acme/csv@1.0.0'") != null);
        log_bytes = try effectser.encodeFile(gpa, vm.effect_log);
    }
    defer gpa.free(log_bytes);

    // Replay with NO host system and NO package_reader (all files gone!).
    var rep_buf: [1024]u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sink = io_mod.Writer.fixed(&rep_buf);
        vm.out = &sink;
        try effectser.decodeInto(vm.effect_log, gpa, log_bytes);
        vm.effect_mode = .replay;
        var chunk = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer chunk.deinit();
        _ = try vm.run(chunk.proto);
        try testing.expectEqualStrings(rec_buf[0..rec_len], sink.buffered());
    }
}

test "pkg_replay: T5/L2 searching require keyframe round-trips and rejects R2 = maxInt(i64)" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\package.searchers = {
        \\  function(n) coroutine.yield(1) return "\n\tcustom miss" end,
        \\  function(n) return function() return "found " .. n end, "D" end,
        \\}
        \\local co = coroutine.create(function() return require("zed") end)
        \\coroutine.resume(co)
        \\mark = 1
        \\local x = 0
        \\for i = 1, 3 do x = x + i end
        \\print(coroutine.resume(co))
    ;

    var snap: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var chunk = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer chunk.deinit();
        var captured = false;
        var steps: usize = 0;
        while (steps < 400) : (steps += 1) {
            vm.setSuspendCtl(.{ .after_safepoints = 1 });
            const out = if (steps == 0) try vm.start(chunk.proto) else try vm.exec();
            if (out == .finished) break;
            if (vm.current == null and !vm.globals.get(try vm.heap.internValue("mark")).isNil()) {
                snap = try keyframeser.encodeSnapshot(gpa, &vm);
                captured = true;
                break;
            }
        }
        try testing.expect(captured);
    }
    defer gpa.free(snap);

    const prog: keyframeser.Program = .{
        .source = .{
            .text = src,
            .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
        },
    };

    // Case 0: Untampered keyframe in `.search` phase round-trips and completes identically.
    {
        var vm: Vm = undefined;
        try keyframeser.restoreInto(&vm, gpa, snap, prog, keyframeser.NativeRegistry.base());
        defer vm.deinit();
        var buf: [256]u8 = undefined;
        var sink = io_mod.Writer.fixed(&buf);
        vm.out = &sink;
        const out = try vm.exec();
        try testing.expect(out == .finished);
        try testing.expectEqualStrings("true\tfound zed\tD\n", sink.buffered());
    }

    // Case 1 (L2): Crafted snapshot with R2 = maxInt(i64) is rejected on restore
    // instead of panicking on `st.i += 1`.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var file = try schema.SnapshotFile.decode(a, snap);
        const at = native_act.wordReg(.require);
        const pid = native_act.protoOf(.require).id;
        var cid: u32 = 0;
        for (file.keyframe.objects) |o| {
            if (o.body == .HeapClosure and o.body.HeapClosure.proto_id == pid) cid = o.id;
        }
        try testing.expect(cid != 0);
        const objs = try a.dupe(schema.HeapObject, file.keyframe.objects);
        var hit = false;
        for (objs) |*o| {
            if (o.body != .HeapThread or o.body.HeapThread.context.len == 0) continue;
            const cs = try a.dupe(schema.ThreadContext, o.body.HeapThread.context);
            for (cs[0].frames) |fr| {
                if (fr.closure_id == cid) {
                    const st = try a.dupe(schema.StackValue, cs[0].stack);
                    st[fr.base + at + 1] = .{ .tag = 2, .body = .{ .ConstInt = .{ .v = std.math.maxInt(i64) } } };
                    cs[0].stack = st;
                    hit = true;
                }
            }
            o.body.HeapThread.context = cs;
        }
        try testing.expect(hit);
        file.keyframe.objects = objs;
        const tampered = try file.encode(gpa);
        defer gpa.free(tampered);

        var vm: Vm = undefined;
        try testing.expectError(
            error.InvalidRequireActivation,
            keyframeser.restoreInto(&vm, gpa, tampered, prog, keyframeser.NativeRegistry.base()),
        );
    }
}

test "pkg_replay: T6/L1 replaying with a different PackageMap fails with PackageMapMismatch; equal map succeeds" {
    const gpa = testing.allocator;
    const proj: pkg_map.Owner = .{
        .kind = .project,
        .key_prefix = "",
        .shown_prefix = "",
        .deps = &.{.{ .key = "a", .owner = 1 }},
    };
    const a1: pkg_map.Owner = .{ .kind = .registry, .key_prefix = "x/a", .shown_prefix = "x/a@1.0.0" };
    const a2: pkg_map.Owner = .{ .kind = .registry, .key_prefix = "x/a", .shown_prefix = "x/a@9.9.9" };
    const src: [:0]const u8 = "local _, n = require('a') print(n)";

    var mem = MemReader{ .files = &.{.{ .owner = 1, .rel_path = "init.mah", .content = "return 1" }} };
    var eff: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [256]u8 = undefined;
        var w = io_mod.Writer.fixed(&buf);
        vm.out = &w;
        vm.effect_mode = .record;
        try vm.setPackageMap(.{ .has_project_root = true, .owners = &.{ proj, a1 } }, mem.reader());
        var c = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer c.deinit();
        _ = try vm.run(c.proto);
        try testing.expectEqualStrings("x/a@1.0.0/init.mah\n", w.buffered());
        eff = try effectser.encodeFile(gpa, vm.effect_log);
    }
    defer gpa.free(eff);

    // Different map installed on replay -> error.PackageMapMismatch!
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        vm.effect_mode = .replay;
        try vm.setPackageMap(.{ .has_project_root = true, .owners = &.{ proj, a2 } }, null);
        try effectser.decodeInto(vm.effect_log, gpa, eff);
        var c = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer c.deinit();
        try testing.expectError(error.PackageMapMismatch, vm.run(c.proto));
    }

    // Equal map installed on replay -> succeeds identically.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var buf: [256]u8 = undefined;
        var w = io_mod.Writer.fixed(&buf);
        vm.out = &w;
        vm.effect_mode = .replay;
        try vm.setPackageMap(.{ .has_project_root = true, .owners = &.{ proj, a1 } }, null);
        try effectser.decodeInto(vm.effect_log, gpa, eff);
        var c = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer c.deinit();
        _ = try vm.run(c.proto);
        try testing.expectEqualStrings("x/a@1.0.0/init.mah\n", w.buffered());
    }
}

test "pkg_replay: L4 restored VM lets host attach a reader once with an equal map and refuses a different map or second attach" {
    const gpa = testing.allocator;
    const proj: pkg_map.Owner = .{
        .kind = .project,
        .key_prefix = "",
        .shown_prefix = "",
        .deps = &.{.{ .key = "a", .owner = 1 }},
    };
    const a1: pkg_map.Owner = .{ .kind = .registry, .key_prefix = "x/a", .shown_prefix = "x/a@1.0.0" };
    const a_other: pkg_map.Owner = .{ .kind = .registry, .key_prefix = "x/a", .shown_prefix = "x/a@2.0.0" };
    const m1: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &.{ proj, a1 } };
    const m_other: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &.{ proj, a_other } };

    var mem = MemReader{ .files = &.{
        .{ .owner = 1, .rel_path = "init.mah", .content = "return { v = 1 }" },
        .{ .owner = 1, .rel_path = "later.mah", .content = "return { v = 99 }" },
    } };
    const src: [:0]const u8 =
        \\local first = require("a")
        \\mark = first.v
        \\local s = 0
        \\for i = 1, 5 do s = s + i end
        \\local later = require("a.later")
        \\print(first.v, later.v)
    ;

    var snap: []u8 = undefined;
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.setPackageMap(m1, mem.reader());
        var c = try compileChunk(gpa, vm.heap, src, "main.mah");
        defer c.deinit();
        var captured = false;
        var steps: usize = 0;
        while (steps < 400) : (steps += 1) {
            vm.setSuspendCtl(.{ .after_safepoints = 1 });
            const out = if (steps == 0) try vm.start(c.proto) else try vm.exec();
            if (out == .finished) break;
            if (!vm.globals.get(try vm.heap.internValue("mark")).isNil()) {
                snap = try keyframeser.encodeSnapshot(gpa, &vm);
                captured = true;
                break;
            }
        }
        try testing.expect(captured);
    }
    defer gpa.free(snap);

    const prog: keyframeser.Program = .{
        .source = .{
            .text = src,
            .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "main.mah" },
        },
    };
    var vm2: Vm = undefined;
    try keyframeser.restoreInto(&vm2, gpa, snap, prog, keyframeser.NativeRegistry.base());
    defer vm2.deinit();

    // Different map refused with PackageMapMismatch; null reader refused with PackageMapAlreadySet.
    try testing.expectError(error.PackageMapMismatch, vm2.setPackageMap(m_other, mem.reader()));
    try testing.expectError(error.PackageMapAlreadySet, vm2.setPackageMap(m1, null));

    // Equal map + reader succeeds ONCE and lets live resumed execution read `a.later`.
    try vm2.setPackageMap(m1, mem.reader());
    // A second attach is refused.
    try testing.expectError(error.PackageMapAlreadySet, vm2.setPackageMap(m1, mem.reader()));

    var buf: [256]u8 = undefined;
    var sink = io_mod.Writer.fixed(&buf);
    vm2.out = &sink;
    const out = try vm2.exec();
    try testing.expect(out == .finished);
    try testing.expectEqualStrings("1\t99\n", sink.buffered());
}
