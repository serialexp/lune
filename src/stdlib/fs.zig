//! The built-in `fs` module (doc 93): filesystem metadata, listing, recursive
//! walk, globbing, directory creation, temporary directories, permission
//! changes, and safe recursive removal.
//!
//! All 10 functions belong to the `files` system group (`MH_SYSTEM_FILES`) and
//! are installed only when that group is enabled. Every host interaction goes
//! through the `off`/`record`/`replay` effect boundary (doc 65 §2, doc 93 §5)
//! and honours `--lua-io-errors` via `io.failWith`.
//!
//! Zero OS / `std.Io` imports — `wasm32-freestanding` clean (Rule Z-2).

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const system = @import("../system.zig");
const table = @import("../table.zig");
const glob = @import("../glob.zig");
const base = @import("base.zig");
const io = @import("io.zig");

const Value = value.Value;
const Vm = interp.Vm;
const Table = table.Table;
const ErrorClass = system.ErrorClass;
const FsKind = system.FsKind;

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

fn pathArg(vm: *Vm, args: []const Value, i: usize) anyerror![]const u8 {
    if (i >= args.len) return vm.badArg(i + 1, "string", null);
    const s = interp.strBytes(args[i]) orelse return vm.badArg(i + 1, "string", args[i]);
    if (std.mem.indexOfScalar(u8, s, 0) != null) return vm.badArgReason(i + 1, "path contains a NUL byte");
    return s;
}

fn optTable(vm: *Vm, args: []const Value, i: usize) anyerror!?*Table {
    if (i >= args.len or args[i].isNil()) return null;
    const v = args[i];
    if (!v.isHeap() or v.heapType() != .table) return vm.badArg(i + 1, "table", v);
    return Table.fromHeader(v.asHeap());
}

fn optError(vm: *Vm, arg_num: usize, comptime fmt: []const u8, fmt_args: anytype) anyerror {
    const msg = try std.fmt.allocPrint(vm.gpa, fmt, fmt_args);
    defer vm.gpa.free(msg);
    return vm.badArgReason(arg_num, msg);
}

fn exactInt(v: Value) ?i64 {
    if (v.isInt()) return v.asInt();
    if (v.isFloat()) return value.floatAsExactInt(v.asFloat());
    return null;
}

fn boolOpt(vm: *Vm, arg_num: usize, key: []const u8, v: Value) anyerror!bool {
    if (!v.isBool()) return optError(vm, arg_num, "option '{s}' must be a boolean, got {s}", .{ key, v.typeName() });
    return v.asBool();
}

fn maxEntriesOpt(vm: *Vm, arg_num: usize, v: Value) anyerror!usize {
    const n = exactInt(v) orelse return optError(vm, arg_num, "option 'max_entries' must be an integer, got {s}", .{v.typeName()});
    if (n < 0) return optError(vm, arg_num, "option 'max_entries' must be >= 0", .{});
    return std.math.cast(usize, n) orelse std.math.maxInt(usize);
}

fn maxDepthOpt(vm: *Vm, arg_num: usize, v: Value) anyerror!u16 {
    const n = exactInt(v) orelse return optError(vm, arg_num, "option 'max_depth' must be an integer, got {s}", .{v.typeName()});
    if (n < 1 or n > system.fs_hard_max_depth) {
        return optError(vm, arg_num, "option 'max_depth' must be between 1 and {d}", .{system.fs_hard_max_depth});
    }
    return @intCast(n);
}

fn parseKindsOpt(vm: *Vm, arg_num: usize, v: Value) anyerror!u8 {
    if (!v.isHeap() or v.heapType() != .table) {
        return optError(vm, arg_num, "option 'kinds' must be a table of kind strings, got {s}", .{v.typeName()});
    }
    const t = Table.fromHeader(v.asHeap());
    const n = t.length();
    var mask: u8 = 0;
    var count: i64 = 0;
    var ctrl = Value.nil();
    while (base.tableNext(t, ctrl)) |kv| {
        ctrl = kv.key;
        const idx = exactInt(kv.key) orelse return optError(vm, arg_num, "option 'kinds' must be a sequence of kind strings", .{});
        if (idx < 1 or idx > n) return optError(vm, arg_num, "option 'kinds' must be a sequence of kind strings", .{});
        const name = interp.strBytes(kv.val) orelse return optError(vm, arg_num, "option 'kinds' entries must be strings, got {s}", .{kv.val.typeName()});
        const k = FsKind.fromName(name) orelse return optError(vm, arg_num, "unknown entry kind '{s}'", .{name});
        mask |= k.bit();
        count += 1;
    }
    if (count != n) return optError(vm, arg_num, "option 'kinds' must be a dense sequence without holes", .{});
    return mask;
}

