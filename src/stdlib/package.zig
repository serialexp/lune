//! mahina stdlib — the module system: `require` + the `package` table.
//!
//! `require(name)` is the single Lua-usability unlock that lets one script pull in
//! another. mahina builds it out of pieces that already exist, inventing **no new
//! host seam and no new effect kind**:
//!
//!   * `package.path` templating — pure string substitution (`?` → the dotted
//!     module name with `.` mapped to `/`).
//!   * file content via `interp.obtainFileRead` — the existing `fs_source` host
//!     seam + the `.file_read` record/replay effect. The *content* is the only
//!     nondeterministic input (logged on record, fed back on replay); the path is
//!     ordinary program data. This is what makes `require` **base-host**: a game or
//!     embedding host that injects its own `fs_source` (a memory FS, an archive)
//!     gets `require` for free, and determinism is already covered.
//!   * `load.compileToClosure` — the same VM-owned-chunk compile path `load`/
//!     `loadfile` use, so a module compiles identically to any other runtime chunk.
//!   * `package.loaded` cache + `package.searchers` iteration via `Vm.callValue`
//!     (the F2 reentrant primitive) — so a module loads at most once and loaders
//!     may themselves `require` (reentrancy rides `native_reentry_depth`).
//!
//! Searchers are real functions in the `package.searchers` array (Bart: "if we
//! expose them, actually support the searchers"), so a host can prepend/replace
//! one. The two built-ins — `searchPreload` (consults `package.preload`) and
//! `searchPath` (walks `package.path`) — are registered as **`manual`** natives:
//! they live in `base_natives` only so the keyframe restorer can rebind them by
//! name, and `installPackageRuntime` creates the live heap `Native`s and places
//! them in the array (they have no global/module slot of their own).
//!
//! Out of scope (determinism-hostile or unneeded): C/native loading
//! (`package.loadlib`, the C-path searcher); `package.cpath` is kept as an inert
//! empty field only so module code that reads it doesn't fault.

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const table_mod = @import("../table.zig");
const load = @import("load.zig");
const stdtesting = @import("testing.zig");
const native_act = @import("../native_act.zig");
const pkg_map = @import("../pkg_map.zig");
const pkg_resolve = @import("../pkg_resolve.zig");
const ByteBuf = @import("../bytebuf.zig").ByteBuf;
const RegWindow = @import("../regwindow.zig").RegWindow;

const Value = value.Value;
const Vm = interp.Vm;
const Table = table_mod.Table;

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

/// A heap value is callable iff it is a closure or a native.
fn isCallable(v: Value) bool {
    return v.isHeap() and (v.heapType() == .function or v.heapType() == .native);
}

/// The `package` module table (always present after `installBaseLib`).
fn packageTable(vm: *Vm) interp.Error!*Table {
    return vm.getOrCreateModuleTable("package");
}

/// `package[field]` as a `Value` (nil if absent). `field` is interned (cheap; the
/// name is almost always already in the string heap).
fn packageField(vm: *Vm, field: []const u8) interp.Error!Value {
    const tbl = try packageTable(vm);
    return tbl.get(try vm.heap.internValue(field));
}

/// Re-derive `package.<field>` as a live `*Table`, validating it is a table.
/// Always reached fresh from `vm.globals` (which is permanently GC-rooted), so the
/// returned pointer is safe to use *immediately*. Callers that re-enter the VM via
/// `callValue` (i.e. `require`) MUST re-call this afterwards rather than caching the
/// pointer: a loader could reassign `package`, `package.loaded`, or
/// `package.searchers`, orphaning the old table so a GC at a nested safepoint sweeps
/// it. `field_name` names the field in the "must be a table" error.
fn requirePackageSubTable(vm: *Vm, field: []const u8, field_name: []const u8) anyerror!*Table {
    const pkg_v = vm.globals.get(try vm.heap.internValue("package"));
    if (!(pkg_v.isHeap() and pkg_v.heapType() == .table))
        return vm.raiseLocatedError("'package' must be a table", 0);
    const pkg = Table.fromHeader(pkg_v.asHeap());
    const sub = pkg.get(try vm.heap.internValue(field));
    if (!(sub.isHeap() and sub.heapType() == .table)) {
        const msg = try std.fmt.allocPrint(vm.gpa, "'{s}' must be a table", .{field_name});
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 0);
    }
    const t = Table.fromHeader(sub.asHeap());
    // Gate (doc 14): `require` stores into `package.loaded` raw, and a grid
    // takes no raw store, so a bare stdlib access deflates it first.
    if (t.array.isGrid()) try vm.heap.deflateGrid(t);
    return t;
}

// ---------------------------------------------------------------------------
// package.searchpath(name, path [, sep [, rep]])
// ---------------------------------------------------------------------------

/// Substitute the dotted module `name` into a `;`-separated `path` template list,
/// probing each candidate via the `file_read` effect. Returns the first readable
/// path as `out[0]` (count 1); on no match returns `(nil, "\n\tno file '<cand>'"…)`
/// (count 2). `sep` (default `"."`) is the substring of `name` replaced by `rep`
/// (default `"/"`, the mahina path separator) before the `?` substitution.
///
/// Reads every argument before writing `out`, then accumulates into a `gpa` buffer
/// that is interned (copied) before the first `out` write — so no `out`/arg alias.
fn searchpathCore(vm: *Vm, args: []const Value, out: []Value) anyerror!usize {
    std.debug.assert(out.len >= 1);
    const name = interp.strBytes(if (args.len >= 1) args[0] else Value.nil()) orelse
        return vm.badArg(1, "string", if (args.len >= 1) args[0] else null);
    const path = interp.strBytes(if (args.len >= 2) args[1] else Value.nil()) orelse
        return vm.badArg(2, "string", if (args.len >= 2) args[1] else null);
    const sep = if (args.len >= 3 and !args[2].isNil())
        interp.strBytes(args[2]) orelse return vm.badArg(3, "string", args[2])
    else
        ".";
    const rep = if (args.len >= 4 and !args[3].isNil())
        interp.strBytes(args[3]) orelse return vm.badArg(4, "string", args[3])
    else
        "/";

    // `name` with `sep` mapped to `rep` (e.g. `a.b` → `a/b`). An empty `sep` would
    // loop forever in `std.mem.replace`; Lua treats it as "no mapping", so reuse
    // `name` verbatim. Owned scratch, freed before return.
    const mapped = if (sep.len == 0)
        try vm.gpa.dupe(u8, name)
    else
        try replaceAlloc(vm.gpa, name, sep, rep);
    defer vm.gpa.free(mapped);

    var notfound: std.ArrayList(u8) = .empty;
    defer notfound.deinit(vm.gpa);
    var cand: std.ArrayList(u8) = .empty;
    defer cand.deinit(vm.gpa);

    var it = std.mem.splitScalar(u8, path, ';');
    while (it.next()) |templ| {
        if (templ.len == 0) continue; // a trailing/empty `;;` segment is skipped
        cand.clearRetainingCapacity();
        try substituteQuestion(&cand, vm.gpa, templ, mapped);
        const content = try interp.obtainFileRead(vm, cand.items);
        if (!content.isNil()) {
            out[0] = try vm.heap.internValue(cand.items);
            return 1;
        }
        try notfound.appendSlice(vm.gpa, "\n\tno file '");
        try notfound.appendSlice(vm.gpa, cand.items);
        try notfound.appendSlice(vm.gpa, "'");
    }

    out[0] = Value.nil();
    if (out.len < 2) return 1;
    out[1] = try vm.heap.internValue(notfound.items);
    return 2;
}

