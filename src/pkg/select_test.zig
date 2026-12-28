//! Tests for Minimal Version Selection (`src/pkg/select.zig`, doc 92 §6, §12).
//!
//! Covers:
//! - Unit tests for every §6 rule (lines, MVS, cycles, pruning, conflicting
//!   lines/registries, registry propagation & `std` rule, pre-releases, yanked
//!   + lockfile preservation, missing packages/versions/paths, invalid indexes,
//!   path deps, `mahina` version post-check, lockfile round-trip).
//! - Order-independence under random permutations (both ok graphs and errors).
//! - Property tests comparing `select` against an independent textbook
//!   brute-force fixed-point reference across 250 random graphs.
//! - Scale tests (§12, countable complexity proxies, no wall-clock assertions):
//!   1,000 packages × 20 versions, and adversarial 10,000-version package with
//!   9,998 yanked/pre-release entries.

const std = @import("std");
const testing = std.testing;
const select = @import("select.zig");
const manifest = @import("manifest.zig");
const lockfile = @import("lockfile.zig");
const ver = @import("version.zig");

const Version = ver.Version;
const PackageId = manifest.PackageId;
const IndexDep = select.IndexDep;
const IndexVersion = select.IndexVersion;
const PackageIndex = select.PackageIndex;
const IndexProvider = select.IndexProvider;
const FetchResult = select.FetchResult;
const ProjectInput = select.ProjectInput;
const PathDepInput = select.PathDepInput;
const LockedVersion = select.LockedVersion;

const default_origin = manifest.default_registry_origin;
const alt_origin = "https://git.acme.dev";

fn v(s: []const u8) Version {
    return ver.parse(s).?;
}

fn sha(fill: u8) lockfile.Sha256Hex {
    return @splat(fill);
}

fn idOf(ns: []const u8, name: []const u8) PackageId {
    return .{ .namespace = ns, .name = name };
}

fn regDep(key: []const u8, ns: []const u8, name: []const u8, version_str: []const u8) manifest.Dependency {
    return .{ .key = key, .spec = .{ .registry = .{ .id = idOf(ns, name), .version = v(version_str) } } };
}

fn pathDep(key: []const u8, p: []const u8) manifest.Dependency {
    return .{ .key = key, .spec = .{ .path = p } };
}

fn idxDep(key: []const u8, ns: []const u8, name: []const u8, version_str: []const u8) IndexDep {
    return .{ .key = key, .id = idOf(ns, name), .version = v(version_str) };
}

fn idxVer(version_str: []const u8, deps: []const IndexDep) IndexVersion {
    return idxVerFull(version_str, deps, false, "0.1.0");
}

fn idxVerFull(version_str: []const u8, deps: []const IndexDep, yanked: bool, mahina_str: []const u8) IndexVersion {
    return .{
        .version = v(version_str),
        .sha256 = sha('a'),
        .size = 1024,
        .mahina = v(mahina_str),
        .deps = deps,
        .yanked = yanked,
    };
}

const MemEntry = struct {
    origin: []const u8 = default_origin,
    id: PackageId,
    versions: []const IndexVersion,
    err: ?[]const u8 = null,
};

const MemProvider = struct {
    entries: []const MemEntry,
    fetches: usize = 0,

    fn provider(self: *MemProvider) IndexProvider {
        return .{ .ctx = self, .fetch = fetchFn };
    }

    fn fetchFn(
        ctx: ?*anyopaque,
        _: std.mem.Allocator,
        origin: []const u8,
        id: PackageId,
    ) std.mem.Allocator.Error!FetchResult {
        const self: *MemProvider = @ptrCast(@alignCast(ctx.?));
        self.fetches += 1;
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.origin, origin) and PackageId.eql(e.id, id)) {
                if (e.err) |msg| return .{ .err = msg };
                return .{ .ok = .{ .versions = e.versions } };
            }
        }
        return .not_found;
    }
};

fn findSelected(graph: select.SelectedGraph, ns: []const u8, name: []const u8) ?select.SelectedPackage {
    for (graph.packages) |p| {
        if (std.mem.eql(u8, p.id.namespace, ns) and std.mem.eql(u8, p.id.name, name)) return p;
    }
    return null;
}

// ---- Unit tests for every §6 rule --------------------------------------------

test "select: MVS picks lowest satisfying per request and highest across requests; newer releases ignored" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("acme", "a"),
            .versions = &.{
                idxVer("1.0.0", &.{idxDep("c", "acme", "c", "1.1.0")}),
                idxVer("1.1.0", &.{idxDep("c", "acme", "c", "1.9.0")}),
            },
        },
        .{
            .id = idOf("acme", "b"),
            .versions = &.{
                idxVer("1.0.0", &.{idxDep("c", "acme", "c", "1.3.0")}),
            },
        },
        .{
            .id = idOf("acme", "c"),
            .versions = &.{
                idxVer("1.0.0", &.{}),
                idxVer("1.1.0", &.{}),
                idxVer("1.2.0", &.{}),
                idxVer("1.3.0", &.{}),
                idxVer("1.4.0", &.{}), // newer release, nobody asked for it -> MUST NOT be chosen
                idxVer("2.0.0", &.{}),
            },
        },
    };
    var mp = MemProvider{ .entries = &entries };
    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("a", "acme", "a", "1.0"),
            regDep("b", "acme", "b", "1.0"),
        },
    }, mp.provider(), .{});
    defer owned.deinit();

    const g = owned.result.ok;
    try testing.expectEqual(@as(usize, 3), g.packages.len);
    try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "a").?.version));
    try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "b").?.version));
    try testing.expect(Version.eql(v("1.3.0"), findSelected(g, "acme", "c").?.version));
}

test "select: compatibility lines for >= 1.0 (major) vs < 1.0 (minor)" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("acme", "zero"),
            .versions = &.{
                idxVer("0.0.1", &.{}),
                idxVer("0.0.5", &.{}),
                idxVer("0.1.0", &.{}),
                idxVer("0.3.0", &.{}),
                idxVer("0.3.2", &.{}),
                idxVer("0.4.0", &.{}),
            },
        },
        .{
            .id = idOf("acme", "a"),
            .versions = &.{idxVer("1.0.0", &.{idxDep("z", "acme", "zero", "0.3.0")})},
        },
        .{
            .id = idOf("acme", "b"),
            .versions = &.{idxVer("1.0.0", &.{idxDep("z", "acme", "zero", "0.3.1")})},
        },
    };
    var mp = MemProvider{ .entries = &entries };

    // 0.3.0 and 0.3.1 share line 0.3 -> chooses 0.3.2 (lowest >= 0.3.1), never 0.4.0!
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("a", "acme", "a", "1.0"),
                regDep("b", "acme", "b", "1.0"),
            },
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("0.3.2"), findSelected(owned.result.ok, "acme", "zero").?.version));
    }

    // 0.3.5 has no version on line 0.3 (0.4.0 is a different line!) -> no_matching_version.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("z", "acme", "zero", "0.3.5")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .no_matching_version);
    }

    // 0.0.2 chooses 0.0.5 on line 0.0, never 0.1.0.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("z", "acme", "zero", "0.0.2")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("0.0.5"), findSelected(owned.result.ok, "acme", "zero").?.version));
    }
}

test "select: cycles terminate cleanly (self-cycle, 2-cycle, 3-cycle, version-upgrading cycle)" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("acme", "self"),
            .versions = &.{idxVer("1.0.0", &.{idxDep("me", "acme", "self", "1.0.0")})},
        },
        .{
            .id = idOf("acme", "a"),
            .versions = &.{
                idxVer("1.0.0", &.{idxDep("b", "acme", "b", "1.0.0")}),
                idxVer("1.1.0", &.{idxDep("b", "acme", "b", "1.1.0")}),
            },
        },
        .{
            .id = idOf("acme", "b"),
            .versions = &.{
                idxVer("1.0.0", &.{idxDep("c", "acme", "c", "1.0.0")}),
                idxVer("1.1.0", &.{idxDep("a", "acme", "a", "1.0.0")}),
            },
        },
        .{
            .id = idOf("acme", "c"),
            .versions = &.{
                idxVer("1.0.0", &.{idxDep("a", "acme", "a", "1.1.0")}),
            },
        },
    };
    var mp = MemProvider{ .entries = &entries };
    var stats: select.Stats = .{};
    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("s", "acme", "self", "1.0"),
            regDep("a", "acme", "a", "1.0"),
        },
    }, mp.provider(), .{ .stats = &stats });
    defer owned.deinit();

    const g = owned.result.ok;
    // Notice: A@1.0 -> B@1.0 -> C@1.0 -> A@1.1 -> B@1.1 -> A@1.0.
    // Chosen: A=1.1, B=1.1, self=1.0. And C was ONLY required by B@1.0 which LOST to B@1.1,
    // so Step 3 PRUNES C!
    try testing.expectEqual(@as(usize, 3), g.packages.len);
    try testing.expect(Version.eql(v("1.1.0"), findSelected(g, "acme", "a").?.version));
    try testing.expect(Version.eql(v("1.1.0"), findSelected(g, "acme", "b").?.version));
    try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "self").?.version));
    try testing.expect(findSelected(g, "acme", "c") == null);
    try testing.expectEqual(@as(usize, 6), stats.versions_visited); // self@1.0, a@1.0, a@1.1, b@1.0, b@1.1, c@1.0
}

