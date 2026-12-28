//! `require` resolution for the language server (doc 74 §7.4, doc 92 §5.6).
//!
//! All resolution rules — built-in module list, rule order (§5.2), candidate
//! paths, path normalisation, and ambiguity detection — live in `pkg_resolve.zig`,
//! shared verbatim with the runtime (`stdlib/package.zig`). This module adds
//! only AST/token `require` site extraction and per-document diagnostic
//! collection over that shared resolver.
//!
//! Only a plain string-literal argument to an unshadowed `require` names a
//! module. Anything else is a dynamic site, which is reported as such, never as
//! an error.

const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const token = @import("../token.zig");
const pkg_map = @import("../pkg_map.zig");
const pkg_resolve = @import("../pkg_resolve.zig");
const analysis_mod = @import("analysis.zig");
const library = @import("library.zig");

const Analysis = analysis_mod.Analysis;
pub const Span = ast.Span;

/// Re-exported from `pkg_resolve`: the runtime's own built-in module list
/// (including `json`; doc 92 §5.6).
pub const builtin_modules = pkg_resolve.builtin_modules;
pub const Probe = pkg_resolve.Probe;
pub const Resolution = pkg_resolve.Resolution;
pub const Request = pkg_resolve.Request;
pub const LockStatus = pkg_resolve.LockStatus;

/// Shared resolution context for a single document.
pub const Context = struct {
    map: pkg_map.PackageMap = .{},
    owner_roots: []const ?[]const u8 = &.{},
    lock_status: LockStatus = .ok,
    declared_deps: []const []const u8 = &.{},
    owner: pkg_map.OwnerId = pkg_map.project_owner,
    cwd: []const u8,
    package_path: []const []const u8,
    probe: Probe,
};

/// Resolve `name` in `ctx` through the shared runtime/LSP resolver (`pkg_resolve.resolve`).
pub fn resolve(a: std.mem.Allocator, ctx: Context, name: []const u8) std.mem.Allocator.Error!Resolution {
    return pkg_resolve.resolve(a, .{
        .map = ctx.map,
        .owner_roots = ctx.owner_roots,
        .lock_status = ctx.lock_status,
        .declared_deps = ctx.declared_deps,
        .owner = ctx.owner,
        .name = name,
        .cwd = ctx.cwd,
        .package_path = ctx.package_path,
        .probe = ctx.probe,
    });
}

/// One `require` in a file. `name` is null for a dynamic site: a non-literal
/// argument, or a literal with escapes. `span` is the string literal, or the
/// `require` name itself when the argument is dynamic.
pub const Site = struct {
    span: Span,
    name: ?[]const u8,
};

/// Every `require` call in the analysed source, in source order. A `require`
/// that is a local or a parameter, or is a field (`t.require`, `t:require`), is
/// not the global and is skipped.
pub fn sites(a: std.mem.Allocator, an: *const Analysis) std.mem.Allocator.Error![]const Site {
    var diags = diag.Diagnostics.init(a);
    defer diags.deinit();
    const toks = try lexer.tokenize(a, an.source, &diags);

    var out: std.ArrayList(Site) = .empty;
    for (toks, 0..) |t, i| {
        if (t.tag != .identifier) continue;
        const word = an.source[t.start..t.end];
        if (!std.mem.eql(u8, word, "require")) continue;
        if (i > 0 and (toks[i - 1].tag == .dot or toks[i - 1].tag == .colon)) continue;
        if (!isGlobal(an, word, t.start)) continue;

        // `require "a"` or `require("a")`.
        const arg_i = if (i + 1 < toks.len and toks[i + 1].tag == .lparen) i + 2 else i + 1;
        if (arg_i >= toks.len) continue;
        const arg = toks[arg_i];
        if (arg.tag == .string_literal and literalFollowedByClose(toks, i, arg_i)) {
            try out.append(a, .{ .span = .{ .start = arg.start, .end = arg.end }, .name = plainName(an.source[arg.start..arg.end]) });
        } else if (i + 1 < toks.len and toks[i + 1].tag == .lparen) {
            try out.append(a, .{ .span = .{ .start = t.start, .end = t.end }, .name = null });
        }
    }
    return out.toOwnedSlice(a);
}