/// Append `template` to `buf`, replacing every `?` with `repl`.
fn substituteQuestion(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, template: []const u8, repl: []const u8) !void {
    for (template) |c| {
        if (c == '?') try buf.appendSlice(gpa, repl) else try buf.append(gpa, c);
    }
}

/// `std.mem.replace` into a freshly allocated, exactly-sized buffer.
fn replaceAlloc(gpa: std.mem.Allocator, input: []const u8, needle: []const u8, repl: []const u8) ![]u8 {
    const count = std.mem.count(u8, input, needle);
    const out_len = input.len - count * needle.len + count * repl.len;
    const buf = try gpa.alloc(u8, out_len);
    errdefer gpa.free(buf);
    _ = std.mem.replace(u8, input, needle, repl, buf);
    return buf;
}

fn searchpath1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var b: [2]Value = .{ Value.nil(), Value.nil() };
    _ = try searchpathCore(vmOf(ctx), args, b[0..2]);
    return b[0];
}

fn searchpathN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return searchpathCore(vmOf(ctx), args, out);
}

// ---------------------------------------------------------------------------
// Built-in searchers (manual natives placed in package.searchers)
// ---------------------------------------------------------------------------

/// `searchers[1]` — the preload searcher. If `package.preload[name]` is a callable,
/// returns `(loader, ":preload:")` (count 2); otherwise returns the not-found
/// string `"\n\tno field package.preload['<name>']"` (count 1). The `name` is read
/// before `out` is written; the not-found string is interned (copied) first.
fn searchPreloadCore(vm: *Vm, args: []const Value, out: []Value) anyerror!usize {
    std.debug.assert(out.len >= 1);
    // Searchers are only ever called by `require`, which has already type-checked
    // `name`; tolerate a missing/non-string arg by reporting "not found".
    const name = interp.strBytes(if (args.len >= 1) args[0] else Value.nil()) orelse {
        out[0] = try vm.heap.internValue("\n\tno field package.preload");
        return 1;
    };
    const preload = try packageField(vm, "preload");
    if (preload.isHeap() and preload.heapType() == .table) {
        const pt = Table.fromHeader(preload.asHeap());
        const loader = pt.get(args[0]);
        if (isCallable(loader)) {
            out[0] = loader;
            if (out.len >= 2) out[1] = try vm.heap.internValue(":preload:");
            return if (out.len >= 2) 2 else 1;
        }
    }
    const msg = try std.fmt.allocPrint(vm.gpa, "\n\tno field package.preload['{s}']", .{name});
    defer vm.gpa.free(msg);
    out[0] = try vm.heap.internValue(msg);
    return 1;
}

/// `searchers[2]` — the path searcher (doc 92 §5.2). Walks EVERY template in
/// `package.path` (deduplicating templates that normalize to the same path):
/// reads content on the first match via `file_read`, and probes remaining
/// distinct candidates via `file_exists` without reading their contents.
/// - 0 matches: returns the accumulated `"\n\tno file '<cand>'"…` string.
/// - 1 match: compiles to `(closure, path)` (a syntax error raises).
/// - 2+ distinct matches: raises an ambiguity error listing every matching file
///   and suggesting explicit Rule 1 `require("...")` forms.
fn searchPathCore(vm: *Vm, args: []const Value, out: []Value) anyerror!usize {
    std.debug.assert(out.len >= 1);
    const name = interp.strBytes(if (args.len >= 1) args[0] else Value.nil()) orelse {
        out[0] = try vm.heap.internValue("\n\tno file (bad module name)");
        return 1;
    };
    const path = interp.strBytes(try packageField(vm, "path")) orelse {
        // `package.path` missing/non-string → nothing to search.
        out[0] = try vm.heap.internValue("\n\tno file (package.path is not a string)");
        return 1;
    };

    const cands = try pkg_resolve.projectPathCandidatesFromString(vm.gpa, null, path, name);
    defer pkg_resolve.freePathCandidates(vm.gpa, cands);

    var notfound: std.ArrayList(u8) = .empty;
    defer notfound.deinit(vm.gpa);
    var matched_shown: std.ArrayList([]const u8) = .empty;
    defer matched_shown.deinit(vm.gpa);
    var matched_norms: std.ArrayList([]const u8) = .empty;
    defer matched_norms.deinit(vm.gpa);

    var first_content_slot: ?usize = null;
    defer if (first_content_slot) |slot| {
        _ = vm.unparkTemp(slot);
    };

    for (cands) |c| {
        if (matched_shown.items.len == 0) {
            const content = try interp.obtainFileRead(vm, c.shown);
            if (content.isNil()) {
                try notfound.appendSlice(vm.gpa, "\n\tno file '");
                try notfound.appendSlice(vm.gpa, c.shown);
                try notfound.appendSlice(vm.gpa, "'");
                continue;
            }
            first_content_slot = try vm.parkTemp(content);
            try matched_shown.append(vm.gpa, c.shown);
            try matched_norms.append(vm.gpa, c.norm);
        } else {
            const exists = try interp.obtainFileExists(vm, c.shown);
            if (exists) {
                try matched_shown.append(vm.gpa, c.shown);
                try matched_norms.append(vm.gpa, c.norm);
            }
        }
    }

    if (matched_shown.items.len == 0) {
        out[0] = try vm.heap.internValue(notfound.items);
        return 1;
    }

    if (matched_shown.items.len >= 2 and pkg_resolve.hasMixedAbsAndRel(matched_shown.items)) {
        if (try interp.obtainGetcwdForPathDedup(vm)) |cwd_val| {
            const cwd = interp.strBytes(cwd_val).?;
            try pkg_resolve.dedupMatchedPathsWithCwd(vm.gpa, cwd, &matched_shown, &matched_norms);
        }
    }

    if (matched_shown.items.len >= 2) {
        const msg = try pkg_resolve.formatAmbiguityError(vm.gpa, name, matched_shown.items, matched_norms.items, null, false);
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 0);
    }

    // Exactly one unique file matched.
    const slot = first_content_slot.?;
    first_content_slot = null;
    const content = vm.unparkTemp(slot);
    const winner_cand = matched_shown.items[0];

    const n = try load.compileToClosure(vm, interp.strBytes(content).?, winner_cand, pkg_map.project_owner, out);
    if (out[0].isNil()) {
        // Syntax error in a found module → raise, carrying the compiler message.
        const detail = if (n >= 2) interp.strBytes(out[1]) orelse "syntax error" else "syntax error";
        const emsg = try std.fmt.allocPrint(vm.gpa, "error loading module '{s}' from file '{s}':\n\t{s}", .{ name, winner_cand, detail });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    }
    // Success: out[0] is the closure; add the resolved path as out[1].
    if (out.len >= 2) {
        out[1] = try vm.heap.internValue(winner_cand);
        return 2;
    }
    return 1;
}

