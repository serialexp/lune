//! The in-memory effect log (doc 02, doc 65 §4.2): the ordered list of
//! nondeterministic inputs a run observed. `record` appends, `replay` reads
//! front to back, and `effectser` maps it to and from the wire format.
//!
//! A result is a scalar or `nil`, a string's bytes, the bytes of a `b`-mode
//! read, or the error class of a failed host call. The log holds no heap
//! value (doc 86 §6.1): every byte lives in the log's own buffer, so one log
//! outlives the VMs that record and replay it and never roots an object.
//! A replay turns a string entry back into a value only when it consumes
//! it, interning it then, as the recording interned it when the host
//! produced it, so both runs allocate the same objects in the same order.
//! (Interning a whole log at decode would allocate its strings early.) A
//! byte array is mutable, so a `b`-mode read keeps its own copy too and a
//! replay builds a fresh array from it each time.

const std = @import("std");
const value = @import("value.zig");
const function = @import("function.zig");
const system = @import("system.zig");
const string = @import("string.zig");
const pkg_map = @import("pkg_map.zig");

const Value = value.Value;
pub const EffectKind = function.EffectKind;

/// A run of bytes in `EffectLog.bytes`.
pub const ByteSpan = struct { start: usize, len: usize };

/// One recorded nondeterministic input: the effect that produced it and what
/// it returned.
pub const Effect = struct {
    kind: EffectKind,
    result: Result,

    pub const Result = union(enum) {
        /// A scalar or `nil`, never a heap value.
        value: Value,
        /// A string result (`getenv`, `file_read`, a text read): its bytes,
        /// in `EffectLog.bytes`.
        string: ByteSpan,
        /// A `b`-mode read: the bytes, in `EffectLog.bytes`.
        bytes: ByteSpan,
        /// The host call failed (doc 65 §4.2). The message is rebuilt from
        /// the class and the program's own arguments, so only the class is
        /// logged.
        fail: system.ErrorClass,
    };

    /// A scalar result. A string goes through `EffectLog.appendValue`.
    pub fn of(kind: EffectKind, v: Value) Effect {
        std.debug.assert(!v.isHeap());
        return .{ .kind = kind, .result = .{ .value = v } };
    }
};

/// What a host operation hands the record/replay boundary, and what a replay
/// hands back: an entry's result with a string as a live heap string of the
/// VM at hand (`Vm.recordHost`, `Vm.replayHost`).
pub const HostResult = union(enum) {
    /// A scalar, `nil`, or a heap string.
    value: Value,
    /// A `b`-mode read: the bytes, in `EffectLog.bytes`.
    bytes: ByteSpan,
    fail: system.ErrorClass,
};

/// The encoded size of a `PkgMap` in `schema/trace.json`: `has_project_root`
/// (1) + `owners.len` (4) + each owner (`kind` 1 + `key_prefix` 4+len +
/// `shown_prefix` 4+len + `deps.len` 4 + each dep `key` 4+len + `owner` 4).
pub fn pkgMapSize(map: pkg_map.PackageMap) usize {
    var total: usize = 1 + 4;
    for (map.owners) |o| {
        total += 1 + 4 + o.key_prefix.len + 4 + o.shown_prefix.len + 4;
        for (o.deps) |d| {
            total += 4 + d.key.len + 4;
        }
    }
    return total;
}

/// The encoded size of an effect file with no entries and an empty package map:
/// `version` (4) + `effects.len` (4) + empty `pkg_map` (1 + 4).
pub const file_header_size: usize = 4 + 4 + 1 + 4;

/// The encoded size of one entry with this result: the kind byte, the
/// result's tag byte, and its body. It must match what
/// `effectser.encodeFile` writes (pinned by a test there).
pub fn entrySize(result: Effect.Result) usize {
    const body: usize = switch (result) {
        .fail => 1,
        .bytes, .string => |span| 4 + span.len,
        .value => |v| switch (v.tag) {
            .nil, .boolean => 1,
            .int, .float => 8,
            // Never logged (`effectser.checkResultShape`), and
            // `effectser.toWire` refuses them.
            .heap_ref, .row_view => 0,
        },
    };
    return 1 + 1 + body;
}