/// Whether the name at `start` is the global. The resolver answers in
/// O(log n); text it could not read has no occurrence there, and then the
/// bindings in scope decide.
pub fn isGlobal(an: *const Analysis, name: []const u8, start: u32) bool {
    if (an.res.bindingAt(start)) |id| return an.res.binding(id).kind == .global;
    return !library.isLocal(an, name, start);
}

/// The site whose literal (or dynamic `require`) the cursor is in or touches.
pub fn siteAt(all: []const Site, offset: u32) ?Site {
    for (all) |s| {
        if (s.span.start <= offset and offset <= s.span.end) return s;
    }
    return null;
}

/// A literal `require` site that produced a diagnostic (missing, ambiguous,
/// invalid path, uninstalled dependency, or missing/stale lockfile).
pub const Problem = struct {
    span: Span,
    name: []const u8,
    resolution: Resolution,
};

/// Every literal `require` in the source that does not resolve cleanly.
/// Each distinct module name is resolved once per analysis.
pub fn problems(
    a: std.mem.Allocator,
    an: *const Analysis,
    ctx: Context,
) std.mem.Allocator.Error![]const Problem {
    var out: std.ArrayList(Problem) = .empty;
    var seen: std.StringHashMapUnmanaged(Resolution) = .empty;
    for (try sites(a, an)) |s| {
        const name = s.name orelse continue;
        const got = try seen.getOrPut(a, name);
        if (!got.found_existing) got.value_ptr.* = try resolve(a, ctx, name);
        switch (got.value_ptr.*) {
            .builtin, .file => {},
            .missing, .ambiguous, .invalid_path, .uninstalled_dep, .lockfile_problem => {
                try out.append(a, .{ .span = s.span, .name = name, .resolution = got.value_ptr.* });
            },
        }
    }
    return out.toOwnedSlice(a);
}

/// The argument is followed by `)` when the call was parenthesised, and by
/// nothing when it was `require "a"`. A `require("a" .. b)` is not a literal.
fn literalFollowedByClose(toks: []const token.Token, require_i: usize, arg_i: usize) bool {
    if (arg_i == require_i + 1) return true;
    const after = arg_i + 1;
    return after < toks.len and toks[after].tag == .rparen;
}

/// The module name inside a plain `"..."` or `'...'` literal. Escapes and long
/// brackets are not decoded, so they are dynamic (null).
pub fn plainName(lexeme: []const u8) ?[]const u8 {
    if (lexeme.len < 2) return null;
    const q = lexeme[0];
    if ((q != '"' and q != '\'') or lexeme[lexeme.len - 1] != q) return null;
    const inner = lexeme[1 .. lexeme.len - 1];
    if (std.mem.findScalar(u8, inner, '\\') != null) return null;
    return inner;
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

/// A probe over a fixed set of paths.
const FakeFs = struct {
    files: []const []const u8,

    fn probe(self: *FakeFs) Probe {
        return .{ .context = self, .exists = exists };
    }

    fn exists(context: *anyopaque, path: []const u8) bool {
        const self: *FakeFs = @ptrCast(@alignCast(context));
        for (self.files) |f| {
            if (std.mem.eql(u8, f, path)) return true;
        }
        return false;
    }
};

const default_templates = [_][]const u8{ "./?.mah", "./?/init.mah" };

test "modules: a dotted name maps to a path, and ambiguity fails instead of silently picking first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Only init.mah exists -> resolves cleanly.
    var fs1: FakeFs = .{ .files = &.{"src/a/b/init.mah"} };
    const r = try resolve(a, .{ .cwd = "src", .package_path = &default_templates, .probe = fs1.probe() }, "a.b");
    try testing.expectEqualStrings("src/a/b/init.mah", r.file.path);

    // Both a/b.mah and a/b/init.mah exist -> ambiguous (Bart's 2026-12-28 rule).
    var fs2: FakeFs = .{ .files = &.{ "src/a/b.mah", "src/a/b/init.mah" } };
    const amb = try resolve(a, .{ .cwd = "src", .package_path = &default_templates, .probe = fs2.probe() }, "a.b");
    try testing.expectEqual(@as(usize, 2), amb.ambiguous.matches.len);
    try testing.expectEqualStrings("src/a/b.mah", amb.ambiguous.matches[0]);
    try testing.expectEqualStrings("src/a/b/init.mah", amb.ambiguous.matches[1]);

    // An absolute cwd, and `..` in a template, resolve.
    var fs3: FakeFs = .{ .files = &.{"/p/lib/x.mah"} };
    const up = try resolve(a, .{ .cwd = "/p/src", .package_path = &.{"../lib/?.mah"}, .probe = fs3.probe() }, "x");
    try testing.expectEqualStrings("/p/lib/x.mah", up.file.path);
}

