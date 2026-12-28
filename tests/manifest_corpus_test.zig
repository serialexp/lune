//! Shared `mahina.toml` manifest test corpus runner (doc 92 §3).
//!
//! Runs every case in `tests/manifest/index.json` against `mahina.pkg.manifest`,
//! verifies exact semantic output for accepted manifests and exact failure
//! lines for refused manifests, and checks that no fixture file under `valid/`
//! or `invalid/` is left unreferenced.

const std = @import("std");
const testing = std.testing;
const json = std.json;
const mahina = @import("mahina");
const manifest = mahina.pkg.manifest;
const system = mahina.system;
const corpus_options = @import("manifest_corpus_options");

const Allocator = std.mem.Allocator;

fn decodeHexAlloc(a: Allocator, text: []const u8) ![]u8 {
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(a);
    for (text) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        try clean.append(a, c);
    }
    if (clean.items.len % 2 != 0) return error.InvalidHexLength;
    const out = try a.alloc(u8, clean.items.len / 2);
    errdefer a.free(out);
    _ = try std.fmt.hexToBytes(out, clean.items);
    return out;
}

fn checkExpected(arena: Allocator, file: []const u8, m: manifest.Manifest, exp_obj: json.ObjectMap) !void {
    // [package]
    if (exp_obj.get("package")) |pkg_val| {
        const po = pkg_val.object;
        const p = m.package orelse {
            std.debug.print("{s}: expected [package] table\n", .{file});
            return error.MissingPackage;
        };
        if (po.get("name")) |nv| {
            const got = try std.fmt.allocPrint(arena, "{s}/{s}", .{ p.name.?.namespace, p.name.?.name });
            try testing.expectEqualStrings(nv.string, got);
        } else {
            try testing.expect(p.name == null);
        }
        if (po.get("version")) |vv| {
            const got = try p.version.?.formatAlloc(arena);
            try testing.expectEqualStrings(vv.string, got);
        } else {
            try testing.expect(p.version == null);
        }
        if (po.get("mahina")) |mv| {
            const got = try p.mahina.?.formatAlloc(arena);
            try testing.expectEqualStrings(mv.string, got);
        } else {
            try testing.expect(p.mahina == null);
        }
        if (po.get("description")) |dv| {
            try testing.expectEqualStrings(dv.string, p.description.?);
        } else {
            try testing.expect(p.description == null);
        }
        if (po.get("license")) |lv| {
            try testing.expectEqualStrings(lv.string, p.license.?);
        } else {
            try testing.expect(p.license == null);
        }
    } else {
        try testing.expect(m.package == null);
    }

    // [dependencies]
    if (exp_obj.get("dependencies")) |dv| {
        const dobj = dv.object;
        try testing.expectEqual(dobj.count(), m.dependencies.len);
        for (m.dependencies) |d| {
            const want = dobj.get(d.key) orelse {
                std.debug.print("{s}: unexpected dependency '{s}'\n", .{ file, d.key });
                return error.UnexpectedDependency;
            };
            const got = switch (d.spec) {
                .registry => |r| try std.fmt.allocPrint(arena, "{s}/{s}@{s}", .{
                    r.id.namespace,
                    r.id.name,
                    try r.version.formatAlloc(arena),
                }),
                .path => |p| try std.fmt.allocPrint(arena, "path:{s}", .{p}),
            };
            try testing.expectEqualStrings(want.string, got);
        }
    } else {
        try testing.expectEqual(@as(usize, 0), m.dependencies.len);
    }

    // [registries]
    if (exp_obj.get("registries")) |rv| {
        const robj = rv.object;
        try testing.expectEqual(robj.count(), m.registries.len);
        for (m.registries) |r| {
            const want = robj.get(r.namespace) orelse return error.UnexpectedRegistry;
            try testing.expectEqualStrings(want.string, r.origin);
        }
    } else {
        try testing.expectEqual(@as(usize, 0), m.registries.len);
    }

    // [native].packages
    if (exp_obj.get("native")) |nv| {
        const arr = nv.array.items;
        try testing.expectEqual(arr.len, m.native_packages.len);
        for (arr, m.native_packages) |want, got| {
            try testing.expectEqualStrings(want.string, got);
        }
    } else {
        try testing.expectEqual(@as(usize, 0), m.native_packages.len);
    }

    // [runtime]
    if (exp_obj.get("runtime")) |rtv| {
        const ro = rtv.object;
        if (ro.get("cwd")) |cv| {
            try testing.expectEqualStrings(cv.string, m.cwd);
        } else {
            try testing.expectEqualStrings(".", m.cwd);
        }
        if (ro.get("package_path")) |pv| {
            const arr = pv.array.items;
            try testing.expectEqual(arr.len, m.package_path.len);
            for (arr, m.package_path) |want, got| {
                try testing.expectEqualStrings(want.string, got);
            }
        }
        if (ro.get("system")) |sv| {
            const arr = sv.array.items;
            const names = try arena.alloc([]const u8, arr.len);
            for (arr, names) |it, *slot| slot.* = it.string;
            try testing.expectEqual(manifest.groupsOf(names).ok, m.system);
        }
    } else {
        try testing.expectEqualStrings(".", m.cwd);
        try testing.expectEqual(system.Groups.all, m.system);
    }

    // [globals]
    if (exp_obj.get("globals")) |gv| {
        const gobj = gv.object;
        try testing.expectEqual(gobj.count(), m.globals.len);
        for (m.globals) |g| {
            const want = gobj.get(g.name) orelse return error.UnexpectedGlobal;
            try testing.expectEqualStrings(want.string, g.description);
        }
    } else {
        try testing.expectEqual(@as(usize, 0), m.globals.len);
    }

    // [diagnostics]
    if (exp_obj.get("diagnostics")) |dv| {
        const arr = dv.object.get("suppress").?.array.items;
        try testing.expectEqual(arr.len, m.suppress.len);
        for (arr, m.suppress) |want, got| {
            try testing.expectEqualStrings(want.string, got);
        }
    } else {
        try testing.expectEqual(@as(usize, 0), m.suppress.len);
    }
}