test "select: Step 3 prunes losing version's extra deps AND losing version's conflicting lines/registries" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("acme", "a"),
            .versions = &.{
                idxVer("1.0.0", &.{
                    idxDep("b", "acme", "b", "1.1.0"),
                    idxDep("x", "acme", "x", "1.0.0"),
                }),
            },
        },
        .{
            .id = idOf("acme", "b"),
            .versions = &.{
                // Losing version 1.0.0 asks for `only-old` and `x@2.0.0` (conflicting major!).
                idxVer("1.0.0", &.{
                    idxDep("old", "acme", "only-old", "1.0.0"),
                    idxDep("x", "acme", "x", "2.0.0"),
                }),
                // Winning version 1.1.0 dropped both!
                idxVer("1.1.0", &.{}),
            },
        },
        .{
            .id = idOf("acme", "only-old"),
            .versions = &.{idxVer("1.0.0", &.{})},
        },
        .{
            .id = idOf("acme", "x"),
            .versions = &.{ idxVer("1.0.0", &.{}), idxVer("2.0.0", &.{}) },
        },
    };
    var mp = MemProvider{ .entries = &entries };
    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("a", "acme", "a", "1.0"),
            regDep("b", "acme", "b", "1.0"),
        },
    }, mp.provider(), .{});
    defer owned.deinit();

    const g = owned.result.ok;
    try testing.expectEqual(@as(usize, 3), g.packages.len);
    try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "a").?.version));
    try testing.expect(Version.eql(v("1.1.0"), findSelected(g, "acme", "b").?.version));
    try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "x").?.version));
    try testing.expect(findSelected(g, "acme", "only-old") == null);
}

test "select: conflicting lines (major and 0.x minor) report both requirement chains" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{ .id = idOf("acme", "a"), .versions = &.{idxVer("1.0.0", &.{idxDep("mid", "acme", "mid", "1.0.0")})} },
        .{ .id = idOf("acme", "mid"), .versions = &.{idxVer("1.0.0", &.{idxDep("csv", "serialexp", "csv", "1.2.0")})} },
        .{ .id = idOf("acme", "b"), .versions = &.{idxVer("1.0.0", &.{idxDep("csv", "serialexp", "csv", "2.0.0")})} },
        .{
            .id = idOf("serialexp", "csv"),
            .versions = &.{ idxVer("1.2.0", &.{}), idxVer("2.0.0", &.{}) },
        },
    };
    var mp = MemProvider{ .entries = &entries };
    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("a", "acme", "a", "1.0"),
            regDep("b", "acme", "b", "1.0"),
        },
    }, mp.provider(), .{});
    defer owned.deinit();

    try testing.expect(owned.result == .err);
    const err = owned.result.err;
    try testing.expect(err.kind == .conflicting_lines);
    const cl = err.kind.conflicting_lines;
    try testing.expect(PackageId.eql(idOf("serialexp", "csv"), cl.id));
    try testing.expect(std.mem.indexOf(u8, err.message, "project -> acme/a@1.0.0 -> acme/mid@1.0.0 -> serialexp/csv@1.2.0") != null);
    try testing.expect(std.mem.indexOf(u8, err.message, "project -> acme/b@1.0.0 -> serialexp/csv@2.0.0") != null);

    // 0.2 vs 0.3 conflict
    const z_entries = [_]MemEntry{
        .{ .id = idOf("acme", "x"), .versions = &.{idxVer("1.0.0", &.{idxDep("z", "acme", "z", "0.2.0")})} },
        .{ .id = idOf("acme", "y"), .versions = &.{idxVer("1.0.0", &.{idxDep("z", "acme", "z", "0.3.0")})} },
        .{ .id = idOf("acme", "z"), .versions = &.{ idxVer("0.2.1", &.{}), idxVer("0.3.0", &.{}) } },
    };
    var mpz = MemProvider{ .entries = &z_entries };
    var oz = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("x", "acme", "x", "1.0"),
            regDep("y", "acme", "y", "1.0"),
        },
    }, mpz.provider(), .{});
    defer oz.deinit();
    try testing.expect(oz.result == .err);
    try testing.expect(oz.result.err.kind == .conflicting_lines);
    try testing.expect(std.mem.indexOf(u8, oz.result.err.message, "line 0.2") != null);
    try testing.expect(std.mem.indexOf(u8, oz.result.err.message, "line 0.3") != null);
}

test "select: conflicting registries and registry propagation (deps stay on package's origin except std)" {
    const gpa = testing.allocator;

    // 1. Package `acme/tool` on `alt_origin` depends on `other/helper` AND `std/time`.
    //    Project's `[registries]` maps `acme -> alt_origin`, does NOT map `other`,
    //    and cannot redirect `acme/tool`'s deps: `other/helper` MUST come from `alt_origin`
    //    while `std/time` MUST come from `https://gothab.io`.
    {
        const entries = [_]MemEntry{
            .{
                .origin = alt_origin,
                .id = idOf("acme", "tool"),
                .versions = &.{idxVer("1.0.0", &.{
                    idxDep("h", "other", "helper", "1.0.0"),
                    idxDep("t", "std", "time", "1.0.0"),
                })},
            },
            .{
                .origin = alt_origin,
                .id = idOf("other", "helper"),
                .versions = &.{idxVer("1.0.0", &.{})},
            },
            .{
                .origin = default_origin,
                .id = idOf("std", "time"),
                .versions = &.{idxVer("1.0.0", &.{})},
            },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("tool", "acme", "tool", "1.0")},
            .registries = &.{.{ .namespace = "acme", .origin = alt_origin }},
        }, mp.provider(), .{});
        defer owned.deinit();

        const g = owned.result.ok;
        try testing.expectEqualStrings(alt_origin, findSelected(g, "acme", "tool").?.registry);
        try testing.expectEqualStrings(alt_origin, findSelected(g, "other", "helper").?.registry);
        try testing.expectEqualStrings(default_origin, findSelected(g, "std", "time").?.registry);
    }

    // 2. Same `other/helper` reached from BOTH `https://gothab.io` (direct from project)
    //    and `https://git.acme.dev` (via `acme/tool`), even at the exact same version 1.0.0!
    {
        const entries = [_]MemEntry{
            .{
                .origin = alt_origin,
                .id = idOf("acme", "tool"),
                .versions = &.{idxVer("1.0.0", &.{idxDep("h", "other", "helper", "1.0.0")})},
            },
            .{
                .origin = alt_origin,
                .id = idOf("other", "helper"),
                .versions = &.{idxVer("1.0.0", &.{})},
            },
            .{
                .origin = default_origin,
                .id = idOf("other", "helper"),
                .versions = &.{idxVer("1.0.0", &.{})},
            },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("tool", "acme", "tool", "1.0"),
                regDep("helper", "other", "helper", "1.0"),
            },
            .registries = &.{.{ .namespace = "acme", .origin = alt_origin }},
        }, mp.provider(), .{});
        defer owned.deinit();

        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .conflicting_registries);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, default_origin) != null);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, alt_origin) != null);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, "project -> acme/tool@1.0.0 -> other/helper@1.0.0") != null);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, "project -> other/helper@1.0.0") != null);
    }
}

test "select: pre-releases require exact match; release beats pre-release on same line" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("acme", "pre"),
            .versions = &.{
                idxVer("2.0.0", &.{}),
                idxVer("2.1.0-alpha.1", &.{}),
                idxVer("2.1.0-alpha.2", &.{}),
                idxVer("2.2.0-rc.1", &.{}),
            },
        },
        .{
            .id = idOf("acme", "both"),
            .versions = &.{
                idxVer("2.1.0-rc.1", &.{}),
                idxVer("2.1.0", &.{}),
            },
        },
        .{
            .id = idOf("acme", "ask-pre"),
            .versions = &.{idxVer("1.0.0", &.{idxDep("b", "acme", "both", "2.1.0-rc.1")})},
        },
        .{
            .id = idOf("acme", "ask-rel"),
            .versions = &.{idxVer("1.0.0", &.{idxDep("b", "acme", "both", "2.1.0")})},
        },
    };
    var mp = MemProvider{ .entries = &entries };

    // 1. Release request `2.1.0` must NOT pick `2.2.0-rc.1` -> `only_prerelease`.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("p", "acme", "pre", "2.1.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expectEqual(select.NoMatchReason.only_prerelease, owned.result.err.kind.no_matching_version.reason);
    }

    // 2. Exact pre-release request `2.1.0-alpha.1` picks `2.1.0-alpha.1`.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("p", "acme", "pre", "2.1.0-alpha.1")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("2.1.0-alpha.1"), findSelected(owned.result.ok, "acme", "pre").?.version));
    }

    // 3. Missing pre-release `2.1.0-alpha.3` does NOT match `2.1.0-alpha.2` or `2.2.0-rc.1`.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("p", "acme", "pre", "2.1.0-alpha.3")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .no_matching_version);
    }

    // 4. Both `2.1.0-rc.1` and `2.1.0` visited on line 2 -> `2.1.0` (release) wins.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("p", "acme", "ask-pre", "1.0"),
                regDep("r", "acme", "ask-rel", "1.0"),
            },
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("2.1.0"), findSelected(owned.result.ok, "acme", "both").?.version));
    }

    // 5. `2.0.0` (release) and `2.1.0-alpha.1` (explicit pre-release) on line 2 -> `2.1.0-alpha.1` wins.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("p1", "acme", "pre", "2.0.0"),
                regDep("p2", "acme", "pre", "2.1.0-alpha.1"),
            },
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("2.1.0-alpha.1"), findSelected(owned.result.ok, "acme", "pre").?.version));
    }
}