/// The log: entries in call order, plus the bytes their `bytes` results
/// point into. A VM's own, or the debug session's that its VMs share
/// (`Vm.shareEffectLog`, doc 86 §6.1).
pub const EffectLog = struct {
    entries: std.ArrayList(Effect) = .empty,
    /// Every `bytes` result's content, back to back, in entry order.
    bytes: std.ArrayList(u8) = .empty,
    /// What `effectser.encodeFile` would write for the log: the header
    /// plus every appended entry's `entrySize`. The recording cap
    /// (`Vm.effect_log_limit`, doc 65 §4.5) is charged against it. It is the
    /// log's, not a VM's, so every VM recording into a shared log counts
    /// against the one total, and a keyframe need not carry it.
    encoded: usize = file_header_size,
    /// Entries dropped from the front (`dropBefore`). A position in the log,
    /// such as a VM's cursor, counts from the first entry ever appended:
    /// entry `i` is `entries.items[i - base]`. Only a debug session's log
    /// is ever cut (doc 86 §6.3); nothing that encodes a log may see one.
    base: usize = 0,
    /// Bytes dropped from the front of `bytes`. A span's `start` counts
    /// from the first byte ever appended.
    byte_base: usize = 0,
    /// Doc 92 §5.5: the VM's package map, serialized into `EffectFile` so
    /// replay resolves `require()` without reading manifests or disk.
    pkg_map_owned: ?pkg_map.OwnedPackageMap = null,
    pkg_map: pkg_map.PackageMap = .{},
    /// Record-mode effect-log byte reservations per in-flight `aio` OpId
    /// (kept off the Lua heap so `Vm.aio_ops` records are identical across
    /// off/record/replay, doc 95 L6).
    aio_reserved: std.AutoHashMapUnmanaged(u64, usize) = .empty,

    pub fn deinit(self: *EffectLog, gpa: std.mem.Allocator) void {
        if (self.pkg_map_owned) |*pm| pm.deinit();
        self.aio_reserved.deinit(gpa);
        self.entries.deinit(gpa);
        self.bytes.deinit(gpa);
    }

    /// Replace the package map recorded with this log, updating `encoded` so
    /// the byte budget matches `effectser.encodeFile`.
    pub fn setPackageMap(self: *EffectLog, gpa: std.mem.Allocator, map: pkg_map.PackageMap) std.mem.Allocator.Error!void {
        const owned = try pkg_map.clone(gpa, map);
        self.adoptPackageMap(owned);
    }

    pub fn adoptPackageMap(self: *EffectLog, owned: pkg_map.OwnedPackageMap) void {
        const old_size = pkgMapSize(self.pkg_map);
        if (self.pkg_map_owned) |*old| old.deinit();
        self.pkg_map_owned = owned;
        self.pkg_map = self.pkg_map_owned.?.map;
        self.encoded = self.encoded - old_size + pkgMapSize(self.pkg_map);
    }

    /// One past the last position: entries ever appended.
    pub fn len(self: *const EffectLog) usize {
        return self.base + self.entries.items.len;
    }

    /// The entry at position `i`, which must not have been dropped.
    pub fn at(self: *const EffectLog, i: usize) Effect {
        return self.entries.items[i - self.base];
    }

    /// Drop every entry before position `upto`, and the bytes only they
    /// point into. Positions and spans of what is left do not change.
    /// Moves what remains to the front, so callers cut in large pieces. A
    /// list left under a quarter full gives the rest of its memory back, so
    /// a cut log does not keep its high-water mark (doc 86 §6.3).
    pub fn dropBefore(self: *EffectLog, gpa: std.mem.Allocator, upto: usize) void {
        std.debug.assert(upto >= self.base and upto <= self.len());
        const k = upto - self.base;
        if (k == 0) return;
        var dropped: usize = 0;
        for (self.entries.items[0..k]) |e| dropped += entrySize(e.result);
        // Bytes sit in entry order, so the first surviving span starts where
        // the dropped ones end; with none surviving, all of them go.
        var cut = self.bytes.items.len;
        for (self.entries.items[k..]) |e| switch (e.result) {
            .bytes, .string => |span| {
                cut = span.start - self.byte_base;
                break;
            },
            else => {},
        };
        self.entries.replaceRangeAssumeCapacity(0, k, &.{});
        self.bytes.replaceRangeAssumeCapacity(0, cut, &.{});
        if (self.entries.items.len < self.entries.capacity / 4) self.entries.shrinkAndFree(gpa, self.entries.items.len);
        if (self.bytes.items.len < self.bytes.capacity / 4) self.bytes.shrinkAndFree(gpa, self.bytes.items.len);
        self.base = upto;
        self.byte_base += cut;
        self.encoded -= dropped;
    }

    pub fn append(self: *EffectLog, gpa: std.mem.Allocator, e: Effect) std.mem.Allocator.Error!void {
        try self.entries.append(gpa, e);
        self.encoded += entrySize(e.result);
    }

    /// Append an entry whose result is `content` as bytes: the content is
    /// copied into the log.
    pub fn appendBytes(self: *EffectLog, gpa: std.mem.Allocator, kind: EffectKind, content: []const u8) std.mem.Allocator.Error!void {
        return self.appendSpan(gpa, kind, .bytes, content);
    }

    /// Append an entry whose result is the string `content`, copied into the
    /// log.
    pub fn appendString(self: *EffectLog, gpa: std.mem.Allocator, kind: EffectKind, content: []const u8) std.mem.Allocator.Error!void {
        return self.appendSpan(gpa, kind, .string, content);
    }

    /// Append a value result: a heap string as its bytes, a scalar as it is.
    /// No other heap value is ever an effect result.
    pub fn appendValue(self: *EffectLog, gpa: std.mem.Allocator, kind: EffectKind, v: Value) std.mem.Allocator.Error!void {
        if (v.isHeap()) return self.appendString(gpa, kind, string.String.fromHeader(v.asHeap()).bytes());
        return self.append(gpa, Effect.of(kind, v));
    }

    fn appendSpan(self: *EffectLog, gpa: std.mem.Allocator, kind: EffectKind, comptime tag: std.meta.Tag(Effect.Result), content: []const u8) std.mem.Allocator.Error!void {
        try self.entries.ensureUnusedCapacity(gpa, 1);
        const start = self.byte_base + self.bytes.items.len;
        try self.bytes.appendSlice(gpa, content);
        const result = @unionInit(Effect.Result, @tagName(tag), .{ .start = start, .len = content.len });
        self.entries.appendAssumeCapacity(.{ .kind = kind, .result = result });
        self.encoded += entrySize(result);
    }

    /// Doc 86 §9.6: append a `bytes` entry whose content the caller has
    /// already appended to `bytes` (a host record, encoded in place, so
    /// logging it allocates nothing but the lists' growth): the `n`
    /// bytes from local offset `start`.
    pub fn appendWritten(self: *EffectLog, gpa: std.mem.Allocator, kind: EffectKind, start: usize, n: usize) std.mem.Allocator.Error!void {
        std.debug.assert(start + n == self.bytes.items.len);
        const result: Effect.Result = .{ .bytes = .{ .start = self.byte_base + start, .len = n } };
        try self.entries.append(gpa, .{ .kind = kind, .result = result });
        self.encoded += entrySize(result);
    }

    /// The memory the entries hold: each entry and its content, not the
    /// lists' spare capacity. What a debug session's log share of the
    /// history budget is measured in (doc 86 §6.3); `encoded` is the size
    /// of the file, a different thing (a small host record takes far more
    /// memory than it encodes to).
    pub fn held(self: *const EffectLog) usize {
        return self.entries.items.len * @sizeOf(Effect) + self.bytes.items.len;
    }

    /// The content of a `string` or `bytes` result.
    pub fn bytesOf(self: *const EffectLog, span: ByteSpan) []const u8 {
        return self.bytes.items[span.start - self.byte_base ..][0..span.len];
    }
};