/// Parse a permission mode (doc 93 §2.1.1): 1..4 octal ASCII digits (`"755"`,
/// `"0644"`, `"1777"`) or an integer in `0..4095`.
pub fn parseModeValue(vm: *Vm, v: Value, arg_num: usize) anyerror!u16 {
    if (interp.strBytes(v)) |s| {
        if (s.len == 0 or s.len > 4) {
            return vm.badArgReason(arg_num, "mode must be a 1-4 digit octal string or integer in 0..4095");
        }
        var acc: u16 = 0;
        for (s) |c| {
            if (c < '0' or c > '7') {
                return vm.badArgReason(arg_num, "mode must be a 1-4 digit octal string or integer in 0..4095");
            }
            acc = (acc << 3) | @as(u16, c - '0');
        }
        return acc;
    }
    if (exactInt(v)) |n| {
        if (n < 0 or n > 0x0FFF) {
            return vm.badArgReason(arg_num, "mode integer must be in 0..4095");
        }
        return @intCast(n);
    }
    return vm.badArg(arg_num, "octal string or integer", v);
}

/// Format a 12-bit POSIX mode as its canonical octal string (doc 93 §2.1.1):
/// 3 zero-padded digits when `<= 0o777`, 4 zero-padded digits otherwise.
pub fn formatMode(mode: u16, buf: *[4]u8) []const u8 {
    const m: u16 = mode & 0x0FFF;
    if (m <= 0x1FF) {
        buf[0] = '0' + @as(u8, @intCast((m >> 6) & 7));
        buf[1] = '0' + @as(u8, @intCast((m >> 3) & 7));
        buf[2] = '0' + @as(u8, @intCast(m & 7));
        return buf[0..3];
    }
    buf[0] = '0' + @as(u8, @intCast((m >> 9) & 7));
    buf[1] = '0' + @as(u8, @intCast((m >> 6) & 7));
    buf[2] = '0' + @as(u8, @intCast((m >> 3) & 7));
    buf[3] = '0' + @as(u8, @intCast(m & 7));
    return buf[0..4];
}

fn pollStop(ctx: *anyopaque) system.StopReason {
    const vm = vmOf(ctx);
    if (vm.heap.interruptPending()) return .interrupted;
    if (vm.debug) |d| if (d.terminateRequested()) return .terminated;
    return .none;
}

fn stopPollFor(vm: *Vm) system.StopPoll {
    return .{ .ctx = @ptrCast(vm), .poll = &pollStop };
}

fn stopToError(r: system.StopReason) anyerror {
    return switch (r) {
        .interrupted => error.Interrupted,
        .terminated => error.DebugTerminated,
        .none => unreachable,
    };
}

// ---------------------------------------------------------------------------
// fs.exists / fs.is_dir
// ---------------------------------------------------------------------------

fn fsExistsN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    const res: bool = switch (vm.effect_mode) {
        .replay => blk: {
            const v = switch (try interp.peekReplayHost(vm, .fs_probe)) {
                .value => |val| val,
                else => return error.EffectKindMismatch,
            };
            if (!v.isBool()) return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk v.asBool();
        },
        .off, .record => blk: {
            const b = if (vm.system) |sys|
                if (sys.vtable.probeExists) |f| f(sys.ctx, path) else false
            else
                false;
            try interp.recordHost(vm, .fs_probe, .{ .value = Value.boolean(b) });
            break :blk b;
        },
    };
    return io.putResults(out, &.{Value.boolean(res)});
}

fn fsIsDirN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    const res: bool = switch (vm.effect_mode) {
        .replay => blk: {
            const v = switch (try interp.peekReplayHost(vm, .fs_probe)) {
                .value => |val| val,
                else => return error.EffectKindMismatch,
            };
            if (!v.isBool()) return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk v.asBool();
        },
        .off, .record => blk: {
            const b = if (vm.system) |sys|
                if (sys.vtable.probeIsDir) |f| f(sys.ctx, path) else false
            else
                false;
            try interp.recordHost(vm, .fs_probe, .{ .value = Value.boolean(b) });
            break :blk b;
        },
    };
    return io.putResults(out, &.{Value.boolean(res)});
}

// ---------------------------------------------------------------------------
// fs.stat
// ---------------------------------------------------------------------------