test "modules: built-ins (including json) short-circuit, and a miss lists every candidate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fs: FakeFs = .{ .files = &.{ "./string.mah", "./json.mah" } };
    try testing.expectEqual(Resolution.builtin, try resolve(a, .{ .cwd = ".", .package_path = &default_templates, .probe = fs.probe() }, "string"));
    try testing.expectEqual(Resolution.builtin, try resolve(a, .{ .cwd = ".", .package_path = &default_templates, .probe = fs.probe() }, "json"));

    const miss = try resolve(a, .{ .cwd = ".", .package_path = &default_templates, .probe = fs.probe() }, "nope.x");
    try testing.expectEqual(@as(usize, 2), miss.missing.tried.len);
    try testing.expectEqualStrings("./nope/x.mah", miss.missing.tried[0]);
}

fn sitesOf(arena: std.mem.Allocator, src: [:0]const u8) ![]const Site {
    var an = try analysis_mod.analyse(testing.allocator, src, &.{}, .{});
    defer an.deinit();
    const s = try sites(arena, &an);
    // The names borrow from `an.source`; copy them out before it is freed.
    const out = try arena.alloc(Site, s.len);
    for (s, out) |it, *slot| {
        slot.* = it;
        if (it.name) |n| slot.name = try arena.dupe(u8, n);
    }
    return out;
}

test "modules: a literal require names its module, with or without parentheses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try sitesOf(arena.allocator(),
        \\local a = require("a.b")
        \\local c = require 'c'
    );
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqualStrings("a.b", s[0].name.?);
    try testing.expectEqualStrings("c", s[1].name.?);
}

test "modules: dynamic arguments are sites with no name, not errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try sitesOf(arena.allocator(),
        \\local x = require(path)
        \\local y = require("a" .. b)
        \\local z = require("e\"x")
    );
    try testing.expectEqual(@as(usize, 3), s.len);
    for (s) |site| try testing.expect(site.name == null);
}

test "modules: a shadowed or field require is not the global one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try sitesOf(arena.allocator(),
        \\local function f(require)
        \\  return require("inner")
        \\end
        \\local t = {}
        \\t.require("field")
        \\t:require("method")
        \\require("global")
    );
    try testing.expectEqual(@as(usize, 1), s.len);
    try testing.expectEqualStrings("global", s[0].name.?);
}

test "modules: only literal requires that fail to resolve produce problems" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var an = try analysis_mod.analyse(testing.allocator,
        \\local s = require("string")
        \\local j = require("json")
        \\local h = require("here")
        \\local g = require("gone")
        \\local d = require(name)
    , &.{}, .{});
    defer an.deinit();
    var fs: FakeFs = .{ .files = &.{"/p/here.mah"} };
    const probs = try problems(a, &an, .{ .cwd = "/p", .package_path = &default_templates, .probe = fs.probe() });
    try testing.expectEqual(@as(usize, 1), probs.len);
    try testing.expectEqualStrings("gone", probs[0].name);
    try testing.expectEqualStrings("/p/gone.mah", probs[0].resolution.missing.tried[0]);
    try testing.expectEqualStrings("\"gone\"", an.source[probs[0].span.start..probs[0].span.end]);

    const all = try sites(a, &an);
    const here: u32 = @intCast(std.mem.find(u8, an.source, "\"here\"").?);
    try testing.expectEqualStrings("here", siteAt(all, here + 2).?.name.?);
    try testing.expect(siteAt(all, 0) == null);
}