test "select: yanked versions are skipped unless already in lockfile (including pre-releases and origin isolation)" {
    const gpa = testing.allocator;
    const versions = [_]IndexVersion{
        .{ .version = v("1.0.0"), .sha256 = sha('1'), .mahina = v("0.1.0"), .yanked = true },
        .{ .version = v("1.1.0"), .sha256 = sha('2'), .mahina = v("0.1.0"), .yanked = false },
        .{ .version = v("1.2.0"), .sha256 = sha('3'), .mahina = v("0.1.0"), .yanked = true },
        .{ .version = v("1.3.0-rc.1"), .sha256 = sha('4'), .mahina = v("0.1.0"), .yanked = true },
    };
    const entries = [_]MemEntry{
        .{ .origin = default_origin, .id = idOf("acme", "y"), .versions = &versions },
        .{ .origin = alt_origin, .id = idOf("acme", "y"), .versions = &versions },
    };
    var mp = MemProvider{ .entries = &entries };

    // 1. Fresh resolve for 1.0.0 skips yanked 1.0.0 and picks 1.1.0.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.0.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(Version.eql(v("1.1.0"), findSelected(owned.result.ok, "acme", "y").?.version));
    }

    // 2. Fresh resolve for 1.2.0 fails with `only_yanked`.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.2.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expectEqual(select.NoMatchReason.only_yanked, owned.result.err.kind.no_matching_version.reason);
    }

    // 3. With 1.0.0 in lockfile (via `lockedFromLockfile`), 1.0.0 stays valid!
    {
        const lf: lockfile.Lockfile = .{
            .inputs = sha('0'),
            .entries = &.{.{ .registry = .{
                .id = idOf("acme", "y"),
                .version = v("1.0.0"),
                .registry = default_origin,
                .sha256 = sha('1'),
                .mahina = v("0.1.0"),
            } }},
        };
        const locked = try select.lockedFromLockfile(gpa, lf);
        defer gpa.free(locked);
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.0.0")},
        }, mp.provider(), .{ .locked = locked });
        defer owned.deinit();
        try testing.expect(Version.eql(v("1.0.0"), findSelected(owned.result.ok, "acme", "y").?.version));

        // Locking on `default_origin` does NOT unlock yanked 1.0.0 on `alt_origin`!
        var owned_alt = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.0.0")},
            .registries = &.{.{ .namespace = "acme", .origin = alt_origin }},
        }, mp.provider(), .{ .locked = locked });
        defer owned_alt.deinit();
        try testing.expect(Version.eql(v("1.1.0"), findSelected(owned_alt.result.ok, "acme", "y").?.version));
    }

    // 4. Yanked pre-release `1.3.0-rc.1`: refused fresh, accepted if locked.
    {
        var owned_fresh = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.3.0-rc.1")},
        }, mp.provider(), .{});
        defer owned_fresh.deinit();
        try testing.expect(owned_fresh.result == .err);
        try testing.expectEqual(select.NoMatchReason.only_yanked, owned_fresh.result.err.kind.no_matching_version.reason);

        var owned_locked = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("y", "acme", "y", "1.3.0-rc.1")},
        }, mp.provider(), .{ .locked = &.{.{
            .registry = default_origin,
            .id = idOf("acme", "y"),
            .version = v("1.3.0-rc.1"),
        }} });
        defer owned_locked.deinit();
        try testing.expect(Version.eql(v("1.3.0-rc.1"), findSelected(owned_locked.result.ok, "acme", "y").?.version));
    }
}

test "select: missing package, missing version, invalid index, and provider error all report full chain" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{ .id = idOf("acme", "top"), .versions = &.{idxVer("1.0.0", &.{idxDep("mid", "acme", "mid", "2.0.0")})} },
        .{ .id = idOf("acme", "mid"), .versions = &.{idxVer("2.0.0", &.{idxDep("miss", "acme", "missing", "1.0.0")})} },
        .{ .id = idOf("acme", "badver"), .versions = &.{idxVer("1.0.0", &.{})} },
        .{ .id = idOf("acme", "dupver"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("1.0.0", &.{}) } },
        .{ .id = idOf("acme", "dupdep"), .versions = &.{idxVer("1.0.0", &.{
            idxDep("k", "acme", "badver", "1.0.0"),
            idxDep("k", "acme", "badver", "1.0.0"),
        })} },
        .{ .id = idOf("acme", "boom"), .versions = &.{}, .err = "500 internal error" },
    };
    var mp = MemProvider{ .entries = &entries };

    // Missing transitive package -> full chain `project -> acme/top@1.0.0 -> acme/mid@2.0.0`.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("top", "acme", "top", "1.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .package_not_found);
        try testing.expectEqual(@as(usize, 3), owned.result.err.kind.package_not_found.chain.len);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, "project -> acme/top@1.0.0 -> acme/mid@2.0.0") != null);
    }

    // Missing version.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("bv", "acme", "badver", "1.5.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .no_matching_version);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, "required by: project") != null);
    }

    // Duplicate version in index -> invalid_index.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("dv", "acme", "dupver", "1.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .invalid_index);
    }

    // Duplicate dep key in index -> invalid_index.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("dd", "acme", "dupdep", "1.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .invalid_index);
    }

    // Provider error -> provider_error with detail and chain.
    {
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{regDep("b", "acme", "boom", "1.0")},
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result == .err);
        try testing.expect(owned.result.err.kind == .provider_error);
        try testing.expect(std.mem.indexOf(u8, owned.result.err.message, "500 internal error") != null);
    }
}

test "select: path deps (transitive, rebasing, cycles, own registries), mahina post-check, and lockfile round-trip" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{
            .id = idOf("serialexp", "csv"),
            .versions = &.{
                .{ .version = v("2.1.0"), .sha256 = sha('1'), .mahina = v("0.1.0") },
                .{ .version = v("2.2.0"), .sha256 = sha('2'), .mahina = v("0.5.0") },
            },
        },
        .{
            .origin = alt_origin,
            .id = idOf("acme", "priv"),
            .versions = &.{.{ .version = v("1.0.0"), .sha256 = sha('3'), .mahina = v("0.2.0") }},
        },
    };
    var mp = MemProvider{ .entries = &entries };

    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("csv", "serialexp", "csv", "2.1"),
            pathDep("u", "./deps/a/"),
        },
    }, mp.provider(), .{
        .path_deps = &.{
            .{
                .path = "deps/a",
                .dependencies = &.{
                    pathDep("b", "../b"),
                    regDep("csv", "serialexp", "csv", "2.2"),
                },
            },
            .{
                .path = "deps/b",
                .dependencies = &.{
                    pathDep("a", "../a"), // cycle between path deps
                    regDep("p", "acme", "priv", "1.0"),
                },
                .registries = &.{.{ .namespace = "acme", .origin = alt_origin }},
            },
            .{
                .path = "deps/unused", // unreachable -> excluded from output
                .dependencies = &.{regDep("nope", "acme", "does-not-exist", "1.0")},
            },
        },
    });
    defer owned.deinit();

    const g = owned.result.ok;
    try testing.expectEqual(@as(usize, 2), g.packages.len);
    try testing.expectEqual(@as(usize, 2), g.path_packages.len);
    try testing.expect(Version.eql(v("2.2.0"), findSelected(g, "serialexp", "csv").?.version));
    try testing.expectEqualStrings(alt_origin, findSelected(g, "acme", "priv").?.registry);
    try testing.expectEqualStrings("deps/a", g.path_packages[0].path);
    try testing.expectEqualStrings("deps/b", g.path_packages[1].path);

    // Selection itself did NOT reject `mahina = "0.5.0"` (§3); `checkMahinaVersion` reports it.
    const mismatch = select.checkMahinaVersion(g, v("0.2.0")).?;
    try testing.expect(mismatch.source == .registry);
    try testing.expect(PackageId.eql(idOf("serialexp", "csv"), mismatch.source.registry.id));
    try testing.expect(Version.eql(v("0.5.0"), mismatch.required_mahina));
    try testing.expect(select.checkMahinaVersion(g, v("0.5.0")) == null);

    // Round-trip through `lockfile.write` and `lockfile.parseOwned`!
    const lf_entries = try g.toLockfileEntries(gpa);
    defer gpa.free(lf_entries);
    const lf_bytes = try lockfile.write(gpa, .{ .inputs = sha('f'), .entries = lf_entries });
    defer gpa.free(lf_bytes);
    var parsed = try lockfile.parseOwned(gpa, lf_bytes);
    defer parsed.deinit();
    try testing.expect(parsed.result == .ok);
    try testing.expectEqual(@as(usize, 4), parsed.result.ok.entries.len);
}