fn fsStatN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    var follow_symlinks = true;
    if (try optTable(vm, args, 1)) |opts| {
        var ctrl = Value.nil();
        while (base.tableNext(opts, ctrl)) |kv| {
            ctrl = kv.key;
            const key = interp.strBytes(kv.key) orelse return optError(vm, 2, "unknown option", .{});
            if (std.mem.eql(u8, key, "follow_symlinks")) {
                follow_symlinks = try boolOpt(vm, 2, key, kv.val);
            } else {
                return optError(vm, 2, "unknown option '{s}'", .{key});
            }
        }
    }

    try interp.noteIoErrorMode(vm);

    var enc_buf: [system.fs_stat_record_len]u8 = undefined;
    const st: system.FsStat = switch (vm.effect_mode) {
        .replay => switch (try interp.peekReplayHost(vm, .fs_stat)) {
            .fail => |c| {
                interp.commitReplayHost(vm);
                return io.failWith(vm, out, "stat", .{ .path = path }, c, false);
            },
            .bytes => |span| blk: {
                const decoded = system.decodeFsStat(vm.effect_log.bytesOf(span)) orelse return error.EffectKindMismatch;
                interp.commitReplayHost(vm);
                break :blk decoded;
            },
            .value, .string => return error.EffectKindMismatch,
        },
        .off, .record => blk: {
            const r: system.Result(system.FsStat) = if (vm.system) |sys|
                if (sys.vtable.stat) |f| f(sys.ctx, path, follow_symlinks) else .{ .fail = .other }
            else
                .{ .fail = .other };
            switch (r) {
                .fail => |c| {
                    try interp.recordHost(vm, .fs_stat, .{ .fail = c });
                    return io.failWith(vm, out, "stat", .{ .path = path }, c, false);
                },
                .ok => |s| {
                    const rec = system.encodeFsStat(s, &enc_buf);
                    try interp.recordHostBytes(vm, .fs_stat, rec);
                    break :blk system.decodeFsStat(rec) orelse unreachable;
                },
            }
        },
    };

    var mode_buf: [4]u8 = undefined;
    const t = try vm.heap.newTableSized(5);
    try t.set(vm.gpa, try vm.heap.internValue("kind"), try vm.heap.internValue(st.kind.name()));
    const clamped_size: i64 = @intCast(@min(st.size, @as(u64, std.math.maxInt(i64))));
    try t.set(vm.gpa, try vm.heap.internValue("size"), Value.int(clamped_size));
    try t.set(vm.gpa, try vm.heap.internValue("mode"), try vm.heap.internValue(formatMode(st.mode, &mode_buf)));
    try t.set(vm.gpa, try vm.heap.internValue("mtime_ns"), Value.int(st.mtime_ns));
    try t.set(vm.gpa, try vm.heap.internValue("readonly"), Value.boolean(st.readonly));
    return io.putResults(out, &.{Value.heap(&t.header)});
}

// ---------------------------------------------------------------------------
// fs_list binary decoder (shared by fs.list, fs.walk, fs.glob)
// ---------------------------------------------------------------------------

fn decodeFsList(vm: *Vm, out: []Value, verb: []const u8, expected_format: u8, rec: []const u8) anyerror!usize {
    if (rec.len < 6) return error.EffectKindMismatch;
    const status = rec[0];
    if (status == 1) {
        const class = std.enums.fromInt(ErrorClass, rec[1]) orelse return error.EffectKindMismatch;
        const path_len = std.mem.readInt(u32, rec[2..6], .little);
        if (rec.len - 6 != path_len) return error.EffectKindMismatch;
        const fail_path = rec[6..];
        if (!std.unicode.utf8ValidateSlice(fail_path)) return error.EffectKindMismatch;
        return io.failWith(vm, out, verb, .{ .path = fail_path }, class, false);
    }
    if (status != 0) return error.EffectKindMismatch;
    const fmt = rec[1];
    if (fmt != expected_format) return error.EffectKindMismatch;
    const count = std.mem.readInt(u32, rec[2..6], .little);

    const arr = try vm.heap.newTable();
    var pos: usize = 6;
    if (fmt == 0) {
        if (count > (rec.len - 6) / 4) return error.EffectKindMismatch;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (rec.len - pos < 4) return error.EffectKindMismatch;
            const len = std.mem.readInt(u32, rec[pos..][0..4], .little);
            pos += 4;
            if (rec.len - pos < len) return error.EffectKindMismatch;
            const s = rec[pos..][0..len];
            pos += len;
            if (!std.unicode.utf8ValidateSlice(s)) return error.EffectKindMismatch;
            try arr.set(vm.gpa, Value.int(@as(i64, i) + 1), try vm.heap.internValue(s));
        }
    } else {
        if (count > (rec.len - 6) / 7) return error.EffectKindMismatch;
        const k_path = try vm.heap.internValue("path");
        const k_name = try vm.heap.internValue("name");
        const k_kind = try vm.heap.internValue("kind");
        const k_depth = try vm.heap.internValue("depth");
        var kind_cache: [8]?Value = @splat(null);

        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (rec.len - pos < 7) return error.EffectKindMismatch;
            const kind = std.enums.fromInt(FsKind, rec[pos]) orelse return error.EffectKindMismatch;
            const depth = std.mem.readInt(u16, rec[pos + 1 ..][0..2], .little);
            const len = std.mem.readInt(u32, rec[pos + 3 ..][0..4], .little);
            pos += 7;
            if (rec.len - pos < len) return error.EffectKindMismatch;
            const rel = rec[pos..][0..len];
            pos += len;
            if (!std.unicode.utf8ValidateSlice(rel)) return error.EffectKindMismatch;

            const k_idx = @intFromEnum(kind);
            const kind_val = kind_cache[k_idx] orelse blk: {
                const kv = try vm.heap.internValue(kind.name());
                kind_cache[k_idx] = kv;
                break :blk kv;
            };
            const base_name = if (std.mem.lastIndexOfScalar(u8, rel, '/')) |slash| rel[slash + 1 ..] else rel;

            const row = try vm.heap.newTableSized(4);
            try row.set(vm.gpa, k_path, try vm.heap.internValue(rel));
            try row.set(vm.gpa, k_name, try vm.heap.internValue(base_name));
            try row.set(vm.gpa, k_kind, kind_val);
            try row.set(vm.gpa, k_depth, Value.int(@as(i64, depth)));
            try arr.set(vm.gpa, Value.int(@as(i64, i) + 1), Value.heap(&row.header));
        }
    }
    if (pos != rec.len) return error.EffectKindMismatch;
    return io.putResults(out, &.{Value.heap(&arr.header)});
}

