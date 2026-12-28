//! Runtime vs LSP `require` resolution equivalence table (doc 92 §5.6).
//!
//! Runs a table of `(owner, name, files present)` cases through BOTH:
//!   1. The real runtime (`interp.Vm` executing `require(name)` from `owner`), and
//!   2. The language server's resolver (`lsp.modules.resolve` -> `pkg_resolve.resolve`).
//! Asserts that both agree on the exact outcome (built-in, resolved file + shown
//! name, ambiguous, invalid path, or missing) for every single row.

const std = @import("std");
const testing = std.testing;
const interp = @import("interp.zig");
const Value = @import("value.zig").Value;
const compiler = @import("compiler.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const pkg_map = @import("pkg_map.zig");
const pkg_resolve = @import("pkg_resolve.zig");
const lsp_modules = @import("lsp/modules.zig");
const manifest = @import("pkg/manifest.zig");
const system = @import("system.zig");
const util = @import("interp_testutil.zig");

const Vm = interp.Vm;

const Verdict = enum {
    builtin,
    file,
    ambiguous,
    invalid_path,
    missing,
};

const VirtualWorld = struct {
    /// Disk paths (POSIX) -> module content (returned by runtime & probed by LSP).
    files: []const [2][]const u8,
    owner_roots: []const ?[]const u8,

    fn find(self: *const VirtualWorld, path: []const u8) ?[]const u8 {
        for (self.files) |e| {
            if (std.mem.eql(u8, e[0], path)) return e[1];
        }
        return null;
    }

    fn probe(self: *VirtualWorld) pkg_resolve.Probe {
        return .{ .context = self, .exists = lspExists, .dir_exists = lspDirExists };
    }

    fn lspExists(ctx: *anyopaque, path: []const u8) bool {
        const self: *VirtualWorld = @ptrCast(@alignCast(ctx));
        return self.find(path) != null;
    }

    fn lspDirExists(ctx: *anyopaque, dir: []const u8) bool {
        const self: *VirtualWorld = @ptrCast(@alignCast(ctx));
        for (self.files) |e| {
            if (e[0].len > dir.len and pkg_resolve.dirContains(dir, e[0])) return true;
        }
        return false;
    }

    fn pkgReader(self: *VirtualWorld) pkg_map.PackageReader {
        return .{ .ctx = self, .read = runtimePkgRead, .exists = runtimePkgExists };
    }

    fn joinRoot(buf: []u8, root: []const u8, rel: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ root, rel }) catch null;
    }

    fn runtimePkgRead(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel: []const u8) pkg_map.ReadResult {
        const self: *VirtualWorld = @ptrCast(@alignCast(ctx));
        if (owner >= self.owner_roots.len) return .not_found;
        const root = self.owner_roots[owner] orelse return .not_found;
        var buf: [512]u8 = undefined;
        const full = joinRoot(&buf, root, rel) orelse return .not_found;
        if (self.find(full)) |content| return .{ .found = content };
        return .not_found;
    }

    fn runtimePkgExists(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel: []const u8) bool {
        const self: *VirtualWorld = @ptrCast(@alignCast(ctx));
        if (owner >= self.owner_roots.len) return false;
        const root = self.owner_roots[owner] orelse return false;
        var buf: [512]u8 = undefined;
        const full = joinRoot(&buf, root, rel) orelse return false;
        return self.find(full) != null;
    }
};

const RuntimeOutcome = struct {
    verdict: Verdict,
    shown: ?[]u8 = null,
    err_msg: ?[]u8 = null,

    fn deinit(self: *RuntimeOutcome, a: std.mem.Allocator) void {
        if (self.shown) |s| a.free(s);
        if (self.err_msg) |m| a.free(m);
    }
};

const FakeFsEntry = @typeInfo(@FieldType(util.FakeFs, "entries")).pointer.child;