test "select: order independence for both selected graphs and error reports across 20 random shuffles" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x92_06_0001);
    const rand = prng.random();

    // A. Complex valid graph -> lockfile bytes must be identical across 20 shuffles.
    const base_proj_deps = [_]manifest.Dependency{
        regDep("a", "acme", "a", "1.0"),
        regDep("b", "acme", "b", "1.0"),
        regDep("c", "acme", "c", "1.0"),
        pathDep("p1", "deps/p1"),
    };
    const a10_deps = [_]IndexDep{ idxDep("d", "acme", "d", "1.2"), idxDep("b", "acme", "b", "1.1") };
    const b10_deps = [_]IndexDep{ idxDep("old", "acme", "old", "1.0"), idxDep("d", "acme", "d", "2.0") };
    const b11_deps = [_]IndexDep{ idxDep("d", "acme", "d", "1.3"), idxDep("e", "std", "e", "1.0") };
    const c10_deps = [_]IndexDep{ idxDep("d", "acme", "d", "1.1"), idxDep("a", "acme", "a", "1.0") };

    var baseline_bytes: ?[]u8 = null;
    defer if (baseline_bytes) |b| gpa.free(b);

    for (0..20) |_| {
        var proj_deps = base_proj_deps;
        rand.shuffle(manifest.Dependency, &proj_deps);

        var a_deps = a10_deps;
        rand.shuffle(IndexDep, &a_deps);
        var b0_deps = b10_deps;
        rand.shuffle(IndexDep, &b0_deps);
        var b1_deps = b11_deps;
        rand.shuffle(IndexDep, &b1_deps);
        var c_deps = c10_deps;
        rand.shuffle(IndexDep, &c_deps);

        var d_vers = [_]IndexVersion{
            idxVer("1.0.0", &.{}),
            idxVer("1.1.0", &.{}),
            idxVer("1.2.0", &.{}),
            idxVer("1.3.0", &.{}),
            idxVer("1.4.0", &.{}),
            idxVer("2.0.0", &.{}),
        };
        rand.shuffle(IndexVersion, &d_vers);

        var b_vers = [_]IndexVersion{
            idxVer("1.0.0", &b0_deps),
            idxVer("1.1.0", &b1_deps),
        };
        rand.shuffle(IndexVersion, &b_vers);

        var entries = [_]MemEntry{
            .{ .id = idOf("acme", "a"), .versions = &.{idxVer("1.0.0", &a_deps)} },
            .{ .id = idOf("acme", "b"), .versions = &b_vers },
            .{ .id = idOf("acme", "c"), .versions = &.{idxVer("1.0.0", &c_deps)} },
            .{ .id = idOf("acme", "d"), .versions = &d_vers },
            .{ .id = idOf("acme", "old"), .versions = &.{idxVer("1.0.0", &.{})} },
            .{ .id = idOf("std", "e"), .versions = &.{idxVer("1.0.0", &.{})} },
        };
        rand.shuffle(MemEntry, &entries);

        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{ .dependencies = &proj_deps }, mp.provider(), .{
            .path_deps = &.{.{ .path = "deps/p1", .dependencies = &.{regDep("d", "acme", "d", "1.2")} }},
        });
        defer owned.deinit();

        const lf_entries = try owned.result.ok.toLockfileEntries(gpa);
        defer gpa.free(lf_entries);
        const bytes = try lockfile.write(gpa, .{ .inputs = sha('9'), .entries = lf_entries });
        if (baseline_bytes) |want| {
            defer gpa.free(bytes);
            try testing.expectEqualStrings(want, bytes);
        } else {
            baseline_bytes = bytes;
        }
    }

    // B. Multi-conflict error graph -> exact same error message across 20 shuffles!
    var err_baseline: ?[]u8 = null;
    defer if (err_baseline) |b| gpa.free(b);
    for (0..20) |_| {
        var proj_deps = [_]manifest.Dependency{
            regDep("x1", "acme", "x", "1.0"),
            regDep("x2", "acme", "x", "2.0"),
            regDep("y1", "acme", "y", "1.0"),
            regDep("y2", "acme", "y", "2.0"),
        };
        rand.shuffle(manifest.Dependency, &proj_deps);
        const entries = [_]MemEntry{
            .{ .id = idOf("acme", "x"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("2.0.0", &.{}) } },
            .{ .id = idOf("acme", "y"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("2.0.0", &.{}) } },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{ .dependencies = &proj_deps }, mp.provider(), .{});
        defer owned.deinit();
        const msg = owned.result.err.message;
        if (err_baseline) |want| {
            try testing.expectEqualStrings(want, msg);
        } else {
            err_baseline = try gpa.dupe(u8, msg);
        }
    }
}

// ---- Independent brute-force reference oracle + property tests ---------------

const RefPkg = struct {
    origin: []const u8,
    id: PackageId,
    version: Version,
};

const RefOutcome = union(enum) {
    ok: struct {
        pkgs: []RefPkg, // sorted by (namespace, name)
        pruned_away_missing: bool,
    },
    err_tag: std.meta.Tag(select.SelectionError.Kind),

    fn deinit(self: RefOutcome, a: std.mem.Allocator) void {
        switch (self) {
            .ok => |s| a.free(s.pkgs),
            .err_tag => {},
        }
    }
};