// ---------------------------------------------------------------------------
// fs.list
// ---------------------------------------------------------------------------

fn fsListN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const dir = try pathArg(vm, args, 0);
    var max_entries: usize = system.fs_default_max_entries;
    var skip_non_utf8 = false;
    if (try optTable(vm, args, 1)) |opts| {
        var ctrl = Value.nil();
        while (base.tableNext(opts, ctrl)) |kv| {
            ctrl = kv.key;
            const key = interp.strBytes(kv.key) orelse return optError(vm, 2, "unknown option", .{});
            if (std.mem.eql(u8, key, "max_entries")) {
                max_entries = try maxEntriesOpt(vm, 2, kv.val);
            } else if (std.mem.eql(u8, key, "skip_non_utf8")) {
                skip_non_utf8 = try boolOpt(vm, 2, key, kv.val);
            } else {
                return optError(vm, 2, "unknown option '{s}'", .{key});
            }
        }
    }

    var local_fail: std.ArrayList(u8) = .empty;
    defer local_fail.deinit(vm.gpa);

    const rec: []const u8 = switch (vm.effect_mode) {
        .replay => blk: {
            try interp.noteIoErrorMode(vm);
            const bytes = switch (try interp.peekReplayHost(vm, .fs_list)) {
                .bytes => |span| vm.effect_log.bytesOf(span),
                else => return error.EffectKindMismatch,
            };
            if (!system.validateFsList(bytes, 0)) return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk bytes;
        },
        .off, .record => blk: {
            const bytes: []const u8 = if (vm.system) |sys|
                if (sys.vtable.listDir) |f| switch (f(sys.ctx, .{
                    .dir = dir,
                    .max_entries = max_entries,
                    .skip_non_utf8 = skip_non_utf8,
                    .stop = stopPollFor(vm),
                })) {
                    .encoded => |b| b,
                    .stopped => |r| return stopToError(r),
                    .out_of_memory => return error.OutOfMemory,
                } else fail_blk: {
                    try system.encodeFsListFail(vm.gpa, &local_fail, .other, dir);
                    break :fail_blk local_fail.items;
                }
            else fail_blk: {
                try system.encodeFsListFail(vm.gpa, &local_fail, .other, dir);
                break :fail_blk local_fail.items;
            };
            try interp.noteIoErrorMode(vm);
            try interp.recordHostBytes(vm, .fs_list, bytes);
            break :blk bytes;
        },
    };
    return decodeFsList(vm, out, "list", 0, rec);
}

// ---------------------------------------------------------------------------
// fs.walk
// ---------------------------------------------------------------------------

