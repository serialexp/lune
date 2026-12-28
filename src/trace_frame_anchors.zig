//! Doc 89 §6.19 E1: the framed anchors of a VM, the entry states of side
//! traces that start inside inlined frames. A framed anchor's `AnchorKey.pc`
//! carries an index into this table (`trace_code.framedAnchorPc`), so two
//! exits that leave the same root proto in the same frames at the same leaf
//! pc share their children, and any other two never do.
//!
//! Indices are handed out in the order exits get hot, a pure function of the
//! receipts, and never reused: counters and gates keyed by a retired trace's
//! anchor cannot come to mean another place.

const std = @import("std");
const trace_code = @import("trace_code.zig");
const EntryFrames = @import("trace_snapshot.zig").EntryFrames;

pub const FrameAnchor = struct {
    /// Runs that ended at this anchor with every child refusing its entry,
    /// since the last recording request here (§6.19 E7).
    refusals: u8 = 0,
};

pub const FrameAnchors = struct {
    const Key = struct { root_proto_id: u32, frames: EntryFrames };

    const Context = struct {
        pub fn hash(_: Context, k: Key) u32 {
            var h: std.hash.Wyhash = .init(k.root_proto_id);
            k.frames.hashInto(&h);
            return @truncate(h.final());
        }

        pub fn eql(_: Context, a: Key, b: Key, _: usize) bool {
            return a.root_proto_id == b.root_proto_id and a.frames.eql(&b.frames);
        }
    };

    map: std.array_hash_map.Custom(Key, FrameAnchor, Context, true) = .empty,
    /// Exits that gave up because the table was full (or out of memory).
    refused: u64 = 0,

    pub fn deinit(self: *FrameAnchors, gpa: std.mem.Allocator) void {
        self.map.deinit(gpa);
    }

    /// The anchor pc of entry state `frames` in root proto `root_proto_id`,
    /// or null when the table is full.
    pub fn intern(self: *FrameAnchors, gpa: std.mem.Allocator, root_proto_id: u32, frames: *const EntryFrames) ?u32 {
        const key: Key = .{ .root_proto_id = root_proto_id, .frames = frames.* };
        if (self.map.getIndex(key)) |i| return trace_code.framedAnchorPc(@intCast(i));
        if (self.map.count() >= trace_code.MAX_FRAME_ANCHORS) {
            self.refused +|= 1;
            return null;
        }
        const i = self.map.count();
        self.map.put(gpa, key, .{}) catch {
            self.refused +|= 1;
            return null;
        };
        return trace_code.framedAnchorPc(@intCast(i));
    }

    /// The anchor pc `intern` gave this entry state, if it ever did.
    pub fn find(self: *const FrameAnchors, root_proto_id: u32, frames: *const EntryFrames) ?u32 {
        const i = self.map.getIndex(.{ .root_proto_id = root_proto_id, .frames = frames.* }) orelse return null;
        return trace_code.framedAnchorPc(@intCast(i));
    }

    /// The entry state framed anchor `pc` names. Valid until the next
    /// `intern`.
    pub fn framesOf(self: *const FrameAnchors, pc: u32) *const EntryFrames {
        return &self.map.keys()[trace_code.frameAnchorIndex(pc)].frames;
    }

    /// The proto of the root frame `pc`'s frames stand over.
    pub fn rootProtoOf(self: *const FrameAnchors, pc: u32) u32 {
        return self.map.keys()[trace_code.frameAnchorIndex(pc)].root_proto_id;
    }

    pub fn stateOf(self: *FrameAnchors, pc: u32) *FrameAnchor {
        return &self.map.values()[trace_code.frameAnchorIndex(pc)];
    }
};

test "doc 89 §6.19 E1: an entry state has one framed anchor, and every part of it counts" {
    const testing = std.testing;
    const FrameRecord = @import("trace_snapshot.zig").FrameRecord;
    var t: FrameAnchors = .{};
    defer t.deinit(testing.allocator);

    var base: EntryFrames = .{ .leaf_pc = 7, .len = 2 };
    base.buf[0] = .{ .proto_id = 3, .proto = null, .base_off = 10, .caller_pc = 5, .closure = 0, .ret_dest = 1, .ret_count = 1, .protect = .none, .cont = .none, .phase = 0 };
    base.buf[1] = .{ .proto_id = 4, .proto = null, .base_off = 20, .caller_pc = 6, .closure = 0, .ret_dest = 2, .ret_count = 1, .protect = .none, .cont = .none, .phase = 0 };
    const first = t.intern(testing.allocator, 1, &base).?;
    try testing.expectEqual(trace_code.framedAnchorPc(0), first);

    // The closure belongs to one run, not to the anchor.
    var other_run = base;
    other_run.buf[1].closure = 9;
    try testing.expectEqual(first, t.intern(testing.allocator, 1, &other_run).?);

    var expected: u32 = 1;
    const next = struct {
        fn of(tab: *FrameAnchors, want: *u32, root: u32, f: EntryFrames) !void {
            try testing.expectEqual(trace_code.framedAnchorPc(want.*), tab.intern(testing.allocator, root, &f).?);
            want.* += 1;
        }
    }.of;
    try next(&t, &expected, 2, base);
    var v = base;
    v.leaf_pc = 8;
    try next(&t, &expected, 1, v);
    v = base;
    v.len = 1;
    try next(&t, &expected, 1, v);
    inline for (.{ "proto_id", "base_off", "caller_pc", "ret_dest", "ret_count", "phase" }) |name| {
        v = base;
        const field = &@field(v.buf[0], name);
        field.* += 1;
        try next(&t, &expected, 1, v);
    }
    comptime std.debug.assert(@typeInfo(FrameRecord).@"struct".field_names.len == 10);
    try testing.expectEqual(first, t.intern(testing.allocator, 1, &base).?);
    try testing.expectEqual(first, t.find(1, &base).?);
    try testing.expectEqual(null, t.find(9, &base));
    try testing.expectEqual(expected, t.map.count());
    try testing.expectEqual(@as(u32, 7), t.framesOf(first).leaf_pc);
}