/// Completely independent textbook fixed-point implementation of doc 92 §6
/// Steps 1–4 using linear scans and `while (changed)` loops (zero binary search,
/// zero sorted queues) as an oracle for property tests on small random graphs.
fn bruteForceReference(
    a: std.mem.Allocator,
    project: ProjectInput,
    entries: []const MemEntry,
    locked: []const LockedVersion,
) !RefOutcome {
    const Node = struct {
        origin: []const u8,
        id: PackageId,
        ver_idx: usize,
        entry_idx: usize,
    };

    const isLocked = struct {
        fn check(lks: []const LockedVersion, origin: []const u8, id: PackageId, ver_v: Version) bool {
            for (lks) |lk| {
                if (std.mem.eql(u8, lk.registry, origin) and PackageId.eql(lk.id, id) and Version.eql(lk.version, ver_v)) return true;
            }
            return false;
        }
    }.check;

    const findLowest = struct {
        fn find(
            ents: []const MemEntry,
            lks: []const LockedVersion,
            origin: []const u8,
            id: PackageId,
            req: Version,
        ) union(enum) { ok: struct { entry_idx: usize, ver_idx: usize }, not_found, no_match } {
            var e_idx: ?usize = null;
            for (ents, 0..) |e, i| {
                if (std.mem.eql(u8, e.origin, origin) and PackageId.eql(e.id, id)) {
                    e_idx = i;
                    break;
                }
            }
            const ei = e_idx orelse return .not_found;
            const vers = ents[ei].versions;
            var best_vi: ?usize = null;
            for (vers, 0..) |iv, vi| {
                if (iv.yanked and !isLocked(lks, origin, id, iv.version)) continue;
                if (!iv.version.satisfies(req)) continue;
                if (best_vi == null or Version.order(iv.version, vers[best_vi.?].version) == .lt) {
                    best_vi = vi;
                }
            }
            if (best_vi) |vi| return .{ .ok = .{ .entry_idx = ei, .ver_idx = vi } };
            return .no_match;
        }
    }.find;

    const origFor = struct {
        fn get(regs: []const manifest.Registry, ns: []const u8) []const u8 {
            if (std.mem.eql(u8, ns, "std")) return default_origin;
            for (regs) |r| if (std.mem.eql(u8, r.namespace, ns)) return r.origin;
            return default_origin;
        }
    }.get;

    // Step 1: fixed-point Walk (§6.3: missing package / no matching version add no
    // version and are deferred until after Step 3 pruning).
    var visited: std.ArrayList(Node) = .empty;
    defer visited.deinit(a);
    var walk_had_missing = false;

    for (project.dependencies) |d| {
        const r = d.spec.registry;
        const origin = origFor(project.registries, r.id.namespace);
        switch (findLowest(entries, locked, origin, r.id, r.version)) {
            .not_found, .no_match => walk_had_missing = true,
            .ok => |hit| {
                var dup = false;
                for (visited.items) |n| if (n.entry_idx == hit.entry_idx and n.ver_idx == hit.ver_idx) {
                    dup = true;
                    break;
                };
                if (!dup) try visited.append(a, .{ .origin = origin, .id = r.id, .entry_idx = hit.entry_idx, .ver_idx = hit.ver_idx });
            },
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        const cur_len = visited.items.len;
        for (0..cur_len) |i| {
            const node = visited.items[i];
            const iv = entries[node.entry_idx].versions[node.ver_idx];
            for (iv.deps) |d| {
                const origin = if (std.mem.eql(u8, d.id.namespace, "std")) default_origin else node.origin;
                switch (findLowest(entries, locked, origin, d.id, d.version)) {
                    .not_found, .no_match => walk_had_missing = true,
                    .ok => |hit| {
                        var dup = false;
                        for (visited.items) |n| if (n.entry_idx == hit.entry_idx and n.ver_idx == hit.ver_idx) {
                            dup = true;
                            break;
                        };
                        if (!dup) {
                            try visited.append(a, .{ .origin = origin, .id = d.id, .entry_idx = hit.entry_idx, .ver_idx = hit.ver_idx });
                            changed = true;
                        }
                    },
                }
            }
        }
    }

    // Step 2: Choose max per `(entry_idx, line)`.
    const Chosen = struct {
        entry_idx: usize,
        ver_idx: usize,
        line: Version.Line,
    };
    var chosen: std.ArrayList(Chosen) = .empty;
    defer chosen.deinit(a);
    for (visited.items) |n| {
        const nv = entries[n.entry_idx].versions[n.ver_idx].version;
        const ln = nv.line();
        var found = false;
        for (chosen.items) |*c| {
            if (c.entry_idx == n.entry_idx and c.line.eql(ln)) {
                if (Version.order(nv, entries[c.entry_idx].versions[c.ver_idx].version) == .gt) {
                    c.ver_idx = n.ver_idx;
                }
                found = true;
                break;
            }
        }
        if (!found) try chosen.append(a, .{ .entry_idx = n.entry_idx, .ver_idx = n.ver_idx, .line = ln });
    }

    // Step 3: fixed-point Prune from project through `chosen`.
    const findChosen = struct {
        fn get(ch: []const Chosen, ents: []const MemEntry, origin: []const u8, id: PackageId, ln: Version.Line) usize {
            for (ch, 0..) |c, ci| {
                const e = ents[c.entry_idx];
                if (std.mem.eql(u8, e.origin, origin) and PackageId.eql(e.id, id) and c.line.eql(ln)) return ci;
            }
            unreachable;
        }
    }.get;

    const SurvFail = struct {
        id: PackageId,
        origin: []const u8,
        req_ver: Version,
        tag: std.meta.Tag(select.SelectionError.Kind),
    };
    var surv_fails: std.ArrayList(SurvFail) = .empty;
    defer surv_fails.deinit(a);

    const kept = try a.alloc(bool, chosen.items.len);
    defer a.free(kept);
    @memset(kept, false);

    for (project.dependencies) |d| {
        const r = d.spec.registry;
        const origin = origFor(project.registries, r.id.namespace);
        switch (findLowest(entries, locked, origin, r.id, r.version)) {
            .not_found => try surv_fails.append(a, .{ .id = r.id, .origin = origin, .req_ver = r.version, .tag = .package_not_found }),
            .no_match => try surv_fails.append(a, .{ .id = r.id, .origin = origin, .req_ver = r.version, .tag = .no_matching_version }),
            .ok => kept[findChosen(chosen.items, entries, origin, r.id, r.version.line())] = true,
        }
    }

    const expanded = try a.alloc(bool, chosen.items.len);
    defer a.free(expanded);
    @memset(expanded, false);

    changed = true;
    while (changed) {
        changed = false;
        for (chosen.items, 0..) |c, ci| {
            if (!kept[ci] or expanded[ci]) continue;
            expanded[ci] = true;
            const e = entries[c.entry_idx];
            const iv = e.versions[c.ver_idx];
            for (iv.deps) |d| {
                const origin = if (std.mem.eql(u8, d.id.namespace, "std")) default_origin else e.origin;
                switch (findLowest(entries, locked, origin, d.id, d.version)) {
                    .not_found => try surv_fails.append(a, .{ .id = d.id, .origin = origin, .req_ver = d.version, .tag = .package_not_found }),
                    .no_match => try surv_fails.append(a, .{ .id = d.id, .origin = origin, .req_ver = d.version, .tag = .no_matching_version }),
                    .ok => {
                        const ti = findChosen(chosen.items, entries, origin, d.id, d.version.line());
                        if (!kept[ti]) {
                            kept[ti] = true;
                            changed = true;
                        }
                    },
                }
            }
        }
    }

    if (surv_fails.items.len > 0) {
        std.mem.sort(SurvFail, surv_fails.items, {}, struct {
            fn lt(_: void, x: SurvFail, y: SurvFail) bool {
                const c1 = std.mem.order(u8, x.id.namespace, y.id.namespace);
                if (c1 != .eq) return c1 == .lt;
                const c2 = std.mem.order(u8, x.id.name, y.id.name);
                if (c2 != .eq) return c2 == .lt;
                const c3 = std.mem.order(u8, x.origin, y.origin);
                if (c3 != .eq) return c3 == .lt;
                return Version.order(x.req_ver, y.req_ver) == .lt;
            }
        }.lt);
        return .{ .err_tag = surv_fails.items[0].tag };
    }

    // Step 4: pairwise Check on kept entries.
    var out: std.ArrayList(RefPkg) = .empty;
    errdefer out.deinit(a);
    for (chosen.items, 0..) |c, ci| {
        if (!kept[ci]) continue;
        const e = entries[c.entry_idx];
        try out.append(a, .{
            .origin = e.origin,
            .id = e.id,
            .version = e.versions[c.ver_idx].version,
        });
    }

    // Sort canonically by (namespace, name, origin, version) to match conflict priority.
    std.mem.sort(RefPkg, out.items, {}, struct {
        fn lt(_: void, x: RefPkg, y: RefPkg) bool {
            const c1 = std.mem.order(u8, x.id.namespace, y.id.namespace);
            if (c1 != .eq) return c1 == .lt;
            const c2 = std.mem.order(u8, x.id.name, y.id.name);
            if (c2 != .eq) return c2 == .lt;
            const c3 = std.mem.order(u8, x.origin, y.origin);
            if (c3 != .eq) return c3 == .lt;
            return Version.order(x.version, y.version) == .lt;
        }
    }.lt);

    if (out.items.len >= 2) {
        for (0..out.items.len - 1) |i| {
            const x = out.items[i];
            const y = out.items[i + 1];
            if (PackageId.eql(x.id, y.id)) {
                out.deinit(a);
                if (!std.mem.eql(u8, x.origin, y.origin)) return .{ .err_tag = .conflicting_registries };
                return .{ .err_tag = .conflicting_lines };
            }
        }
    }

    return .{ .ok = .{ .pkgs = try out.toOwnedSlice(a), .pruned_away_missing = walk_had_missing } };
}

test "select: property tests against brute-force reference across 320 random graphs + permutation invariance" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5e1e_c700_0250);
    const rand = prng.random();

    const pkg_names = [_][]const u8{ "p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7" };
    const namespaces = [_][]const u8{ "std", "acme", "beta" };
    const version_pool = [_][]const u8{
        "0.1.0",        "0.1.1",        "0.2.0",
        "1.0.0",        "1.1.0-rc.1",   "1.1.0",
        "1.2.0",        "2.0.0",        "2.1.0",
    };

    var ok_count: usize = 0;
    var pruned_away_missing_count: usize = 0;
    var err_not_found: usize = 0;
    var err_no_match: usize = 0;
    var err_lines: usize = 0;
    var err_regs: usize = 0;

    for (0..320) |iter| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        // Iterations 0..199: sparse mixed graphs.
        // Iterations 200..249: dense multi-registry graphs (Step 4 conflicts).
        // Iterations 250..319: upgrade-heavy graphs where lower versions often
        // carry broken/missing deps that higher versions drop (§6.3 pruning).
        const dense = iter >= 200 and iter < 250;
        const upgrade_prune = iter >= 250;

        const n_pkgs: usize = 2 + rand.uintLessThan(usize, 6); // 2..7 packages
        const pkg_ids = try aa.alloc(PackageId, n_pkgs);
        for (0..n_pkgs) |i| {
            pkg_ids[i] = .{
                .namespace = namespaces[rand.uintLessThan(usize, namespaces.len)],
                .name = pkg_names[i],
            };
        }

        // Occasionally map `acme` to `alt_origin` in project registries.
        const use_alt = if (upgrade_prune) false else (dense or rand.boolean());
        const proj_regs: []const manifest.Registry = if (use_alt)
            &.{.{ .namespace = "acme", .origin = alt_origin }}
        else
            &.{};

        // Build random indexes on default_origin (and alt_origin if use_alt).
        var mem_entries: std.ArrayList(MemEntry) = .empty;
        var locked: std.ArrayList(LockedVersion) = .empty;

        const origins: []const []const u8 = if (use_alt) &.{ default_origin, alt_origin } else &.{default_origin};
        for (origins) |orig| {
            for (0..n_pkgs) |pi| {
                // `std/*` only lives on default_origin.
                if (std.mem.eql(u8, pkg_ids[pi].namespace, "std") and !std.mem.eql(u8, orig, default_origin)) continue;
                // 8% chance package is missing from this origin (0% in dense/upgrade_prune pass).
                if (!dense and !upgrade_prune and rand.uintLessThan(usize, 100) < 8) continue;

                // Pick a random subset of versions from `version_pool`.
                var vers: std.ArrayList(IndexVersion) = .empty;
                if (upgrade_prune) {
                    // Populate line 1 releases (`1.0.0`, `1.1.0`, `1.2.0`): lower versions
                    // frequently depend on a missing package or unsatisfiable version,
                    // while `1.2.0` has clean deps (or none), exercising §6.3 pruning.
                    const line1 = [_][]const u8{ "1.0.0", "1.1.0", "1.2.0" };
                    for (line1, 0..) |vs, vi| {
                        var deps: std.ArrayList(IndexDep) = .empty;
                        if (vi < 2 and rand.uintLessThan(usize, 100) < 60) {
                            if (rand.boolean()) {
                                try deps.append(aa, .{ .key = "gone", .id = idOf("acme", "gone"), .version = v("1.0.0") });
                            } else {
                                const target = rand.uintLessThan(usize, n_pkgs);
                                try deps.append(aa, .{ .key = "hi", .id = pkg_ids[target], .version = v("1.9.0") });
                            }
                        } else if (rand.uintLessThan(usize, 100) < 55) {
                            const target = rand.uintLessThan(usize, n_pkgs);
                            const req_vs = line1[rand.uintLessThan(usize, line1.len)];
                            try deps.append(aa, .{ .key = "d0", .id = pkg_ids[target], .version = v(req_vs) });
                        }
                        try vers.append(aa, .{
                            .version = v(vs),
                            .sha256 = sha('a'),
                            .mahina = v("0.1.0"),
                            .deps = try deps.toOwnedSlice(aa),
                            .yanked = false,
                        });
                    }
                } else {
                    const keep_pct: usize = if (dense) 90 else 45;
                    for (version_pool) |vs| {
                        if (rand.uintLessThan(usize, 100) >= keep_pct) continue;
                        const yanked = rand.uintLessThan(usize, 100) < 15;
                        if (yanked and rand.uintLessThan(usize, 100) < 35) {
                            try locked.append(aa, .{ .registry = orig, .id = pkg_ids[pi], .version = v(vs) });
                        }
                        // 0..2 random deps (cycles allowed!).
                        const n_deps = rand.uintLessThan(usize, 3);
                        var deps: std.ArrayList(IndexDep) = .empty;
                        for (0..n_deps) |di| {
                            const target = rand.uintLessThan(usize, n_pkgs);
                            const req_v = v(version_pool[rand.uintLessThan(usize, version_pool.len)]);
                            const key = try std.fmt.allocPrint(aa, "d{d}", .{di});
                            try deps.append(aa, .{ .key = key, .id = pkg_ids[target], .version = req_v });
                        }
                        try vers.append(aa, .{
                            .version = v(vs),
                            .sha256 = sha('a'),
                            .mahina = v("0.1.0"),
                            .deps = try deps.toOwnedSlice(aa),
                            .yanked = yanked,
                        });
                    }
                }
                // Shuffle versions so `select` exercises its unsorted ingestion path too!
                rand.shuffle(IndexVersion, vers.items);
                try mem_entries.append(aa, .{
                    .origin = orig,
                    .id = pkg_ids[pi],
                    .versions = try vers.toOwnedSlice(aa),
                });
            }
        }

        // 1..3 root project deps.
        const n_root: usize = if (upgrade_prune) 2 + rand.uintLessThan(usize, 2) else 1 + rand.uintLessThan(usize, 3);
        var root_deps: std.ArrayList(manifest.Dependency) = .empty;
        const line1_pool = [_][]const u8{ "1.0.0", "1.1.0", "1.2.0" };
        for (0..n_root) |ri| {
            const target = rand.uintLessThan(usize, n_pkgs);
            const req_v = if (upgrade_prune)
                v(line1_pool[rand.uintLessThan(usize, line1_pool.len)])
            else
                v(version_pool[rand.uintLessThan(usize, version_pool.len)]);
            const key = try std.fmt.allocPrint(aa, "r{d}", .{ri});
            try root_deps.append(aa, .{
                .key = key,
                .spec = .{ .registry = .{ .id = pkg_ids[target], .version = req_v } },
            });
        }
        const proj: ProjectInput = .{
            .dependencies = try root_deps.toOwnedSlice(aa),
            .registries = proj_regs,
        };

        var mp = MemProvider{ .entries = mem_entries.items };
        var got = try select.selectOwned(gpa, proj, mp.provider(), .{ .locked = locked.items });
        defer got.deinit();

        const ref = try bruteForceReference(gpa, proj, mem_entries.items, locked.items);
        defer ref.deinit(gpa);

        switch (got.result) {
            .ok => |g| {
                ok_count += 1;
                try testing.expect(ref == .ok);
                if (ref.ok.pruned_away_missing) pruned_away_missing_count += 1;
                try testing.expectEqual(ref.ok.pkgs.len, g.packages.len);
                for (ref.ok.pkgs, g.packages) |rp, gp| {
                    try testing.expect(PackageId.eql(rp.id, gp.id));
                    try testing.expectEqualStrings(rp.origin, gp.registry);
                    try testing.expect(Version.eql(rp.version, gp.version));
                }
            },
            .err => |e| {
                const tag = std.meta.activeTag(e.kind);
                switch (tag) {
                    .package_not_found => err_not_found += 1,
                    .no_matching_version => err_no_match += 1,
                    .conflicting_lines => err_lines += 1,
                    .conflicting_registries => err_regs += 1,
                    else => {},
                }
                // Both selector and reference defer missing/no-match to Step 3 and
                // sort canonically before Step 4, so every error tag must match exactly!
                try testing.expect(ref == .err_tag);
                try testing.expectEqual(ref.err_tag, tag);
            },
        }

        // Permutation invariance check on every single generated graph!
        const shuf_deps = try aa.dupe(manifest.Dependency, proj.dependencies);
        rand.shuffle(manifest.Dependency, shuf_deps);
        const shuf_entries = try aa.dupe(MemEntry, mem_entries.items);
        rand.shuffle(MemEntry, shuf_entries);
        var mp2 = MemProvider{ .entries = shuf_entries };
        var got2 = try select.selectOwned(gpa, .{ .dependencies = shuf_deps, .registries = proj.registries }, mp2.provider(), .{ .locked = locked.items });
        defer got2.deinit();

        switch (got.result) {
            .ok => |g1| {
                const g2 = got2.result.ok;
                try testing.expectEqual(g1.packages.len, g2.packages.len);
                for (g1.packages, g2.packages) |p1, p2| {
                    try testing.expect(PackageId.eql(p1.id, p2.id));
                    try testing.expect(Version.eql(p1.version, p2.version));
                    try testing.expectEqualStrings(p1.registry, p2.registry);
                }
            },
            .err => |e1| {
                try testing.expect(got2.result == .err);
                try testing.expectEqualStrings(e1.message, got2.result.err.message);
            },
        }
    }

    // Ensure the random suite actually exercised every major outcome class,
    // including pruned-away missing/no-match requests on losing versions (§6.3)!
    try testing.expect(ok_count > 10);
    try testing.expect(pruned_away_missing_count >= 10);
    try testing.expect(err_not_found > 5);
    try testing.expect(err_no_match > 10);
    try testing.expect(err_lines > 5);
    try testing.expect(err_regs > 0);
}