fn fsWalkN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const dir = try pathArg(vm, args, 0);
    var follow_symlinks = false;
    var skip_hidden = false;
    var skip_non_utf8 = false;
    var kinds_mask: u8 = system.fs_all_kinds_mask;
    var max_depth: ?u16 = null;
    var max_entries: usize = system.fs_default_max_entries;
    if (try optTable(vm, args, 1)) |opts| {
        var ctrl = Value.nil();
        while (base.tableNext(opts, ctrl)) |kv| {
            ctrl = kv.key;
            const key = interp.strBytes(kv.key) orelse return optError(vm, 2, "unknown option", .{});
            if (std.mem.eql(u8, key, "follow_symlinks")) {
                follow_symlinks = try boolOpt(vm, 2, key, kv.val);
            } else if (std.mem.eql(u8, key, "skip_hidden")) {
                skip_hidden = try boolOpt(vm, 2, key, kv.val);
            } else if (std.mem.eql(u8, key, "skip_non_utf8")) {
                skip_non_utf8 = try boolOpt(vm, 2, key, kv.val);
            } else if (std.mem.eql(u8, key, "kinds")) {
                kinds_mask = try parseKindsOpt(vm, 2, kv.val);
            } else if (std.mem.eql(u8, key, "max_depth")) {
                max_depth = try maxDepthOpt(vm, 2, kv.val);
            } else if (std.mem.eql(u8, key, "max_entries")) {
                max_entries = try maxEntriesOpt(vm, 2, kv.val);
            } else {
                return optError(vm, 2, "unknown option '{s}'", .{key});
            }
        }
    }

    var local_fail: std.ArrayList(u8) = .empty;
    defer local_fail.deinit(vm.gpa);

    const rec: []const u8 = switch (vm.effect_mode) {
        .replay => blk: {
            try interp.noteIoErrorMode(vm);
            const bytes = switch (try interp.peekReplayHost(vm, .fs_list)) {
                .bytes => |span| vm.effect_log.bytesOf(span),
                else => return error.EffectKindMismatch,
            };
            if (!system.validateFsList(bytes, 1)) return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk bytes;
        },
        .off, .record => blk: {
            const bytes: []const u8 = if (vm.system) |sys|
                if (sys.vtable.walkDir) |f| switch (f(sys.ctx, .{
                    .dir = dir,
                    .follow_symlinks = follow_symlinks,
                    .skip_hidden = skip_hidden,
                    .skip_non_utf8 = skip_non_utf8,
                    .kinds = kinds_mask,
                    .max_depth = max_depth,
                    .max_entries = max_entries,
                    .include_meta = true,
                    .stop = stopPollFor(vm),
                })) {
                    .encoded => |b| b,
                    .stopped => |r| return stopToError(r),
                    .out_of_memory => return error.OutOfMemory,
                } else fail_blk: {
                    try system.encodeFsListFail(vm.gpa, &local_fail, .other, dir);
                    break :fail_blk local_fail.items;
                }
            else fail_blk: {
                try system.encodeFsListFail(vm.gpa, &local_fail, .other, dir);
                break :fail_blk local_fail.items;
            };
            try interp.noteIoErrorMode(vm);
            try interp.recordHostBytes(vm, .fs_list, bytes);
            break :blk bytes;
        },
    };
    return decodeFsList(vm, out, "walk", 1, rec);
}

// ---------------------------------------------------------------------------
// fs.glob
// ---------------------------------------------------------------------------

const empty_fs_list_format0 = [_]u8{ 0, 0, 0, 0, 0, 0 };

fn globMatchCb(ctx: *anyopaque, rel_path: []const u8, _: FsKind) bool {
    const pat: *const glob.Pattern = @ptrCast(@alignCast(ctx));
    return pat.match(rel_path);
}

fn verifyRootIsDir(sys: system.HostSystem, root: []const u8) ?ErrorClass {
    const stat_fn = sys.vtable.stat orelse return .other;
    return switch (stat_fn(sys.ctx, root, true)) {
        .ok => |st| if (st.kind == .directory) null else .not_a_directory,
        .fail => |c| c,
    };
}