const testing = std.testing;

test "EffectLog keeps bytes results apart from the caller's buffer" {
    var log: EffectLog = .{};
    defer log.deinit(testing.allocator);
    var buf = [_]u8{ 0, 1, 2, 0xff };
    try log.append(testing.allocator, Effect.of(.clock, Value.int(7)));
    try log.appendBytes(testing.allocator, .file_read_op, &buf);
    try log.appendBytes(testing.allocator, .file_read_op, "xy");
    buf[0] = 9;
    try testing.expectEqual(@as(usize, 3), log.len());
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 0xff }, log.bytesOf(log.entries.items[1].result.bytes));
    try testing.expectEqualSlices(u8, "xy", log.bytesOf(log.entries.items[2].result.bytes));
}

test "EffectLog.dropBefore keeps positions and spans of what is left" {
    var log: EffectLog = .{};
    defer log.deinit(testing.allocator);
    try log.append(testing.allocator, Effect.of(.clock, Value.int(1)));
    try log.appendBytes(testing.allocator, .file_read_op, "abc");
    try log.append(testing.allocator, Effect.of(.clock, Value.int(2)));
    try log.appendBytes(testing.allocator, .file_read_op, "de");
    try log.appendString(testing.allocator, .getenv, "xyz");
    const total = log.encoded;

    log.dropBefore(testing.allocator, 2);
    try testing.expectEqual(@as(usize, 5), log.len());
    try testing.expectEqual(@as(usize, 3), log.entries.items.len);
    try testing.expectEqual(@as(i64, 2), log.at(2).result.value.asInt());
    try testing.expectEqualStrings("de", log.bytesOf(log.at(3).result.bytes));
    try testing.expectEqualStrings("xyz", log.bytesOf(log.at(4).result.string));
    try testing.expectEqualStrings("dexyz", log.bytes.items);
    try testing.expect(log.encoded < total);

    // Appending after a cut continues the absolute numbering.
    try log.appendBytes(testing.allocator, .file_read_op, "q");
    try testing.expectEqual(@as(usize, 6), log.len());
    try testing.expectEqualStrings("q", log.bytesOf(log.at(5).result.bytes));

    // Dropping what holds no bytes, then everything.
    log.dropBefore(testing.allocator, 3);
    try testing.expectEqualStrings("de", log.bytesOf(log.at(3).result.bytes));
    log.dropBefore(testing.allocator, 6);
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);
    try testing.expectEqual(@as(usize, 0), log.bytes.items.len);
    // Nothing left, so nothing kept.
    try testing.expectEqual(@as(usize, 0), log.entries.capacity);
    try testing.expectEqual(@as(usize, 0), log.bytes.capacity);
    try testing.expectEqual(@as(usize, 6), log.len());
    try testing.expectEqual(file_header_size, log.encoded);
    try log.appendBytes(testing.allocator, .file_read_op, "z");
    try testing.expectEqualStrings("z", log.bytesOf(log.at(6).result.bytes));
}