fn runRuntimeCase(
    gpa: std.mem.Allocator,
    map: pkg_map.PackageMap,
    world: *VirtualWorld,
    proj_fs_entries: []const FakeFsEntry,
    caller_owner: pkg_map.OwnerId,
    name: []const u8,
) !RuntimeOutcome {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(.all);
    try vm.enableAio(null);

    var ffs = util.FakeFs{ .entries = proj_fs_entries };
    vm.system = ffs.system();
    if (map.has_project_root or map.owners.len > 0) {
        try vm.setPackageMap(map, world.pkgReader());
    }

    const src = try std.fmt.allocPrintSentinel(
        gpa,
        "local ok, r1, r2 = pcall(require, {f})\nif ok then return true, r1, r2 else return false, r1 end\n",
        .{std.json.fmt(name, .{})},
        0,
    );
    defer gpa.free(src);

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, src, &diags);
    defer tree.deinit();
    var chunk = try compiler.compileWithOptions(gpa, vm.heap, src, tree.root, &diags, .{
        .known_globals = &interp.builtin_global_names,
        .chunk_name = "caller.mah",
        .owner = caller_owner,
    });
    defer chunk.deinit();

    // Run via `callValue` so we capture all 3 return values `(ok, r1, r2)`.
    const cl = try vm.heap.newClosure(chunk.proto, 0);
    var res: [3]Value = .{ Value.nil(), Value.nil(), Value.nil() };
    const n = try vm.callValue(Value.heap(&cl.header), &.{}, res[0..3]);
    try testing.expect(n >= 2);
    if (res[0].isTruthy()) {
        // Built-ins return 1 value (already in package.loaded) with nil r2.
        if (n < 3 or res[2].isNil()) {
            return .{ .verdict = .builtin };
        }
        const shown = interp.strBytes(res[2]) orelse "";
        return .{ .verdict = .file, .shown = try gpa.dupe(u8, shown) };
    }
    const msg = interp.strBytes(res[1]) orelse "";
    const dup = try gpa.dupe(u8, msg);
    if (std.mem.indexOf(u8, msg, "ambiguous module") != null) {
        return .{ .verdict = .ambiguous, .err_msg = dup };
    }
    if (std.mem.indexOf(u8, msg, "invalid module path") != null or
        std.mem.indexOf(u8, msg, "invalid submodule path") != null or
        std.mem.indexOf(u8, msg, "path must ") != null)
    {
        return .{ .verdict = .invalid_path, .err_msg = dup };
    }
    if (std.mem.indexOf(u8, msg, "not found") != null) {
        return .{ .verdict = .missing, .err_msg = dup };
    }
    std.debug.print("unexpected runtime require error for owner={d} name='{s}': {s}\n", .{ caller_owner, name, msg });
    return error.TestUnexpectedResult;
}