fn fsGlobN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const pat_raw = try pathArg(vm, args, 0);
    var pat = glob.compile(vm.gpa, pat_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return vm.badArgReason(1, glob.errorMessage(e)),
    };
    defer pat.deinit();

    const root: ?[]const u8 = if (args.len >= 2 and !args[1].isNil())
        try pathArg(vm, args, 1)
    else
        null;

    var skip_hidden = false;
    var skip_non_utf8 = false;
    var follow_symlinks = false;
    var kinds_mask: u8 = FsKind.file.bit();
    var max_depth: ?u16 = null;
    var max_entries: usize = system.fs_default_max_entries;
    if (try optTable(vm, args, 2)) |opts| {
        var ctrl = Value.nil();
        while (base.tableNext(opts, ctrl)) |kv| {
            ctrl = kv.key;
            const key = interp.strBytes(kv.key) orelse return optError(vm, 3, "unknown option", .{});
            if (std.mem.eql(u8, key, "skip_hidden")) {
                skip_hidden = try boolOpt(vm, 3, key, kv.val);
            } else if (std.mem.eql(u8, key, "skip_non_utf8")) {
                skip_non_utf8 = try boolOpt(vm, 3, key, kv.val);
            } else if (std.mem.eql(u8, key, "follow_symlinks")) {
                follow_symlinks = try boolOpt(vm, 3, key, kv.val);
            } else if (std.mem.eql(u8, key, "kinds")) {
                kinds_mask = try parseKindsOpt(vm, 3, kv.val);
            } else if (std.mem.eql(u8, key, "max_depth")) {
                max_depth = try maxDepthOpt(vm, 3, kv.val);
            } else if (std.mem.eql(u8, key, "max_entries")) {
                max_entries = try maxEntriesOpt(vm, 3, kv.val);
            } else {
                return optError(vm, 3, "unknown option '{s}'", .{key});
            }
        }
    }

    var local_buf: std.ArrayList(u8) = .empty;
    defer local_buf.deinit(vm.gpa);
    var walk_dir_buf: std.ArrayList(u8) = .empty;
    defer walk_dir_buf.deinit(vm.gpa);

    const rec: []const u8 = switch (vm.effect_mode) {
        .replay => blk: {
            try interp.noteIoErrorMode(vm);
            const bytes = switch (try interp.peekReplayHost(vm, .fs_list)) {
                .bytes => |span| vm.effect_log.bytesOf(span),
                else => return error.EffectKindMismatch,
            };
            if (!system.validateFsList(bytes, 0)) return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk bytes;
        },
        .off, .record => blk: {
            const st0 = pollStop(ctx);
            if (st0 != .none) return stopToError(st0);

            const effective_root = root orelse ".";
            const sys = vm.system orelse {
                try system.encodeFsListFail(vm.gpa, &local_buf, .other, effective_root);
                try interp.noteIoErrorMode(vm);
                try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                break :blk local_buf.items;
            };
            const walk_fn = sys.vtable.walkDir orelse {
                try system.encodeFsListFail(vm.gpa, &local_buf, .other, effective_root);
                try interp.noteIoErrorMode(vm);
                try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                break :blk local_buf.items;
            };

            const raw_pref = pat.literalPrefix(skip_hidden);
            // If `kinds` includes directories and the prefix directory itself
            // matches `pat` (e.g. `a/**` with `kinds = {"directory"}`), do not
            // skip past it via the prefix shortcut so the directory is emitted.
            const pref: glob.LiteralPrefix = if (raw_pref.path.len > 0 and
                (kinds_mask & FsKind.directory.bit()) != 0 and
                pat.match(raw_pref.path))
                .{ .path = "", .depth = 0 }
            else
                raw_pref;

            // Empty pattern or depth ceiling already exhausted before entering prefix.
            const short_empty = pat.branches.len == 0 or
                (max_depth != null and max_depth.? <= pref.depth) or
                (pat.static_max_depth != null and pat.static_max_depth.? <= pref.depth);
            if (short_empty) {
                if (verifyRootIsDir(sys, effective_root)) |c| {
                    try system.encodeFsListFail(vm.gpa, &local_buf, c, effective_root);
                    try interp.noteIoErrorMode(vm);
                    try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                    break :blk local_buf.items;
                }
                const st1 = pollStop(ctx);
                if (st1 != .none) return stopToError(st1);
                try interp.noteIoErrorMode(vm);
                try interp.recordHostBytes(vm, .fs_list, &empty_fs_list_format0);
                break :blk &empty_fs_list_format0;
            }

            // Validate each literal prefix component so symlink / missing /
            // non-directory prefixes match a full walk from `effective_root`.
            // Never take the prefix shortcut when `root` was explicitly `""`:
            // `fs.glob("dir/*", "")` must fail on `""` just like `fs.list("")`.
            var walk_dir: []const u8 = effective_root;
            var result_prefix: []const u8 = "";
            var depth_offset: u16 = 0;

            if (pref.path.len > 0 and (root == null or root.?.len > 0)) {
                if (sys.vtable.stat) |stat_fn| {
                    if (root) |r| {
                        try walk_dir_buf.appendSlice(vm.gpa, r);
                        if (r.len > 0 and r[r.len - 1] != '/') try walk_dir_buf.append(vm.gpa, '/');
                    }
                    var comp_it = std.mem.splitScalar(u8, pref.path, '/');
                    var prefix_ok = true;
                    var first_comp = true;
                    while (comp_it.next()) |comp| {
                        const stp = pollStop(ctx);
                        if (stp != .none) return stopToError(stp);
                        if (!first_comp) try walk_dir_buf.append(vm.gpa, '/');
                        first_comp = false;
                        try walk_dir_buf.appendSlice(vm.gpa, comp);
                        switch (stat_fn(sys.ctx, walk_dir_buf.items, false)) {
                            .ok => |st| {
                                if (st.kind == .directory) continue;
                                if (st.kind == .symlink and follow_symlinks) {
                                    switch (stat_fn(sys.ctx, walk_dir_buf.items, true)) {
                                        .ok => |tst| if (tst.kind == .directory) continue,
                                        .fail => |tc| if (tc != .not_found and tc != .not_a_directory) {
                                            try system.encodeFsListFail(vm.gpa, &local_buf, tc, walk_dir_buf.items);
                                            try interp.noteIoErrorMode(vm);
                                            try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                                            break :blk local_buf.items;
                                        },
                                    }
                                }
                                prefix_ok = false;
                                break;
                            },
                            .fail => |c| {
                                if (c == .not_found or c == .not_a_directory) {
                                    prefix_ok = false;
                                    break;
                                }
                                try system.encodeFsListFail(vm.gpa, &local_buf, c, walk_dir_buf.items);
                                try interp.noteIoErrorMode(vm);
                                try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                                break :blk local_buf.items;
                            },
                        }
                    }
                    if (!prefix_ok) {
                        if (verifyRootIsDir(sys, effective_root)) |c| {
                            try system.encodeFsListFail(vm.gpa, &local_buf, c, effective_root);
                            try interp.noteIoErrorMode(vm);
                            try interp.recordHostBytes(vm, .fs_list, local_buf.items);
                            break :blk local_buf.items;
                        }
                        try interp.noteIoErrorMode(vm);
                        try interp.recordHostBytes(vm, .fs_list, &empty_fs_list_format0);
                        break :blk &empty_fs_list_format0;
                    }
                    walk_dir = walk_dir_buf.items;
                    result_prefix = pref.path;
                    depth_offset = pref.depth;
                }
            }

            const eff_max_depth: ?u16 = blk_d: {
                if (max_depth != null and pat.static_max_depth != null) break :blk_d @min(max_depth.?, pat.static_max_depth.?);
                break :blk_d max_depth orelse pat.static_max_depth;
            };

            const bytes: []const u8 = switch (walk_fn(sys.ctx, .{
                .dir = walk_dir,
                .follow_symlinks = follow_symlinks,
                .skip_hidden = skip_hidden,
                .skip_non_utf8 = skip_non_utf8,
                .kinds = kinds_mask,
                .max_depth = eff_max_depth,
                .max_entries = max_entries,
                .match_ctx = @ptrCast(&pat),
                .match_fn = &globMatchCb,
                .result_prefix = result_prefix,
                .initial_depth = depth_offset,
                .include_meta = false,
                .stop = stopPollFor(vm),
            })) {
                .encoded => |b| b,
                .stopped => |r| return stopToError(r),
                .out_of_memory => return error.OutOfMemory,
            };
            try interp.noteIoErrorMode(vm);
            try interp.recordHostBytes(vm, .fs_list, bytes);
            break :blk bytes;
        },
    };
    return decodeFsList(vm, out, "glob", 0, rec);
}