// ---- Scale & complexity tests (§12, counts not wall clocks) ------------------

test "select: scale (§12) 1,000 packages x 20 versions each (20,000 versions) with diamonds and cycles" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const n_pkgs: usize = 1000;
    const vers_per_pkg: usize = 20;

    // Pre-build 1,000 package names `pkg-0000` .. `pkg-0999`.
    const names = try aa.alloc([]const u8, n_pkgs);
    for (0..n_pkgs) |i| {
        names[i] = try std.fmt.allocPrint(aa, "pkg-{d:0>4}", .{i});
    }

    // Each package `i` has 20 versions `1.0.0 .. 1.19.0` (with some yanked).
    // Package `i` depends on `(i+1) % 1000` (a full 1000-node cycle!) and
    // `(i*2 + 1) % 1000` (creating dense diamonds), asking for bump versions.
    const GraphCtx = struct {
        names: []const []const u8,
        indexes: []PackageIndex,

        fn fetch(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
            id: PackageId,
        ) std.mem.Allocator.Error!FetchResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const idx = std.fmt.parseInt(usize, id.name["pkg-".len..], 10) catch return .not_found;
            if (idx >= self.indexes.len) return .not_found;
            return .{ .ok = self.indexes[idx] };
        }
    };

    const indexes = try aa.alloc(PackageIndex, n_pkgs);
    for (0..n_pkgs) |i| {
        const vers = try aa.alloc(IndexVersion, vers_per_pkg);
        const next1 = (i + 1) % n_pkgs;
        const next2 = (i * 2 + 1) % n_pkgs;
        for (0..vers_per_pkg) |vi| {
            const deps = try aa.alloc(IndexDep, 2);
            deps[0] = .{
                .key = "d1",
                .id = idOf("acme", names[next1]),
                .version = .{ .major = 1, .minor = @intCast((i + vi) % 10), .patch = 0 },
            };
            deps[1] = .{
                .key = "d2",
                .id = idOf("acme", names[next2]),
                .version = .{ .major = 1, .minor = @intCast((i * 3 + vi) % 15), .patch = 0 },
            };
            vers[vi] = .{
                .version = .{ .major = 1, .minor = @intCast(vi), .patch = 0 },
                .sha256 = sha('a'),
                .size = 512,
                .mahina = .{ .major = 0, .minor = 1, .patch = 0 },
                .deps = deps,
                .yanked = (vi == 17 or vi == 18),
            };
        }
        indexes[i] = .{ .versions = vers };
    }

    var gctx = GraphCtx{ .names = names, .indexes = indexes };
    const provider: IndexProvider = .{ .ctx = &gctx, .fetch = GraphCtx.fetch };

    var stats: select.Stats = .{};
    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{regDep("root", "acme", names[0], "1.0.0")},
    }, provider, .{ .stats = &stats });
    defer owned.deinit();

    const g = owned.result.ok;
    try testing.expectEqual(n_pkgs, g.packages.len);
    // Complexity bounds (§12, Rule #20 & #22):
    // 1. Each of the 1,000 packages fetched EXACTLY ONCE.
    try testing.expectEqual(n_pkgs, stats.index_fetches);
    // 2. Every visited version walked at most once (bounded by total versions).
    try testing.expect(stats.versions_visited >= n_pkgs);
    try testing.expect(stats.versions_visited <= n_pkgs * vers_per_pkg);
    // 3. Binary search steps per edge are strictly O(log 20) <= 6 (never linear in 20!).
    try testing.expect(stats.binary_search_steps <= stats.edges_walked * 6);
}