test "pkg_resolve_equiv: runtime and LSP agree across (owner, name, files) table" {
    const gpa = testing.allocator;

    // Graph:
    //   owner 0: project (/proj), deps: csv -> 1, util -> 2
    //   owner 1: registry acme/csv@1.2.0 (/cache/https_gothab.io/acme/csv/1.2.0-deadbeef), deps: helper -> 3
    //   owner 2: path ../util (/util), deps: sub -> 4
    //   owner 3: registry acme/helper@0.5.0 (/cache/https_gothab.io/acme/helper/0.5.0-cafebabe)
    //   owner 4: path ../util/sub (/util/sub)
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{ .{ .key = "csv", .owner = 1 }, .{ .key = "util", .owner = 2 } } },
        .{ .kind = .registry, .key_prefix = "acme/csv", .shown_prefix = "acme/csv@1.2.0", .deps = &.{.{ .key = "helper", .owner = 3 }} },
        .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util", .deps = &.{.{ .key = "sub", .owner = 4 }} },
        .{ .kind = .registry, .key_prefix = "acme/helper", .shown_prefix = "acme/helper@0.5.0" },
        .{ .kind = .path, .key_prefix = "../util/sub", .shown_prefix = "../util/sub" },
    };
    const owner_roots = [_]?[]const u8{
        "/proj",
        "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef",
        "/util",
        "/cache/https_gothab.io/acme/helper/0.5.0-cafebabe",
        "/util/sub",
    };
    const map: pkg_map.PackageMap = .{
        .has_project_root = true,
        .deps_sorted = true,
        .owners = &owners,
    };

    const world_files = [_][2][]const u8{
        // Project files
        .{ "/proj/root_only.mah", "return 'root_only'" },
        .{ "/proj/plain.mah", "return 'plain'" },
        .{ "/proj/dirmod/init.mah", "return 'dirmod'" },
        .{ "/proj/both.mah", "return 'both_file'" },
        .{ "/proj/both/init.mah", "return 'both_dir'" },
        .{ "/proj/json.mah", "return 'shadow_json'" },
        .{ "/proj/json/init.mah", "return 'shadow_json_dir'" },
        .{ "/proj/csv/nope.mah", "return 'proj_fallthrough_trap'" },
        .{ "/proj/proj_only.mah", "return 'proj_only'" },
        // Registry package 1 (acme/csv@1.2.0)
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/init.mah", "return 'csv_init'" },
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/write.mah", "return 'csv_write'" },
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/nested/init.mah", "return 'csv_nested'" },
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/sub/leaf.mah", "return 'csv_sub_leaf'" },
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/dup.mah", "return 'csv_dup_f'" },
        .{ "/cache/https_gothab.io/acme/csv/1.2.0-deadbeef/dup/init.mah", "return 'csv_dup_d'" },
        // Path dep 2 (../util)
        .{ "/util/init.mah", "return 'util_init'" },
        .{ "/util/own.mah", "return 'util_own'" },
        // Registry package 3 (acme/helper@0.5.0)
        .{ "/cache/https_gothab.io/acme/helper/0.5.0-cafebabe/init.mah", "return 'helper_init'" },
        // Path dep 4 (../util/sub)
        .{ "/util/sub/init.mah", "return 'sub_init'" },
    };

    // FakeFs for runtime's `package.path` (project cwd = /proj, default templates "./?.mah", "./?/init.mah", "./?.lua", "./?/init.lua").
    const proj_fs_entries = [_]FakeFsEntry{
        .{ .path = "./plain.mah", .content = "return 'plain'" },
        .{ .path = "./dirmod/init.mah", .content = "return 'dirmod'" },
        .{ .path = "./both.mah", .content = "return 'both_file'" },
        .{ .path = "./both/init.mah", .content = "return 'both_dir'" },
        .{ .path = "./json.mah", .content = "return 'shadow_json'" },
        .{ .path = "./json/init.mah", .content = "return 'shadow_json_dir'" },
        .{ .path = "./proc.mah", .content = "return 'shadow_proc'" },
        .{ .path = "./aio.mah", .content = "return 'shadow_aio'" },
        .{ .path = "./debug.mah", .content = "return 'shadow_debug'" },
        .{ .path = "./csv/nope.mah", .content = "return 'proj_fallthrough_trap'" },
        .{ .path = "./proj_only.mah", .content = "return 'proj_only'" },
    };

    var world = VirtualWorld{ .files = &world_files, .owner_roots = &owner_roots };

    const Case = struct {
        owner: pkg_map.OwnerId,
        name: []const u8,
        want: Verdict,
        want_shown: ?[]const u8 = null,
    };

    const cases = [_]Case{
        // Rule 1 (project & package)
        .{ .owner = 0, .name = "root_only.mah", .want = .file, .want_shown = "root_only.mah" },
        .{ .owner = 0, .name = "both.mah", .want = .file, .want_shown = "both.mah" },
        .{ .owner = 0, .name = "both/init.mah", .want = .file, .want_shown = "both/init.mah" },
        .{ .owner = 0, .name = "no_such.mah", .want = .missing },
        .{ .owner = 0, .name = "../escape.mah", .want = .invalid_path },
        .{ .owner = 0, .name = "/abs.mah", .want = .invalid_path },
        .{ .owner = 0, .name = "bad\\slash.mah", .want = .invalid_path },
        .{ .owner = 0, .name = "bad:colon.mah", .want = .invalid_path },
        .{ .owner = 1, .name = "write.mah", .want = .file, .want_shown = "acme/csv@1.2.0/write.mah" },
        .{ .owner = 1, .name = "./write.mah", .want = .file, .want_shown = "acme/csv@1.2.0/write.mah" },
        .{ .owner = 1, .name = "dup.mah", .want = .file, .want_shown = "acme/csv@1.2.0/dup.mah" },
        .{ .owner = 1, .name = "missing.mah", .want = .missing },
        .{ .owner = 1, .name = "../escape.mah", .want = .invalid_path },

        // Rule 2: built-ins win even when ambiguous files share the name
        .{ .owner = 0, .name = "string", .want = .builtin },
        .{ .owner = 0, .name = "json", .want = .builtin },
        .{ .owner = 0, .name = "debug", .want = .builtin },
        .{ .owner = 0, .name = "proc", .want = .builtin },
        .{ .owner = 0, .name = "aio", .want = .builtin },
        .{ .owner = 1, .name = "json", .want = .builtin },
        .{ .owner = 1, .name = "proc", .want = .builtin },
        .{ .owner = 1, .name = "aio", .want = .builtin },
        .{ .owner = 1, .name = "debug", .want = .builtin },
        .{ .owner = 2, .name = "math", .want = .builtin },

        // Rule 3: dependencies (registry & path, bare & submodule & slash & ambiguity & no fall-through)
        .{ .owner = 0, .name = "csv", .want = .file, .want_shown = "acme/csv@1.2.0/init.mah" },
        .{ .owner = 0, .name = "csv.write", .want = .file, .want_shown = "acme/csv@1.2.0/write.mah" },
        .{ .owner = 0, .name = "csv.nested", .want = .file, .want_shown = "acme/csv@1.2.0/nested/init.mah" },
        .{ .owner = 0, .name = "csv.sub.leaf", .want = .file, .want_shown = "acme/csv@1.2.0/sub/leaf.mah" },
        .{ .owner = 0, .name = "csv.sub/leaf", .want = .file, .want_shown = "acme/csv@1.2.0/sub/leaf.mah" },
        .{ .owner = 0, .name = "csv.dup", .want = .ambiguous },
        .{ .owner = 0, .name = "csv.nope", .want = .missing }, // MUST NOT fall through to /proj/csv/nope.mah!
        .{ .owner = 0, .name = "csv.../bad", .want = .invalid_path },
        .{ .owner = 0, .name = "util", .want = .file, .want_shown = "../util/init.mah" },
        .{ .owner = 0, .name = "util.own", .want = .file, .want_shown = "../util/own.mah" },
        .{ .owner = 1, .name = "helper", .want = .file, .want_shown = "acme/helper@0.5.0/init.mah" },
        .{ .owner = 0, .name = "helper", .want = .missing }, // project does NOT see csv's private dep!
        .{ .owner = 2, .name = "sub", .want = .file, .want_shown = "../util/sub/init.mah" },

        // Rule 4: project package.path (hit, dir init, ambiguity, miss)
        .{ .owner = 0, .name = "plain", .want = .file, .want_shown = "./plain.mah" },
        .{ .owner = 0, .name = "dirmod", .want = .file, .want_shown = "./dirmod/init.mah" },
        .{ .owner = 0, .name = "both", .want = .ambiguous },
        .{ .owner = 0, .name = "nowhere", .want = .missing },

        // Rule 4: package own root (hit, dir init, slash, ambiguity, isolation from project files)
        .{ .owner = 1, .name = "write", .want = .file, .want_shown = "acme/csv@1.2.0/write.mah" },
        .{ .owner = 1, .name = "nested", .want = .file, .want_shown = "acme/csv@1.2.0/nested/init.mah" },
        .{ .owner = 1, .name = "sub/leaf", .want = .file, .want_shown = "acme/csv@1.2.0/sub/leaf.mah" },
        .{ .owner = 1, .name = "dup", .want = .ambiguous },
        .{ .owner = 1, .name = "proj_only", .want = .missing },
        .{ .owner = 2, .name = "own", .want = .file, .want_shown = "../util/own.mah" },
        .{ .owner = 2, .name = "csv", .want = .missing }, // ../util does NOT see project's csv dep!
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    for (cases) |tc| {
        // 1. Runtime verdict
        var rt = try runRuntimeCase(gpa, map, &world, &proj_fs_entries, tc.owner, tc.name);
        defer rt.deinit(gpa);

        // 2. LSP verdict
        const lsp_res = try lsp_modules.resolve(a, .{
            .map = map,
            .owner_roots = &owner_roots,
            .owner = tc.owner,
            .cwd = "/proj",
            .package_path = &manifest.default_package_path,
            .probe = world.probe(),
        }, tc.name);
        const lsp_verdict: Verdict = switch (lsp_res) {
            .builtin => .builtin,
            .file => .file,
            .ambiguous => .ambiguous,
            .invalid_path => .invalid_path,
            .missing => .missing,
            .uninstalled_dep, .lockfile_problem => return error.TestUnexpectedResult,
        };

        try testing.expectEqual(tc.want, rt.verdict);
        try testing.expectEqual(tc.want, lsp_verdict);
        if (tc.want_shown) |expected_shown| {
            try testing.expectEqualStrings(expected_shown, rt.shown.?);
            try testing.expectEqualStrings(expected_shown, lsp_res.file.shown);
        }
    }
}
/// Virtual POSIX HostSystem for runtime mixed abs/rel `package.path` equivalence tests.
const EquivCwdFs = struct {
    gpa: std.mem.Allocator,
    world: *const VirtualWorld,
    cwd: []const u8,
    last_buf: ?[]u8 = null,

    fn deinit(self: *EquivCwdFs) void {
        if (self.last_buf) |b| self.gpa.free(b);
        self.last_buf = null;
    }

    fn lookup(self: *EquivCwdFs, path: []const u8) ?[]const u8 {
        if (self.last_buf) |b| {
            self.gpa.free(b);
            self.last_buf = null;
        }
        const full = pkg_resolve.canonicalProjectPath(self.gpa, self.cwd, path) catch return null;
        self.last_buf = full;
        return self.world.find(full);
    }

    fn readFn(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *EquivCwdFs = @ptrCast(@alignCast(ctx));
        return self.lookup(path);
    }

    fn existsFn(ctx: *anyopaque, path: []const u8) bool {
        const self: *EquivCwdFs = @ptrCast(@alignCast(ctx));
        return self.lookup(path) != null;
    }

    fn getcwdFn(ctx: *anyopaque) system.Result([]const u8) {
        const self: *EquivCwdFs = @ptrCast(@alignCast(ctx));
        return .{ .ok = self.cwd };
    }

    const vtable: system.HostSystem.VTable = .{
        .readFile = &readFn,
        .fileExists = &existsFn,
        .getcwd = &getcwdFn,
    };

    fn hostSystem(self: *EquivCwdFs) system.HostSystem {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "pkg_resolve_equiv: runtime and LSP agree on mixed absolute and relative package.path" {
    const gpa = testing.allocator;

    const world_files = [_][2][]const u8{
        .{ "/proj/plain.mah", "return 'plain'" },
        .{ "/proj/both.mah", "return 'both_file'" },
        .{ "/proj/both/init.mah", "return 'both_dir'" },
        .{ "/other/plain.mah", "return 'other_plain'" },
    };
    const owner_roots = [_]?[]const u8{"/proj"};
    var world = VirtualWorld{ .files = &world_files, .owner_roots = &owner_roots };

    const MixedCase = struct {
        cwd: []const u8,
        templates: []const []const u8,
        name: []const u8,
        want: Verdict,
        want_shown: ?[]const u8 = null,
    };

    const cases = [_]MixedCase{
        // Same file via abs then rel -> unambiguous, first spelling wins in both runtime and LSP.
        .{ .cwd = "/proj", .templates = &.{ "/proj/?.mah", "./?.mah" }, .name = "plain", .want = .file, .want_shown = "/proj/plain.mah" },
        // Same file via rel then abs -> unambiguous, first spelling wins in both.
        .{ .cwd = "/proj", .templates = &.{ "./?.mah", "/proj/?.mah" }, .name = "plain", .want = .file, .want_shown = "./plain.mah" },
        // Same file via abs + parent-relative from subdir -> unambiguous in both.
        .{ .cwd = "/proj/sub", .templates = &.{ "/proj/?.mah", "../?.mah" }, .name = "plain", .want = .file, .want_shown = "/proj/plain.mah" },
        // Different files when cwd is /other -> ambiguous in both!
        .{ .cwd = "/other", .templates = &.{ "/proj/?.mah", "./?.mah" }, .name = "plain", .want = .ambiguous },
        // 3-way match (abs + rel duplicate + dir init) -> ambiguous in both!
        .{ .cwd = "/proj", .templates = &.{ "/proj/?.mah", "./?.mah", "./?/init.mah" }, .name = "both", .want = .ambiguous },
        // Missing across mixed templates -> missing in both.
        .{ .cwd = "/proj", .templates = &.{ "/proj/?.mah", "./?.mah" }, .name = "nope", .want = .missing },
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    for (cases) |tc| {
        // 1. Runtime verdict
        var vfs = EquivCwdFs{ .gpa = gpa, .world = &world, .cwd = tc.cwd };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = vfs.hostSystem();

        const joined_path = try std.mem.join(gpa, ";", tc.templates);
        defer gpa.free(joined_path);
        const src = try std.fmt.allocPrintSentinel(
            gpa,
            "package.path = {f}\nlocal ok, r1, r2 = pcall(require, {f})\nif ok then return true, r1, r2 else return false, r1 end\n",
            .{ std.json.fmt(joined_path, .{}), std.json.fmt(tc.name, .{}) },
            0,
        );
        defer gpa.free(src);

        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, src, &diags);
        defer tree.deinit();
        var chunk = try compiler.compileWithOptions(gpa, vm.heap, src, tree.root, &diags, .{
            .known_globals = &interp.builtin_global_names,
            .chunk_name = "caller.mah",
            .owner = pkg_map.project_owner,
        });
        defer chunk.deinit();

        const cl = try vm.heap.newClosure(chunk.proto, 0);
        var res: [3]Value = .{ Value.nil(), Value.nil(), Value.nil() };
        const n = try vm.callValue(Value.heap(&cl.header), &.{}, res[0..3]);
        try testing.expect(n >= 2);

        const rt_verdict: Verdict = if (res[0].isTruthy())
            .file
        else blk: {
            const msg = interp.strBytes(res[1]) orelse "";
            if (std.mem.indexOf(u8, msg, "ambiguous module") != null) break :blk .ambiguous;
            if (std.mem.indexOf(u8, msg, "not found") != null) break :blk .missing;
            return error.TestUnexpectedResult;
        };

        // 2. LSP verdict
        const lsp_res = try lsp_modules.resolve(a, .{
            .owner = pkg_map.project_owner,
            .cwd = tc.cwd,
            .package_path = tc.templates,
            .probe = world.probe(),
        }, tc.name);
        const lsp_verdict: Verdict = switch (lsp_res) {
            .builtin => .builtin,
            .file => .file,
            .ambiguous => .ambiguous,
            .invalid_path => .invalid_path,
            .missing => .missing,
            .uninstalled_dep, .lockfile_problem => return error.TestUnexpectedResult,
        };

        try testing.expectEqual(tc.want, rt_verdict);
        try testing.expectEqual(tc.want, lsp_verdict);
        if (tc.want_shown) |expected_shown| {
            try testing.expectEqualStrings(expected_shown, interp.strBytes(res[2]).?);
            try testing.expectEqualStrings(expected_shown, lsp_res.file.shown);
        }
    }
}