// ---------------------------------------------------------------------------
// fs.mkdir
// ---------------------------------------------------------------------------

fn fsMkdirN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    var parents = true;
    var mode: u16 = 0o777;
    if (try optTable(vm, args, 1)) |opts| {
        var ctrl = Value.nil();
        while (base.tableNext(opts, ctrl)) |kv| {
            ctrl = kv.key;
            const key = interp.strBytes(kv.key) orelse return optError(vm, 2, "unknown option", .{});
            if (std.mem.eql(u8, key, "parents")) {
                parents = try boolOpt(vm, 2, key, kv.val);
            } else if (std.mem.eql(u8, key, "mode")) {
                mode = try parseModeValue(vm, kv.val, 2);
            } else {
                return optError(vm, 2, "unknown option '{s}'", .{key});
            }
        }
    }

    try interp.noteIoErrorMode(vm);
    const err = try io.control(vm, .fs_mutate, struct {
        path: []const u8,
        parents: bool,
        mode: u16,
        pub fn run(self: @This(), v: *Vm) anyerror!?ErrorClass {
            const sys = v.system orelse return .other;
            const f = sys.vtable.mkdir orelse return .other;
            return f(sys.ctx, self.path, self.parents, self.mode);
        }
    }{ .path = path, .parents = parents, .mode = mode });
    if (err) |c| return io.failWith(vm, out, "create directory", .{ .path = path }, c, false);
    return io.putResults(out, &.{Value.boolean(true)});
}

// ---------------------------------------------------------------------------
// fs.mkdtemp
// ---------------------------------------------------------------------------

fn fsMkdtempN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const prefix: []const u8 = if (args.len >= 1 and !args[0].isNil())
        try pathArg(vm, args, 0)
    else
        "mahina_";
    if (std.mem.indexOfScalar(u8, prefix, '/') != null or
        std.mem.indexOfScalar(u8, prefix, '\\') != null or
        std.mem.indexOf(u8, prefix, "..") != null)
    {
        return vm.badArgReason(1, "prefix must be a single path component (no '/', '\\', or '..')");
    }
    const dir: ?[]const u8 = if (args.len >= 2 and !args[1].isNil())
        try pathArg(vm, args, 1)
    else
        null;

    try interp.noteIoErrorMode(vm);
    const label = dir orelse "temp";
    const name: Value = switch (vm.effect_mode) {
        .replay => switch (try interp.peekReplayHost(vm, .fs_tmpname)) {
            .string => |span| blk: {
                const s = vm.effect_log.bytesOf(span);
                if (!std.unicode.utf8ValidateSlice(s)) return error.EffectKindMismatch;
                const v = try vm.heap.internValue(s);
                interp.commitReplayHost(vm);
                break :blk v;
            },
            .fail => |c| {
                interp.commitReplayHost(vm);
                return io.failWith(vm, out, "create temporary directory in", .{ .path = label }, c, false);
            },
            .value, .bytes => return error.EffectKindMismatch,
        },
        .off, .record => blk: {
            const r: system.Result([]const u8) = if (vm.system) |sys|
                if (sys.vtable.mkdtemp) |f| f(sys.ctx, prefix, dir) else .{ .fail = .other }
            else
                .{ .fail = .other };
            switch (r) {
                .ok => |s| {
                    if (!std.unicode.utf8ValidateSlice(s)) {
                        try interp.recordHost(vm, .fs_tmpname, .{ .fail = .not_utf8 });
                        return io.failWith(vm, out, "create temporary directory in", .{ .path = label }, .not_utf8, false);
                    }
                    const v = try vm.heap.internValue(s);
                    try interp.recordHost(vm, .fs_tmpname, .{ .value = v });
                    break :blk v;
                },
                .fail => |c| {
                    try interp.recordHost(vm, .fs_tmpname, .{ .fail = c });
                    return io.failWith(vm, out, "create temporary directory in", .{ .path = label }, c, false);
                },
            }
        },
    };
    return io.putResults(out, &.{name});
}