test "manifest corpus: shared index.json cases and full directory coverage" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try std.Io.Dir.openDirAbsolute(testing.io, corpus_options.dir, .{ .iterate = true });
    defer dir.close(testing.io);

    const index_bytes = try dir.readFileAlloc(testing.io, "index.json", arena, .limited(1 << 20));
    const index_val = try json.parseFromSliceLeaky(json.Value, arena, index_bytes, .{});
    const root_obj = index_val.object;
    try testing.expectEqual(@as(i64, 1), root_obj.get("version").?.integer);

    const cases = root_obj.get("cases").?.array.items;
    try testing.expect(cases.len > 0);

    var referenced: std.StringHashMapUnmanaged(void) = .empty;
    defer referenced.deinit(gpa);

    for (cases) |c_val| {
        const obj = c_val.object;
        const file = obj.get("file").?.string;
        try referenced.put(gpa, file, {});

        const raw_file = try dir.readFileAlloc(testing.io, file, arena, .limited(1 << 20));
        const bytes: []const u8 = if (obj.get("encoding")) |enc| blk: {
            if (std.mem.eql(u8, enc.string, "hex")) {
                break :blk try decodeHexAlloc(arena, raw_file);
            }
            return error.UnknownEncoding;
        } else raw_file;

        const mode_str = obj.get("mode").?.string;
        const mode: manifest.Mode = if (std.mem.eql(u8, mode_str, "project"))
            .project
        else if (std.mem.eql(u8, mode_str, "installed_package"))
            .installed_package
        else
            return error.UnknownMode;

        const expect_str = obj.get("expect").?.string;
        var owned = try manifest.parseOwned(gpa, bytes, mode);
        defer owned.deinit();

        if (std.mem.eql(u8, expect_str, "ok")) {
            switch (owned.result) {
                .ok => |m| {
                    try checkExpected(arena, file, m, obj.get("expected").?.object);
                },
                .failed => |f| {
                    std.debug.print("corpus {s} ({s}): expected ok, got error at {d}:{d}: {s}\n", .{
                        file, mode_str, f.line, f.column, f.message,
                    });
                    return error.CorpusMismatch;
                },
            }
        } else if (std.mem.eql(u8, expect_str, "error")) {
            const want_line: u32 = @intCast(obj.get("line").?.integer);
            switch (owned.result) {
                .ok => {
                    std.debug.print("corpus {s} ({s}): expected error at line {d}, got ok\n", .{
                        file, mode_str, want_line,
                    });
                    return error.CorpusMismatch;
                },
                .failed => |f| {
                    if (f.line != want_line) {
                        std.debug.print("corpus {s} ({s}): expected error on line {d}, got {d}:{d}: {s}\n", .{
                            file, mode_str, want_line, f.line, f.column, f.message,
                        });
                        return error.CorpusLineMismatch;
                    }
                    try testing.expect(f.column >= 1);
                    try testing.expect(f.message.len > 0);
                },
            }
        } else {
            return error.UnknownExpect;
        }
    }

    // Ensure every file in `valid/` and `invalid/` is referenced in `index.json`.
    for ([_][]const u8{ "valid", "invalid" }) |sub| {
        var sub_dir = try dir.openDir(testing.io, sub, .{ .iterate = true });
        defer sub_dir.close(testing.io);
        var it = sub_dir.iterate();
        while (try it.next(testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const rel = try std.fmt.allocPrint(arena, "{s}/{s}", .{ sub, entry.name });
            if (!referenced.contains(rel)) {
                std.debug.print("unreferenced manifest corpus file: {s}\n", .{rel});
                return error.UnreferencedCorpusFile;
            }
        }
    }
}