test "select: adversarial scale (§12) 10,000 versions (9,998 yanked/prerelease) uses pure O(log V) lookups" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // Hot target package has 10,000 versions on line 1:
    // - 1.0.0..1.4998.0: yanked releases
    // - 1.4999.0: eligible release
    // - 1.5000.0-alpha.1 .. 1.9998.0-alpha.1: pre-releases
    // - 1.9999.0: eligible release
    const n_vers: usize = 10_000;
    const hot_vers = try aa.alloc(IndexVersion, n_vers);
    for (0..n_vers) |vi| {
        const is_pre = (vi >= 5000 and vi < 9999);
        const is_yanked = (vi < 4999);
        hot_vers[vi] = .{
            .version = .{
                .major = 1,
                .minor = @intCast(vi),
                .patch = 0,
                .pre = if (is_pre) "alpha.1" else "",
            },
            .sha256 = sha('h'),
            .size = 256,
            .mahina = .{ .major = 0, .minor = 1, .patch = 0 },
            .deps = &.{},
            .yanked = is_yanked,
        };
    }

    // 100 callers each ask for a different version in `1.0.0..1.9900.0`.
    const n_callers: usize = 100;
    var root_deps = try aa.alloc(manifest.Dependency, n_callers);
    var entries = try aa.alloc(MemEntry, n_callers + 1);
    entries[0] = .{ .id = idOf("acme", "hot"), .versions = hot_vers };
    for (0..n_callers) |ci| {
        const cname = try std.fmt.allocPrint(aa, "caller-{d:0>3}", .{ci});
        const key = try std.fmt.allocPrint(aa, "c{d}", .{ci});
        const cdeps = try aa.alloc(IndexDep, 1);
        cdeps[0] = .{
            .key = "hot",
            .id = idOf("acme", "hot"),
            .version = .{ .major = 1, .minor = @intCast(ci * 90), .patch = 0 },
        };
        const cvers = try aa.alloc(IndexVersion, 1);
        cvers[0] = idxVer("1.0.0", cdeps);
        entries[ci + 1] = .{ .id = idOf("acme", cname), .versions = cvers };
        root_deps[ci] = regDep(key, "acme", cname, "1.0.0");
    }

    var mp = MemProvider{ .entries = entries };
    var stats: select.Stats = .{};
    var owned = try select.selectOwned(gpa, .{ .dependencies = root_deps }, mp.provider(), .{ .stats = &stats });
    defer owned.deinit();

    const g = owned.result.ok;
    try testing.expectEqual(n_callers + 1, g.packages.len);
    // Highest requested is 1.8910.0 -> skips 4,999 pre-releases in O(1) via
    // `eligible_releases` (which has length 2!) and chooses 1.9999.0!
    try testing.expect(Version.eql(v("1.9999.0"), findSelected(g, "acme", "hot").?.version));
    try testing.expectEqual(n_callers + 1, stats.index_fetches);
    // Each lookup on `eligible_releases` (len 2) takes <= 2 steps, and caller lookups take 1 step!
    // Total steps across 200 edges must be tiny (never scanning the 9,998 ineligible versions!).
    try testing.expect(stats.binary_search_steps <= stats.edges_walked * 3);
}

// ---- §6.3 deferred missing/no-match, full checkMahinaVersion, and OOM tests --

test "select: §6.3 losing version's missing package or withdrawn-only dep is pruned away; surviving one reports chosen chain" {
    const gpa = testing.allocator;

    // Case 1: app -> a@1.0, b@1.0; b@1.0 -> a@1.2; a@1.0.0 -> gone@1.0 (only yanked)
    // and phantom@1.0 (missing package); a@1.2.0 drops both. Selection MUST succeed!
    {
        const entries = [_]MemEntry{
            .{ .id = idOf("acme", "a"), .versions = &.{
                idxVer("1.0.0", &.{
                    idxDep("gone", "acme", "gone", "1.0"),
                    idxDep("phantom", "acme", "phantom", "1.0"),
                }),
                idxVer("1.2.0", &.{}),
            } },
            .{ .id = idOf("acme", "b"), .versions = &.{
                idxVer("1.0.0", &.{idxDep("a", "acme", "a", "1.2")}),
            } },
            .{ .id = idOf("acme", "gone"), .versions = &.{
                idxVerFull("1.0.0", &.{}, true, "0.1.0"),
            } },
        };
        var mp = MemProvider{ .entries = &entries };
        var stats: select.Stats = .{};
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("a", "acme", "a", "1.0"),
                regDep("b", "acme", "b", "1.0"),
            },
        }, mp.provider(), .{ .stats = &stats });
        defer owned.deinit();

        const g = owned.result.ok;
        try testing.expectEqual(@as(usize, 2), g.packages.len);
        try testing.expect(Version.eql(v("1.2.0"), findSelected(g, "acme", "a").?.version));
        try testing.expect(Version.eql(v("1.0.0"), findSelected(g, "acme", "b").?.version));
        try testing.expectEqual(@as(usize, 4), stats.index_fetches);
    }

    // Case 2: winning version `a@1.2.0` introduces missing `gone@1.0` -> fails with
    // chain through chosen version `project -> acme/a@1.2.0` (not losing `a@1.0.0`).
    {
        const entries = [_]MemEntry{
            .{ .id = idOf("acme", "a"), .versions = &.{
                idxVer("1.0.0", &.{}),
                idxVer("1.2.0", &.{idxDep("gone", "acme", "gone", "1.0")}),
            } },
            .{ .id = idOf("acme", "b"), .versions = &.{
                idxVer("1.0.0", &.{idxDep("a", "acme", "a", "1.2")}),
            } },
            .{ .id = idOf("acme", "gone"), .versions = &.{
                idxVerFull("1.0.0", &.{}, true, "0.1.0"),
            } },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("a", "acme", "a", "1.0"),
                regDep("b", "acme", "b", "1.0"),
            },
        }, mp.provider(), .{});
        defer owned.deinit();

        const e = owned.result.err;
        try testing.expect(e.kind == .no_matching_version);
        try testing.expectEqual(select.NoMatchReason.only_yanked, e.kind.no_matching_version.reason);
        try testing.expect(std.mem.indexOf(u8, e.message, "project -> acme/a@1.2.0") != null);
    }

    // Case 3: surviving `b@1.0.0` asks for `x@1.9.0` (no match) while surviving `a@1.0.0`
    // satisfies `x@1.0.0` on the same line -> MUST fail with `no_matching_version`.
    {
        const entries = [_]MemEntry{
            .{ .id = idOf("acme", "a"), .versions = &.{idxVer("1.0.0", &.{idxDep("x", "acme", "x", "1.0")})} },
            .{ .id = idOf("acme", "b"), .versions = &.{idxVer("1.0.0", &.{idxDep("x", "acme", "x", "1.9")})} },
            .{ .id = idOf("acme", "x"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("1.2.0", &.{}) } },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{
                regDep("a", "acme", "a", "1.0"),
                regDep("b", "acme", "b", "1.0"),
            },
        }, mp.provider(), .{});
        defer owned.deinit();

        const e = owned.result.err;
        try testing.expect(e.kind == .no_matching_version);
        try testing.expect(std.mem.indexOf(u8, e.message, "project -> acme/b@1.0.0") != null);
    }

    // Case 4: multiple surviving missing/no-match failures choose the exact same
    // error regardless of input order across 20 shuffles.
    {
        var prng = std.Random.DefaultPrng.init(0x92_06_b004);
        const rand = prng.random();
        var baseline: ?[]u8 = null;
        defer if (baseline) |b| gpa.free(b);

        for (0..20) |_| {
            var proj_deps = [_]manifest.Dependency{
                regDep("z", "acme", "z-miss", "1.0"),
                regDep("a", "acme", "a-miss", "1.0"),
                regDep("m", "acme", "m-nomatch", "1.5"),
            };
            rand.shuffle(manifest.Dependency, &proj_deps);
            const entries = [_]MemEntry{
                .{ .id = idOf("acme", "m-nomatch"), .versions = &.{idxVer("1.0.0", &.{})} },
            };
            var mp = MemProvider{ .entries = &entries };
            var owned = try select.selectOwned(gpa, .{ .dependencies = &proj_deps }, mp.provider(), .{});
            defer owned.deinit();
            const msg = owned.result.err.message;
            try testing.expect(owned.result.err.kind == .package_not_found);
            if (baseline) |want| {
                try testing.expectEqualStrings(want, msg);
            } else {
                baseline = try gpa.dupe(u8, msg);
            }
        }
    }

    // Case 5: provider_error and invalid_index on a losing version STILL stop at once.
    {
        const entries = [_]MemEntry{
            .{ .id = idOf("acme", "a"), .versions = &.{
                idxVer("1.0.0", &.{idxDep("bad", "acme", "bad", "1.0")}),
                idxVer("1.2.0", &.{}),
            } },
            .{ .id = idOf("acme", "b"), .versions = &.{idxVer("1.0.0", &.{idxDep("a", "acme", "a", "1.2")})} },
            .{ .id = idOf("acme", "bad"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("1.0.0", &.{}) } },
        };
        var mp = MemProvider{ .entries = &entries };
        var owned = try select.selectOwned(gpa, .{
            .dependencies = &.{ regDep("a", "acme", "a", "1.0"), regDep("b", "acme", "b", "1.0") },
        }, mp.provider(), .{});
        defer owned.deinit();
        try testing.expect(owned.result.err.kind == .invalid_index);
    }
}