// ---------------------------------------------------------------------------
// fs.chmod
// ---------------------------------------------------------------------------

fn fsChmodN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    if (args.len < 2) return vm.badArg(2, "octal string or integer", null);
    const mode = try parseModeValue(vm, args[1], 2);

    try interp.noteIoErrorMode(vm);
    const err = try io.control(vm, .fs_mutate, struct {
        path: []const u8,
        mode: u16,
        pub fn run(self: @This(), v: *Vm) anyerror!?ErrorClass {
            const sys = v.system orelse return .other;
            const f = sys.vtable.chmod orelse return .other;
            return f(sys.ctx, self.path, self.mode);
        }
    }{ .path = path, .mode = mode });
    if (err) |c| return io.failWith(vm, out, "chmod", .{ .path = path }, c, false);
    return io.putResults(out, &.{Value.boolean(true)});
}

// ---------------------------------------------------------------------------
// fs.remove_all
// ---------------------------------------------------------------------------

fn fsRemoveAllN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args, 0);
    if (path.len == 0) return vm.badArgReason(1, "refusing to remove empty path");

    var rec_buf: std.ArrayList(u8) = .empty;
    defer rec_buf.deinit(vm.gpa);

    const decoded: system.DecodedRemoveAll = switch (vm.effect_mode) {
        .replay => blk: {
            try interp.noteIoErrorMode(vm);
            const bytes = switch (try interp.peekReplayHost(vm, .fs_remove_all)) {
                .bytes => |span| vm.effect_log.bytesOf(span),
                else => return error.EffectKindMismatch,
            };
            const d = system.decodeFsRemoveAll(bytes) orelse return error.EffectKindMismatch;
            interp.commitReplayHost(vm);
            break :blk d;
        },
        .off, .record => blk: {
            const outcome: system.FsRemoveAllOutcome = if (vm.system) |sys|
                if (sys.vtable.removeAll) |f| f(sys.ctx, path, stopPollFor(vm)) else .{ .fail = .{ .class = .other, .path = path } }
            else
                .{ .fail = .{ .class = .other, .path = path } };
            switch (outcome) {
                .unsafe_path => try system.encodeFsRemoveAll(vm.gpa, &rec_buf, .unsafe_path),
                .stopped => |r| return stopToError(r),
                .out_of_memory => return error.OutOfMemory,
                .removed => try system.encodeFsRemoveAll(vm.gpa, &rec_buf, .removed),
                .missing => try system.encodeFsRemoveAll(vm.gpa, &rec_buf, .missing),
                .fail => |f| try system.encodeFsRemoveAll(vm.gpa, &rec_buf, .{ .fail = .{ .class = f.class, .path = f.path } }),
            }
            try interp.noteIoErrorMode(vm);
            try interp.recordHostBytes(vm, .fs_remove_all, rec_buf.items);
            break :blk system.decodeFsRemoveAll(rec_buf.items) orelse unreachable;
        },
    };

    return switch (decoded) {
        .removed => io.putResults(out, &.{Value.boolean(true)}),
        .missing => io.putResults(out, &.{Value.boolean(false)}),
        .unsafe_path => vm.badArgReason(1, "refusing to remove '.', '..', working directory, an ancestor of it, or a filesystem root"),
        .fail => |f| io.failWith(vm, out, "remove", .{ .path = f.path }, f.class, false),
    };
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

fn entry(comptime name: []const u8, comptime core: function.NativeMultiFn, comptime field: []const u8) function.BaseNative {
    return .{ .name = name, .func = io.single(core), .multi = core, .module = "fs", .field = field, .groups = .{ .files = true } };
}

pub const natives = [_]function.BaseNative{
    entry("fs.exists", &fsExistsN, "exists"),
    entry("fs.is_dir", &fsIsDirN, "is_dir"),
    entry("fs.stat", &fsStatN, "stat"),
    entry("fs.list", &fsListN, "list"),
    entry("fs.walk", &fsWalkN, "walk"),
    entry("fs.glob", &fsGlobN, "glob"),
    entry("fs.mkdir", &fsMkdirN, "mkdir"),
    entry("fs.mkdtemp", &fsMkdtempN, "mkdtemp"),
    entry("fs.chmod", &fsChmodN, "chmod"),
    entry("fs.remove_all", &fsRemoveAllN, "remove_all"),
};