fn searchPreload1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var b: [2]Value = .{ Value.nil(), Value.nil() };
    _ = try searchPreloadCore(vmOf(ctx), args, b[0..2]);
    return b[0];
}
fn searchPreloadN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return searchPreloadCore(vmOf(ctx), args, out);
}
fn searchPath1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var b: [2]Value = .{ Value.nil(), Value.nil() };
    _ = try searchPathCore(vmOf(ctx), args, b[0..2]);
    return b[0];
}
fn searchPathN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return searchPathCore(vmOf(ctx), args, out);
}

// ---------------------------------------------------------------------------
// require(name)
// ---------------------------------------------------------------------------

fn isBuiltinEnabled(vm: *const Vm, name: []const u8) bool {
    if (std.mem.eql(u8, name, "fs")) return vm.system_groups.files;
    if (std.mem.eql(u8, name, "proc")) return vm.system_groups.proc;
    if (std.mem.eql(u8, name, "aio")) return vm.aio_enabled and (vm.system_groups.clock or vm.system_groups.files);
    return true;
}

fn findPreloadLoader(vm: *Vm, name_val: Value) interp.Error!?Value {
    const preload = try packageField(vm, "preload");
    if (preload.isHeap() and preload.heapType() == .table) {
        const pt = Table.fromHeader(preload.asHeap());
        const loader = pt.get(name_val);
        if (isCallable(loader)) return loader;
    }
    return null;
}

/// Format `"pkg:<prefix>/<rel>"` (`.registry`) or `"path:<prefix>:<rel>"` (`.path`).
fn formatPkgLoadedKey(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, owner: *const pkg_map.Owner, rel: []const u8) ![]const u8 {
    return pkg_map.formatLoadedKey(buf, gpa, owner.kind, owner.key_prefix, rel);
}

/// Format `"<shown_prefix>/<rel>"` into `buf` (cleared first).
fn formatPkgShownName(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, shown_prefix: []const u8, rel: []const u8) ![]const u8 {
    buf.clearRetainingCapacity();
    try buf.appendSlice(gpa, shown_prefix);
    try buf.append(gpa, '/');
    try buf.appendSlice(gpa, rel);
    return buf.items;
}

/// Zero-allocation fast path for a previously-resolved package module
/// (doc 92 §5.3). Looks up `(caller_owner, name)` in `vm.pkg_resolved` and
/// checks `package.loaded[key]` without allocating or interning any string.
fn lookupCachedPkg(vm: *Vm, caller_owner: pkg_map.OwnerId, name: []const u8) anyerror!?Value {
    const key_bytes = vm.pkg_resolved.get(caller_owner, name) orelse return null;
    const key_str = vm.heap.lookupInterned(key_bytes) orelse return null;
    const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
    const cached = loaded.get(Value.heap(&key_str.header));
    if (cached.isTruthy()) return cached;
    return null;
}