test "select: checkMahinaVersion covers project manifest, registry packages, and reachable path deps only" {
    const gpa = testing.allocator;
    const entries = [_]MemEntry{
        .{ .id = idOf("acme", "lib"), .versions = &.{idxVerFull("1.0.0", &.{}, false, "0.3.0")} },
    };
    var mp = MemProvider{ .entries = &entries };

    var owned = try select.selectOwned(gpa, .{
        .dependencies = &.{
            regDep("lib", "acme", "lib", "1.0"),
            pathDep("u", "deps/used"),
        },
        .mahina = v("0.2.0"),
    }, mp.provider(), .{
        .path_deps = &.{
            .{ .path = "deps/used", .mahina = v("0.4.0") },
            .{ .path = "deps/unused", .mahina = v("9.9.0") },
        },
    });
    defer owned.deinit();

    const g = owned.result.ok;

    const m1 = select.checkMahinaVersion(g, v("0.1.0")).?;
    try testing.expect(m1.source == .project);
    try testing.expect(Version.eql(v("0.2.0"), m1.required_mahina));

    const m2 = select.checkMahinaVersion(g, v("0.2.0")).?;
    try testing.expect(m2.source == .registry);
    try testing.expect(PackageId.eql(idOf("acme", "lib"), m2.source.registry.id));
    try testing.expect(Version.eql(v("0.3.0"), m2.required_mahina));

    const m3 = select.checkMahinaVersion(g, v("0.3.0")).?;
    try testing.expect(m3.source == .path);
    try testing.expectEqualStrings("deps/used", m3.source.path);
    try testing.expect(Version.eql(v("0.4.0"), m3.required_mahina));

    try testing.expect(select.checkMahinaVersion(g, v("0.4.0")) == null);
}

test "select: checkAllAllocationFailures across full pipeline and every SelectionError kind" {
    const gpa = testing.allocator;

    const runFullSuccess = struct {
        fn run(a: std.mem.Allocator) !void {
            const entries = [_]MemEntry{
                .{ .id = idOf("acme", "a"), .versions = &.{
                    idxVer("1.2.0", &.{idxDep("pre", "acme", "pre", "1.0.0-rc.1")}),
                    idxVer("1.0.0", &.{idxDep("gone", "acme", "gone", "1.0")}),
                } },
                .{ .id = idOf("acme", "b"), .versions = &.{
                    idxVerFull("1.0.0", &.{idxDep("a", "acme", "a", "1.2")}, true, "0.2.0"),
                } },
                .{ .id = idOf("acme", "pre"), .versions = &.{
                    idxVer("1.0.0-rc.1", &.{}),
                } },
            };
            var mp = MemProvider{ .entries = &entries };
            var owned = try select.selectOwned(a, .{
                .dependencies = &.{
                    regDep("a", "acme", "a", "1.0"),
                    regDep("b", "acme", "b", "1.0"),
                    pathDep("u", "deps/u"),
                },
                .mahina = v("0.2.0-beta.1"),
            }, mp.provider(), .{
                .path_deps = &.{.{
                    .path = "deps/u",
                    .dependencies = &.{regDep("a", "acme", "a", "1.0")},
                    .mahina = v("0.2.0-rc.1"),
                }},
                .locked = &.{.{ .registry = default_origin, .id = idOf("acme", "b"), .version = v("1.0.0") }},
            });
            defer owned.deinit();
            try testing.expect(owned.result == .ok);
            const lf_entries = try owned.result.ok.toLockfileEntries(a);
            defer a.free(lf_entries);
        }
    }.run;
    try testing.checkAllAllocationFailures(gpa, runFullSuccess, .{});

    const ErrCase = enum {
        package_not_found,
        no_matching_version,
        conflicting_lines,
        conflicting_registries,
        missing_path_dep,
        invalid_path_dep,
        invalid_index_dup_ver,
        invalid_index_dup_dep,
        provider_error,
    };

    const runErrCase = struct {
        fn run(a: std.mem.Allocator, case: ErrCase) !void {
            switch (case) {
                .package_not_found => {
                    const entries = [_]MemEntry{};
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{regDep("x", "acme", "x", "1.0")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .package_not_found);
                },
                .no_matching_version => {
                    const entries = [_]MemEntry{
                        .{ .id = idOf("acme", "x"), .versions = &.{idxVer("1.0.0", &.{})} },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{regDep("x", "acme", "x", "2.0")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .no_matching_version);
                },
                .conflicting_lines => {
                    const entries = [_]MemEntry{
                        .{ .id = idOf("acme", "x"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("2.0.0", &.{}) } },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{
                        .dependencies = &.{ regDep("x1", "acme", "x", "1.0"), regDep("x2", "acme", "x", "2.0") },
                    }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .conflicting_lines);
                },
                .conflicting_registries => {
                    const entries = [_]MemEntry{
                        .{ .origin = alt_origin, .id = idOf("acme", "x"), .versions = &.{idxVer("1.0.0", &.{})} },
                        .{ .origin = default_origin, .id = idOf("acme", "x"), .versions = &.{idxVer("1.0.0", &.{})} },
                        .{ .origin = default_origin, .id = idOf("other", "y"), .versions = &.{idxVer("1.0.0", &.{idxDep("x", "acme", "x", "1.0")})} },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{
                        .dependencies = &.{ regDep("x", "acme", "x", "1.0"), regDep("y", "other", "y", "1.0") },
                        .registries = &.{.{ .namespace = "acme", .origin = alt_origin }},
                    }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .conflicting_registries);
                },
                .missing_path_dep => {
                    const entries = [_]MemEntry{};
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{pathDep("u", "deps/missing")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .missing_path_dep);
                },
                .invalid_path_dep => {
                    const entries = [_]MemEntry{};
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{pathDep("u", "/abs/bad")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .invalid_path_dep);
                },
                .invalid_index_dup_ver => {
                    const entries = [_]MemEntry{
                        .{ .id = idOf("acme", "x"), .versions = &.{ idxVer("1.0.0", &.{}), idxVer("1.0.0", &.{}) } },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{regDep("x", "acme", "x", "1.0")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .invalid_index);
                },
                .invalid_index_dup_dep => {
                    const entries = [_]MemEntry{
                        .{ .id = idOf("acme", "x"), .versions = &.{idxVer("1.0.0", &.{
                            idxDep("dup", "acme", "y", "1.0"),
                            idxDep("dup", "acme", "z", "1.0"),
                        })} },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{regDep("x", "acme", "x", "1.0")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .invalid_index);
                },
                .provider_error => {
                    const entries = [_]MemEntry{
                        .{ .id = idOf("acme", "x"), .versions = &.{}, .err = "simulated transport error" },
                    };
                    var mp = MemProvider{ .entries = &entries };
                    var owned = try select.selectOwned(a, .{ .dependencies = &.{regDep("x", "acme", "x", "1.0")} }, mp.provider(), .{});
                    defer owned.deinit();
                    try testing.expect(owned.result == .err and owned.result.err.kind == .provider_error);
                },
            }
        }
    }.run;

    const cases = [_]ErrCase{
        .package_not_found,
        .no_matching_version,
        .conflicting_lines,
        .conflicting_registries,
        .missing_path_dep,
        .invalid_path_dep,
        .invalid_index_dup_ver,
        .invalid_index_dup_dep,
        .provider_error,
    };
    for (cases) |case| {
        try testing.checkAllAllocationFailures(gpa, runErrCase, .{case});
    }
}