/// Rule 1 (§5.2): `name` ends in `.mah` or `.lua` — a file relative to `owner`'s root.
fn requireRule1(vm: *Vm, owner: pkg_map.OwnerId, name_val: Value, name: []const u8, out: []Value) anyerror!usize {
    pkg_map.validateRule1Path(name) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const emsg = try std.fmt.allocPrint(vm.gpa, "invalid module path '{s}': {s}", .{ name, pkg_resolve.rule1InvalidReason(e) });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    };

    if (owner == pkg_map.project_owner) {
        const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
        const cached = loaded.get(name_val);
        if (cached.isTruthy()) {
            out[0] = cached;
            return 1;
        }
        const content = if (vm.pkg_map.has_project_root) blk: {
            const norm_rel = try pkg_map.validateAndNormalizeRule1Path(vm.gpa, name);
            defer vm.gpa.free(norm_rel);
            break :blk try interp.obtainPackageFileRead(vm, pkg_map.project_owner, name, norm_rel);
        } else try interp.obtainFileRead(vm, name);
        if (content.isNil()) {
            const emsg = try std.fmt.allocPrint(vm.gpa, "module '{s}' not found:\n\tno file '{s}'", .{ name, name });
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        var compiled: [2]Value = .{ Value.nil(), Value.nil() };
        const n = try load.compileToClosure(vm, interp.strBytes(content).?, name, pkg_map.project_owner, compiled[0..2]);
        if (compiled[0].isNil()) {
            const detail = if (n >= 2) interp.strBytes(compiled[1]) orelse "syntax error" else "syntax error";
            const emsg = try std.fmt.allocPrint(vm.gpa, "error loading module '{s}' from file '{s}':\n\t{s}", .{ name, name, detail });
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        return runResolvedLoader(vm, owner, name_val, name, name_val, compiled[0], name_val, out);
    }

    if (try lookupCachedPkg(vm, owner, name)) |cached| {
        out[0] = cached;
        return 1;
    }

    const norm_rel = try pkg_map.validateAndNormalizeRule1Path(vm.gpa, name);
    defer vm.gpa.free(norm_rel);

    const o = vm.pkg_map.getOwner(owner) orelse return vm.raiseLocatedError("invalid package owner", 0);
    var key_buf: std.ArrayList(u8) = .empty;
    defer key_buf.deinit(vm.gpa);
    var shown_buf: std.ArrayList(u8) = .empty;
    defer shown_buf.deinit(vm.gpa);

    const key_str = try formatPkgLoadedKey(&key_buf, vm.gpa, o, norm_rel);
    const shown_str = try formatPkgShownName(&shown_buf, vm.gpa, o.shown_prefix, norm_rel);

    if (vm.heap.lookupInterned(key_str)) |ks| {
        const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
        const cached = loaded.get(Value.heap(&ks.header));
        if (cached.isTruthy()) {
            try vm.pkg_resolved.put(vm.gpa, owner, name, key_str);
            out[0] = cached;
            return 1;
        }
    }

    const content = try interp.obtainPackageFileRead(vm, owner, shown_str, norm_rel);
    if (content.isNil()) {
        const emsg = try std.fmt.allocPrint(vm.gpa, "module '{s}' not found in package '{s}':\n\tno file '{s}'", .{ name, o.shown_prefix, shown_str });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    }
    var compiled: [2]Value = .{ Value.nil(), Value.nil() };
    const n = try load.compileToClosure(vm, interp.strBytes(content).?, shown_str, owner, compiled[0..2]);
    if (compiled[0].isNil()) {
        const detail = if (n >= 2) interp.strBytes(compiled[1]) orelse "syntax error" else "syntax error";
        const emsg = try std.fmt.allocPrint(vm.gpa, "error loading module '{s}' from file '{s}':\n\t{s}", .{ name, shown_str, detail });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    }

    const closure_slot = try vm.parkTemp(compiled[0]);
    const data_val = try vm.heap.internValue(shown_str);
    const data_slot = try vm.parkTemp(data_val);
    const key_val = try vm.heap.internValue(key_str);
    const data_rooted = vm.unparkTemp(data_slot);
    const closure_rooted = vm.unparkTemp(closure_slot);
    return runResolvedLoader(vm, owner, name_val, name, key_val, closure_rooted, data_rooted, out);
}

/// Rule 3 (dependency package, `tail == null` → `init.mah`, `tail != null` →
/// `<subpath>.mah` / `<subpath>/init.mah`) and Rule 4 for a package (`owner >= 1`,
/// `tail == name`). Checks `vm.pkg_resolved` first (zero probes, zero allocs);
/// otherwise resolves unambiguously (checking both candidates when `tail != null`
/// and raising on ambiguity) before consulting `package.loaded`.
fn requireFromPackage(
    vm: *Vm,
    caller_owner: pkg_map.OwnerId,
    target_owner: pkg_map.OwnerId,
    name_val: Value,
    name: []const u8,
    tail: ?[]const u8,
    out: []Value,
) anyerror!usize {
    if (try lookupCachedPkg(vm, caller_owner, name)) |cached| {
        out[0] = cached;
        return 1;
    }

    const target = vm.pkg_map.getOwner(target_owner) orelse return vm.raiseLocatedError("invalid package owner", 0);

    var key_buf: std.ArrayList(u8) = .empty;
    defer key_buf.deinit(vm.gpa);
    var shown0_buf: std.ArrayList(u8) = .empty;
    defer shown0_buf.deinit(vm.gpa);
    var shown1_buf: std.ArrayList(u8) = .empty;
    defer shown1_buf.deinit(vm.gpa);

    if (tail == null) {
        // Single unambiguous candidate: `init.mah`.
        const key_str = try formatPkgLoadedKey(&key_buf, vm.gpa, target, "init.mah");
        if (vm.heap.lookupInterned(key_str)) |ks| {
            const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
            const cached = loaded.get(Value.heap(&ks.header));
            if (cached.isTruthy()) {
                try vm.pkg_resolved.put(vm.gpa, caller_owner, name, key_str);
                out[0] = cached;
                return 1;
            }
        }
        const shown_str = try formatPkgShownName(&shown0_buf, vm.gpa, target.shown_prefix, "init.mah");
        const content = try interp.obtainPackageFileRead(vm, target_owner, shown_str, "init.mah");
        if (content.isNil()) {
            const emsg = try std.fmt.allocPrint(vm.gpa, "module '{s}' not found in package '{s}':\n\tno file '{s}'", .{ name, target.shown_prefix, shown_str });
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        var compiled: [2]Value = .{ Value.nil(), Value.nil() };
        const n = try load.compileToClosure(vm, interp.strBytes(content).?, shown_str, target_owner, compiled[0..2]);
        if (compiled[0].isNil()) {
            const detail = if (n >= 2) interp.strBytes(compiled[1]) orelse "syntax error" else "syntax error";
            const emsg = try std.fmt.allocPrint(vm.gpa, "error loading module '{s}' from file '{s}':\n\t{s}", .{ name, shown_str, detail });
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        const closure_slot = try vm.parkTemp(compiled[0]);
        const data_val = try vm.heap.internValue(shown_str);
        const data_slot = try vm.parkTemp(data_val);
        const key_val = try vm.heap.internValue(key_str);
        const data_rooted = vm.unparkTemp(data_slot);
        const closure_rooted = vm.unparkTemp(closure_slot);
        return runResolvedLoader(vm, caller_owner, name_val, name, key_val, closure_rooted, data_rooted, out);
    }

    var pkg_cands = pkg_resolve.packageCandidates(vm.gpa, tail) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const emsg = try std.fmt.allocPrint(vm.gpa, "module '{s}' not found in package '{s}': {s}", .{ name, target.shown_prefix, pkg_resolve.packagePathInvalidReason(e) });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    };
    defer pkg_cands.deinit(vm.gpa);
    const rel0 = pkg_cands.rels[0];
    const rel1 = pkg_cands.rels[1];

    const shown0 = try formatPkgShownName(&shown0_buf, vm.gpa, target.shown_prefix, rel0);
    const shown1 = try formatPkgShownName(&shown1_buf, vm.gpa, target.shown_prefix, rel1);

    var winner_rel: []const u8 = undefined;
    var winner_shown: []const u8 = undefined;
    var winner_content: Value = Value.nil();

    const content0 = try interp.obtainPackageFileRead(vm, target_owner, shown0, rel0);
    if (!content0.isNil()) {
        var c0_slot: ?usize = try vm.parkTemp(content0);
        defer if (c0_slot) |s| {
            _ = vm.unparkTemp(s);
        };
        const exists1 = try interp.obtainPackageFileExists(vm, target_owner, shown1, rel1);
        if (exists1) {
            const emsg = try pkg_resolve.formatAmbiguityError(
                vm.gpa,
                name,
                &.{ shown0, shown1 },
                &.{ rel0, rel1 },
                target.shown_prefix,
                caller_owner == target_owner,
            );
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        const s = c0_slot.?;
        c0_slot = null;
        winner_content = vm.unparkTemp(s);
        winner_rel = rel0;
        winner_shown = shown0;
    } else {
        const content1 = try interp.obtainPackageFileRead(vm, target_owner, shown1, rel1);
        if (content1.isNil()) {
            const emsg = try std.fmt.allocPrint(
                vm.gpa,
                "module '{s}' not found in package '{s}':\n\tno file '{s}'\n\tno file '{s}'",
                .{ name, target.shown_prefix, shown0, shown1 },
            );
            defer vm.gpa.free(emsg);
            return vm.raiseLocatedError(emsg, 0);
        }
        winner_content = content1;
        winner_rel = rel1;
        winner_shown = shown1;
    }

    // Unambiguously resolved to `winner_rel`. Consult `package.loaded` now (§5.3).
    const key_str = try formatPkgLoadedKey(&key_buf, vm.gpa, target, winner_rel);
    if (vm.heap.lookupInterned(key_str)) |ks| {
        const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
        const cached = loaded.get(Value.heap(&ks.header));
        if (cached.isTruthy()) {
            try vm.pkg_resolved.put(vm.gpa, caller_owner, name, key_str);
            out[0] = cached;
            return 1;
        }
    }

    var compiled: [2]Value = .{ Value.nil(), Value.nil() };
    const n = try load.compileToClosure(vm, interp.strBytes(winner_content).?, winner_shown, target_owner, compiled[0..2]);
    if (compiled[0].isNil()) {
        const detail = if (n >= 2) interp.strBytes(compiled[1]) orelse "syntax error" else "syntax error";
        const emsg = try std.fmt.allocPrint(vm.gpa, "error loading module '{s}' from file '{s}':\n\t{s}", .{ name, winner_shown, detail });
        defer vm.gpa.free(emsg);
        return vm.raiseLocatedError(emsg, 0);
    }
    const closure_slot = try vm.parkTemp(compiled[0]);
    const data_val = try vm.heap.internValue(winner_shown);
    const data_slot = try vm.parkTemp(data_val);
    const key_val = try vm.heap.internValue(key_str);
    const data_rooted = vm.unparkTemp(data_slot);
    const closure_rooted = vm.unparkTemp(closure_slot);
    return runResolvedLoader(vm, caller_owner, name_val, name, key_val, closure_rooted, data_rooted, out);
}

fn runResolvedLoader(
    vm: *Vm,
    caller_owner: pkg_map.OwnerId,
    name_val: Value,
    name: []const u8,
    loaded_key: Value,
    loader: Value,
    data: Value,
    out: []Value,
) anyerror!usize {
    var notfound: std.ArrayList(u8) = .empty;
    defer notfound.deinit(vm.gpa);
    var st: ReqState = .{
        .phase = .load,
        .i = 1,
        .loader = loader,
        .data = data,
        .loaded_key = loaded_key,
        .caller_owner = caller_owner,
    };
    return runSearchOrLoad(vm, name_val, name, &st, &notfound, out);
}

fn runSearchOrLoad(
    vm: *Vm,
    name_val: Value,
    name: []const u8,
    st: *ReqState,
    notfound: *std.ArrayList(u8),
    out: []Value,
) anyerror!usize {
    const outcome = try requireLoop(vm, name_val, name, st, notfound, null, true);
    switch (outcome) {
        .done => |d| {
            out[0] = d[0];
            if (out.len < 2) return 1;
            out[1] = d[1];
            return 2;
        },
        .call => {
            // A Lua function to call: from here on the calls are an activation's.
            vm.act_seed = switch (st.phase) {
                .search => blk: {
                    const key_slot = try vm.parkTemp(st.loaded_key);
                    const bb = try vm.heap.newByteBuf(notfound.*);
                    notfound.* = .empty; // the buffer owns it now
                    const key_rooted = vm.unparkTemp(key_slot);
                    break :blk .{ .kind = .require, .words = st.toWords(), .values = .{ Value.heap(&bb.header), Value.nil(), key_rooted } };
                },
                .load => .{ .kind = .require, .words = st.toWords(), .values = .{ st.loader, st.data, st.loaded_key } },
            };
            return error.ActivateNative;
        },
    }
}

/// `require(name)` — Lua-shaped. Returns `package.loaded[name]` if already loaded;
/// otherwise iterates `package.searchers` in order. The first searcher returning a
/// callable loader wins: the loader is called as `loader(name, data)` and its
/// result (or `true` if it returned nothing) is cached in `package.loaded[name]`
/// and returned, followed by the loader data (Lua 5.4's second result: the file
/// path, or `":preload:"`). A cache hit returns the one value. A falsy
/// `package.loaded[name]` counts as not loaded, as `lua_toboolean` does. Searchers returning a string contribute to the not-found message;
/// no loader → a raised `module '<name>' not found:…` error.
///
/// The searchers and the loader are called from `requireLoop`. The built-in
/// searchers are natives, so a `require` that needs nothing else runs inline
/// here; at the first searcher or loader that is a Lua function (a module's
/// chunk always is) it becomes an activation (doc 68 §7.3): it hands its
/// state to `error.ActivateNative`'s handler, and the calls are ordinary
/// frames a coroutine can yield in. A `require` cycle bottoms out in the
/// frame limit (see TODO).
fn requireCore(vm: *Vm, args: []const Value, out: []Value) anyerror!usize {
    std.debug.assert(out.len >= 1);
    // `name_val` is an argument → it lives in the caller's register window, which
    // stays GC-rooted for the whole native call (every nested `callValue` raises
    // `stack_top` above it). So the `Value` (and the string bytes it points at) are
    // stable across the reentrant calls below. The `package.*` *tables*, by contrast,
    // are reached through mutable fields and must be re-derived after each call —
    // never cached — via `requirePackageSubTable` (see its doc comment).
    const name_val = if (args.len >= 1) args[0] else Value.nil();
    const name = interp.strBytes(name_val) orelse return vm.badArg(1, "string", if (args.len >= 1) name_val else null);
    const owner = vm.callerOwner();

    // Validate `package.loaded` up front so `'package.loaded' must be a table`
    // is reported consistently across all rules.
    _ = try requirePackageSubTable(vm, "loaded", "package.loaded");

    // Shared §5.2 rule classification (`pkg_resolve.classify`), identical to the LSP.
    switch (pkg_resolve.classify(vm.pkg_map, owner, name)) {
        .rule1 => return requireRule1(vm, owner, name_val, name, out),
        .builtin => {
            const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
            const cached = loaded.get(name_val);
            if (cached.isTruthy()) {
                out[0] = cached;
                return 1;
            }
            if (try findPreloadLoader(vm, name_val)) |preload_loader| {
                const loader_slot = try vm.parkTemp(preload_loader);
                const data_val = try vm.heap.internValue(":preload:");
                const loader_rooted = vm.unparkTemp(loader_slot);
                return runResolvedLoader(vm, owner, name_val, name, name_val, loader_rooted, data_val, out);
            }
            if (std.mem.eql(u8, name, "testing")) {
                const mod = try stdtesting.loadTestingModule(vm);
                const loaded_after = try requirePackageSubTable(vm, "loaded", "package.loaded");
                const stored = if (mod.isNil()) Value.boolean(true) else mod;
                try loaded_after.set(vm.gpa, name_val, stored);
                out[0] = stored;
                return 1;
            }
            // Built-ins always go first (doc 92 §5.2): a local file or
            // dependency of the same name can never shadow a built-in, whether
            // its system group is disabled or the script cleared it from
            // `package.loaded`. Decide from installed groups, never globals.
            var msg_buf: [256]u8 = undefined;
            const msg = if (isBuiltinEnabled(vm, name))
                std.fmt.bufPrint(
                    &msg_buf,
                    "module '{s}' not found:\n\tbuilt-in module '{s}' was cleared from package.loaded (supply a replacement via package.preload['{s}'])",
                    .{ name, name, name },
                ) catch "module not found:\n\tbuilt-in module was cleared from package.loaded"
            else
                std.fmt.bufPrint(
                    &msg_buf,
                    "module '{s}' not found:\n\tbuilt-in module '{s}' is not enabled",
                    .{ name, name },
                ) catch "module not found:\n\tbuilt-in module is not enabled";
            return vm.raiseLocatedError(msg, 0);
        },
        .dependency => |dep| {
            // Rule 2 (`package.preload`) wins over Rule 3 (dependencies).
            if (try findPreloadLoader(vm, name_val)) |preload_loader| {
                const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
                const cached = loaded.get(name_val);
                if (cached.isTruthy()) {
                    out[0] = cached;
                    return 1;
                }
                const loader_slot = try vm.parkTemp(preload_loader);
                const data_val = try vm.heap.internValue(":preload:");
                const loader_rooted = vm.unparkTemp(loader_slot);
                return runResolvedLoader(vm, owner, name_val, name, name_val, loader_rooted, data_val, out);
            }
            return requireFromPackage(vm, owner, dep.target_owner, name_val, name, dep.tail, out);
        },
        .project_search => {
            // Rule 4 (project): `package.loaded` then `package.searchers` (which
            // runs `package.preload` first, matching stock Lua when no dep matched).
            const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
            const cached = loaded.get(name_val);
            if (cached.isTruthy()) {
                out[0] = cached;
                return 1;
            }
            var notfound: std.ArrayList(u8) = .empty;
            defer notfound.deinit(vm.gpa);
            var st: ReqState = .{ .loaded_key = name_val, .caller_owner = owner };
            return runSearchOrLoad(vm, name_val, name, &st, &notfound, out);
        },
        .package_own => {
            // Rule 2 (`package.preload`) for a package (which has no `package.searchers`),
            // then Rule 4 (own root only).
            if (try findPreloadLoader(vm, name_val)) |preload_loader| {
                const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
                const cached = loaded.get(name_val);
                if (cached.isTruthy()) {
                    out[0] = cached;
                    return 1;
                }
                const loader_slot = try vm.parkTemp(preload_loader);
                const data_val = try vm.heap.internValue(":preload:");
                const loader_rooted = vm.unparkTemp(loader_slot);
                return runResolvedLoader(vm, owner, name_val, name, name_val, loader_rooted, data_val, out);
            }
            return requireFromPackage(vm, owner, owner, name_val, name, name, out);
        },
    }
}

/// Where a `require` is: looking for a loader (`i` the searcher to call, or
/// whose answer comes next), or running the one it found.
pub const ReqPhase = enum(i64) { search, load };

/// A `require`'s state between its calls. Integers in an activation's
/// registers, plus `loader`/`data` (when `.load`) and `loaded_key` (always).
const ReqState = struct {
    phase: ReqPhase = .search,
    i: i64 = 1,
    loader: Value = Value.nil(),
    data: Value = Value.nil(),
    loaded_key: Value = Value.nil(),
    caller_owner: pkg_map.OwnerId = pkg_map.project_owner,

    fn toWords(self: ReqState) [native_act.max_words]i64 {
        var w: [native_act.max_words]i64 = @splat(0);
        w[0] = @intFromEnum(self.phase);
        w[1] = self.i;
        w[2] = @intCast(self.caller_owner);
        return w;
    }
};

/// A call `requireLoop` needs made: a searcher's, or the loader's.
const ReqCall = struct {
    f: Value,
    nargs: u8,
    args: [2]Value,
};

const ReqOutcome = union(enum) {
    /// A call to make; its answer comes back to `requireLoop` as `answer`.
    call: ReqCall,
    /// `require`'s two results: the module and the loader's data.
    done: [2]Value,
};

fn isNative(v: Value) bool {
    return v.isHeap() and v.heapType() == .native;
}

/// `require`'s search and load, from the state `st` (a fresh one, or where a
/// call was made), until it needs a call it can't make itself. `answer` is
/// what the last call returned (the searcher's first two results, or the
/// loader's first), null before the first call. With `inline_natives` a
/// native callee is called right here (`Vm.callValue`); without, every call
/// is returned for the caller to make. `notfound` collects the searchers'
/// diagnostics.
fn requireLoop(vm: *Vm, name_val: Value, name: []const u8, st: *ReqState, notfound: *std.ArrayList(u8), answer_in: ?[2]Value, comptime inline_natives: bool) anyerror!ReqOutcome {
    var answer = answer_in;
    while (true) switch (st.phase) {
        .search => {
            if (answer) |a| {
                answer = null;
                if (isCallable(a[0])) {
                    st.loader = a[0];
                    st.data = a[1];
                    st.phase = .load;
                    continue;
                } else if (interp.strBytes(a[0])) |msg| {
                    try notfound.appendSlice(vm.gpa, msg);
                }
                // nil / false / any non-string, non-callable → skip this searcher.
                st.i += 1;
            }
            // Re-derive `searchers` each time: the previous searcher ran code
            // that could have reassigned `package.searchers` (orphaning a
            // cached pointer for GC).
            const searchers = try requirePackageSubTable(vm, "searchers", "package.searchers");
            const s = searchers.getInt(st.i);
            if (s.isNil()) { // end of the searcher array
                const emsg = try std.fmt.allocPrint(vm.gpa, "module '{s}' not found:{s}", .{ name, notfound.items });
                defer vm.gpa.free(emsg);
                return vm.raiseLocatedError(emsg, 0);
            }
            if (inline_natives and isNative(s)) {
                var res: [2]Value = .{ Value.nil(), Value.nil() };
                const key_slot = try vm.parkTemp(st.loaded_key);
                const got = try vm.callValue(s, &.{name_val}, res[0..2]);
                st.loaded_key = vm.unparkTemp(key_slot);
                answer = .{ res[0], if (got >= 2) res[1] else Value.nil() };
                continue;
            }
            return .{ .call = .{ .f = s, .nargs = 1, .args = .{ name_val, Value.nil() } } };
        },
        .load => {
            if (answer) |a| return .{ .done = try requireFinish(vm, st.caller_owner, name, st.loaded_key, a[0], st.data) };
            if (inline_natives and isNative(st.loader)) {
                // `loader_data` and `loaded_key` wait in the Zig frame while the
                // loader runs: park both so GC keeps them rooted.
                var lr: [1]Value = .{Value.nil()};
                const data_slot = try vm.parkTemp(st.data);
                const key_slot = try vm.parkTemp(st.loaded_key);
                _ = try vm.callValue(st.loader, &.{ st.loaded_key, st.data }, lr[0..1]);
                st.loaded_key = vm.unparkTemp(key_slot);
                st.data = vm.unparkTemp(data_slot);
                answer = .{ lr[0], Value.nil() };
                continue;
            }
            return .{ .call = .{ .f = st.loader, .nargs = 2, .args = .{ st.loaded_key, st.data } } };
        },
    };
}

/// The end of a `require`: cache `result` at `loaded_key` per Lua's rule, and
/// answer with the module and the loader's `data`. A non-nil loader result is
/// the module; otherwise, if the loader left `loaded[loaded_key]` unset, the
/// entry defaults to `true`. `loaded` is re-derived after the loader call (it
/// may have replaced `package.loaded`); a loader that assigned
/// `package.loaded[loaded_key]` itself is honoured by the re-fetch below. A
/// frozen `package.loaded` (doc 76 §5) refuses the store as any table.
fn requireFinish(vm: *Vm, caller_owner: pkg_map.OwnerId, name: []const u8, loaded_key: Value, result: Value, data: Value) anyerror![2]Value {
    const loaded = try requirePackageSubTable(vm, "loaded", "package.loaded");
    if (!result.isNil()) {
        if (loaded.isReadonly()) return vm.readonlyError();
        try loaded.set(vm.gpa, loaded_key, result);
    }
    var cur = loaded.get(loaded_key);
    if (cur.isNil()) {
        if (loaded.isReadonly()) return vm.readonlyError();
        try loaded.set(vm.gpa, loaded_key, Value.boolean(true));
        cur = Value.boolean(true);
    }
    if (cur.isTruthy()) {
        if (interp.strBytes(loaded_key)) |kb| {
            if (pkg_map.isPkgLoadedKeyPrefix(kb)) {
                try vm.pkg_resolved.put(vm.gpa, caller_owner, name, kb);
            }
        }
    }
    return .{ cur, data };
}

/// One step of `require`'s activation (doc 68 §7.3, doc 92 §5.5): `R0` is the
/// module name, `R1` the phase (nil before the first step, which takes the
/// native's seed), `R2` the searcher index, `R3` the not-found buffer while
/// searching or the loader once found, `R4` the loader's data, and `R5` the
/// resolved `package.loaded` key. Runs to the next searcher or the loader, laid
/// out in the call area as the callee and its arguments, or to the end, leaving
/// the two results there.
pub fn requireStep(vm: *Vm, regs: RegWindow) interp.Error!native_act.Next {
    const at = native_act.wordReg(.require);
    const c = native_act.callReg(.require);
    const name_val = regs.get(0);
    const name = interp.strBytes(name_val).?;
    var st: ReqState = .{};
    var answer: ?[2]Value = null;
    if (regs.get(at).isNil()) {
        const seed = vm.takeActSeed();
        std.debug.assert(seed.kind == .require);
        st.phase = @enumFromInt(seed.words[0]);
        st.i = seed.words[1];
        st.caller_owner = @intCast(seed.words[2]);
        regs.set(at + 2, seed.values[0]);
        regs.set(at + 3, seed.values[1]);
        regs.set(at + 4, seed.values[2]);
        regs.setInt(at + 5, seed.words[2]);
    } else {
        st.phase = @enumFromInt(regs.get(at).asInt());
        st.i = regs.get(at + 1).asInt();
        st.caller_owner = @intCast(regs.get(at + 5).asInt());
        answer = .{ regs.get(c), regs.get(c + 1) };
        // The loader's answer is its first result alone.
        if (st.phase == .load) answer.?[1] = Value.nil();
    }
    st.loaded_key = regs.get(at + 4);
    var no_list: std.ArrayList(u8) = .empty;
    var bb: ?*ByteBuf = null;
    if (st.phase == .search) bb = ByteBuf.fromHeader(regs.get(at + 2).asHeap());
    if (st.phase == .load) {
        st.loader = regs.get(at + 2);
        st.data = regs.get(at + 3);
    }
    const nf: *std.ArrayList(u8) = if (bb) |b| &b.list else &no_list;
    const outcome = requireLoop(vm, name_val, name, &st, nf, answer, false) catch |e| return interp.narrowError(e);
    if (bb) |b| vm.heap.chargeByteBuf(b);
    switch (outcome) {
        .call => |call| {
            regs.setInt(at, @intFromEnum(st.phase));
            regs.setInt(at + 1, st.i);
            if (st.phase == .load) {
                regs.set(at + 2, st.loader);
                regs.set(at + 3, st.data);
            }
            regs.set(at + 4, st.loaded_key);
            regs.setInt(at + 5, @intCast(st.caller_owner));
            regs.set(c, call.f);
            for (call.args[0..call.nargs], c + 1..) |v, r| regs.set(r, v);
            vm.setActArgsEnd(c + 1 + call.nargs);
            return .call;
        },
        .done => |d| {
            regs.set(c, d[0]);
            regs.set(c + 1, d[1]);
            vm.setActArgsEnd(c + 2);
            return .done;
        },
    }
}

/// `require` called from Zig (`Vm.callValue`), where no activation can be
/// pushed: it finishes from the state the native left, making its calls
/// through `callValue` (`Vm.activationSync`).
pub fn requireSync(vm: *Vm, seed: native_act.Seed, args: []const Value, results_out: []Value) interp.Error!usize {
    std.debug.assert(seed.kind == .require);
    const name_val = args[0];
    const name = interp.strBytes(name_val).?;
    var st: ReqState = .{
        .phase = @enumFromInt(seed.words[0]),
        .i = seed.words[1],
        .loaded_key = seed.values[2],
        .caller_owner = @intCast(seed.words[2]),
    };
    // The buffer was only the seed's carrier: take its bytes into a Zig
    // list, which nothing can sweep while the calls run.
    var notfound: std.ArrayList(u8) = .empty;
    defer notfound.deinit(vm.gpa);
    switch (st.phase) {
        .search => try notfound.appendSlice(vm.gpa, ByteBuf.fromHeader(seed.values[0].asHeap()).bytes()),
        .load => {
            st.loader = seed.values[0];
            st.data = seed.values[1];
        },
    }
    var answer: ?[2]Value = null;
    while (true) {
        const outcome = requireLoop(vm, name_val, name, &st, &notfound, answer, false) catch |e| return interp.narrowError(e);
        switch (outcome) {
            .done => |d| {
                const result = d;
                const w = @min(result.len, results_out.len);
                @memcpy(results_out[0..w], result[0..w]);
                return w;
            },
            .call => |call| {
                var r: [2]Value = .{ Value.nil(), Value.nil() };
                // The loader's data and resolved key wait in the Zig frame
                // while the loader runs: keep both rooted.
                const data_slot = try vm.parkTemp(st.data);
                const key_slot = try vm.parkTemp(st.loaded_key);
                const n = try vm.callValue(call.f, call.args[0..call.nargs], r[0..2]);
                st.loaded_key = vm.unparkTemp(key_slot);
                st.data = vm.unparkTemp(data_slot);
                answer = .{ r[0], if (n >= 2) r[1] else Value.nil() };
            },
        }
    }
}

fn require1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var b: [2]Value = .{ Value.nil(), Value.nil() };
    _ = try requireCore(vmOf(ctx), args, b[0..2]);
    return b[0];
}
fn requireN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return requireCore(vmOf(ctx), args, out);
}

// ---------------------------------------------------------------------------
// Runtime install — populate the `package` table after the registry loop
// ---------------------------------------------------------------------------

/// `package.config` — the constant layout string Lua exposes: dir separator, path
/// separator, the `?` template mark, the `!` exec-dir mark, the `-` ignore mark.
const config_string = "/\n;\n?\n!\n-\n";
/// Default `package.path`. Both source extensions are searched, `.mah` first.
///
/// The extension is a claim about which *language* the file is written in, and
/// therefore about who can run it:
///
///   * `.mah` — a mahina program. May use anything mahina offers (freezable
///     shapes, optional type annotations, host-mediated suspension), so stock
///     Lua cannot necessarily even parse it. mahina only.
///   * `.lua` — a Lua program. Runs under `lua`/`luajit` *and* mahina, since Lua
///     is a subset of what mahina accepts. The LuaJIT parity benchmarks are
///     genuinely this, and stay `.lua` permanently rather than by grandfather.
///
/// `.mah` is searched first so a project can shadow a Lua module with a mahina
/// one: you are running the mahina binary, so the mahina-specific file wins.
const default_path = "./?.mah;./?/init.mah;./?.lua;./?/init.lua";

/// The two built-in searchers, as `manual` registry entries: present in
/// `base_natives` for keyframe restore by name, but never installed at a global/
/// module slot — `installPackageRuntime` creates the live heap natives and places
/// them into `package.searchers`. (Order matters: preload before path.)
pub const searcher_natives = [_]function.BaseNative{
    .{ .name = "package.searcher.preload", .func = &searchPreload1, .multi = &searchPreloadN, .manual = true },
    .{ .name = "package.searcher.path", .func = &searchPath1, .multi = &searchPathN, .manual = true },
};

/// Library natives concatenated into `interp.base_natives`. `require` is a bare
/// global; `searchpath` namespaces under `package`; the two searchers are manual.
pub const natives = [_]function.BaseNative{
    .{ .name = "require", .func = &require1, .multi = &requireN },
    .{ .name = "searchpath", .func = &searchpath1, .multi = &searchpathN, .module = "package", .field = "searchpath" },
} ++ searcher_natives;

/// Populate the `package` table's runtime fields. Called from `installBaseLib`
/// after the `defineNative` loop has created the `package` table (via the
/// `searchpath` registry entry) and the `require` global. Idempotent only in the
/// sense that it overwrites; it is invoked exactly once per VM init.
///
/// `loaded` is pre-seeded with the built-in module tables so `require"string"` etc.
/// short-circuit without a filesystem probe. `searchers` is an array of the two
/// built-in searcher natives, created here from `searcher_natives` (keeping their
/// `multi` projection so `require` can pull two results). Every field is an ordinary
/// heap table/string/native reachable from `globals`, so it captures/restores
/// through the keyframe path with no special-casing (the searcher natives rebind by
/// name via the `manual` registry entries).
pub fn installPackageRuntime(vm: *Vm) interp.Error!void {
    const pkg = try packageTable(vm);

    // package.loaded — pre-seeded with the built-in modules (plus _G and package).
    const loaded = try vm.heap.newTable();
    try pkg.set(vm.gpa, try vm.heap.internValue("loaded"), Value.heap(&loaded.header));
    try seedLoaded(vm, loaded);

    // package.preload — empty; a host/script fills it to register in-memory modules.
    const preload = try vm.heap.newTable();
    try pkg.set(vm.gpa, try vm.heap.internValue("preload"), Value.heap(&preload.header));

    // package.path / cpath / config.
    try pkg.set(vm.gpa, try vm.heap.internValue("path"), try vm.heap.internValue(default_path));
    try pkg.set(vm.gpa, try vm.heap.internValue("cpath"), try vm.heap.internValue(""));
    try pkg.set(vm.gpa, try vm.heap.internValue("config"), try vm.heap.internValue(config_string));

    // package.searchers — array of the built-in searcher natives, in order.
    const searchers = try vm.heap.newTable();
    try pkg.set(vm.gpa, try vm.heap.internValue("searchers"), Value.heap(&searchers.header));
    for (searcher_natives, 0..) |bn, idx| {
        const nat = try vm.heap.newNative(bn.func, bn.name);
        nat.multi = bn.multi; // searchers return (loader, data) → keep the 2-result projection
        nat.protocol = function.Native.protocolOf(false, false, null, bn.multi != null);
        try searchers.set(vm.gpa, Value.int(@as(i64, @intCast(idx)) + 1), Value.heap(&nat.header));
    }
}

/// The built-in module names pre-seeded into `package.loaded` by the runtime.
/// Re-exported from `pkg_resolve` (the single source of truth shared with the
/// manifest validator and the language server, doc 92 §3, §5.6).
pub const builtin_modules = pkg_resolve.builtin_modules;
pub const isBuiltinModule = pkg_resolve.isBuiltinModule;

/// Sync `package.loaded` with any built-in module tables currently installed on
/// `globals` (called after `enableSystem` and `enableAio` so `proc` and `aio`
/// enter `package.loaded` when their groups are turned on). Does not overwrite
/// an existing entry and allocates zero strings for disabled modules.
pub fn syncLoaded(vm: *Vm) interp.Error!void {
    const pkg_key = vm.heap.lookupInterned("package") orelse return;
    const pkg_v = vm.globals.get(Value.heap(&pkg_key.header));
    if (!(pkg_v.isHeap() and pkg_v.heapType() == .table)) return;
    const pkg = Table.fromHeader(pkg_v.asHeap());
    const loaded_key = vm.heap.lookupInterned("loaded") orelse return;
    const loaded_v = pkg.get(Value.heap(&loaded_key.header));
    if (!(loaded_v.isHeap() and loaded_v.heapType() == .table)) return;
    try seedLoaded(vm, Table.fromHeader(loaded_v.asHeap()));
}

/// Pre-seed `package.loaded` with the built-in module tables already installed on
/// `globals`, so `require` of a built-in returns the live module table. `_G` maps
/// to the globals table itself (Lua's `package.loaded._G == _G`, already installed
/// on `globals` before `installPackageRuntime` runs).
fn seedLoaded(vm: *Vm, loaded: *Table) interp.Error!void {
    for (builtin_modules) |modname| {
        const key_obj = vm.heap.lookupInterned(modname) orelse continue;
        const key = Value.heap(&key_obj.header);
        const mod = vm.globals.get(key);
        if (mod.isHeap() and mod.heapType() == .table and loaded.get(key).isNil()) {
            try loaded.set(vm.gpa, key, mod);
        }
    }
}
