//! Doc 86 §9.6: a scratch VM's index from object id (`GcHeader.id`) to the
//! object. A replay performs host records, which name heap values by id
//! (`hostrec.zig`), so the replay has to find an object by its id.
//!
//! - A restore seeds the index with the id map it builds anyway
//!   (`keyframeser.restoreIntoIndexed`), which costs about 16 bytes per
//!   restored object.
//! - An object allocated later is found by a walk of the heap's sweep list
//!   from its head, the newest object, back to where the last walk stopped
//!   (`mark`). Every object older than the mark is in the index or freed.
//! - A sweep removes the ids it frees (`Heap.sweep` calls `forget`), so the
//!   index is never rebuilt and a freed object is never resolved. An id the
//!   index cannot find is a divergence: the live run handed the host no
//!   such object at this point.
//!
//! Only scratch VMs carry one (`Heap.id_index`); the live VM pays one test
//! per collection.

const std = @import("std");
const gc = @import("gc.zig");
const object = @import("object.zig");

const GcHeader = object.GcHeader;

pub const IdIndex = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(u32, *GcHeader) = .empty,
    /// The newest object the index has seen: a walk stops here. Null when
    /// the walk covers the whole list.
    mark: ?*GcHeader = null,
    /// Objects the walks have visited, for the tests and the history's
    /// statistics (doc 86 "how often the id index misses").
    walked: u64 = 0,

    pub fn deinit(self: *IdIndex) void {
        self.map.deinit(self.gpa);
        self.* = undefined;
    }

    /// Take over a restore's id map (allocated from `self.gpa`), which
    /// holds every object the restore linked, then index what the restore
    /// allocated after them (normally nothing: a recompile reuses the
    /// restored strings). The map is the index's even on a failure, which
    /// frees it and leaves the index empty.
    pub fn adopt(self: *IdIndex, map: std.AutoHashMapUnmanaged(u32, *GcHeader), heap: *const gc.Heap) std.mem.Allocator.Error!void {
        std.debug.assert(self.map.count() == 0 and self.mark == null);
        self.map = map;
        errdefer {
            self.map.deinit(self.gpa);
            self.map = .empty;
        }
        var it = heap.objects;
        while (it) |h| : (it = h.next) {
            if (self.map.get(h.id) == h) break;
            try self.map.put(self.gpa, h.id, h);
        }
        self.mark = heap.objects;
    }

    /// The live object with id `id`, or null if there is none.
    pub fn resolve(self: *IdIndex, heap: *const gc.Heap, id: u32) std.mem.Allocator.Error!?*GcHeader {
        if (self.map.get(id)) |h| return h;
        try self.catchUp(heap);
        return self.map.get(id);
    }

    /// Index every object allocated since the last walk.
    fn catchUp(self: *IdIndex, heap: *const gc.Heap) std.mem.Allocator.Error!void {
        var it = heap.objects;
        while (it) |h| : (it = h.next) {
            if (h == self.mark) break;
            try self.map.put(self.gpa, h.id, h);
            self.walked += 1;
        }
        self.mark = heap.objects;
    }

    /// `h` is being freed (`Heap.sweep`, before it is destroyed). Its entry
    /// goes, if the index holds it; if it is the mark, the mark moves to
    /// the next older object, which every walk has also passed.
    pub fn forget(self: *IdIndex, h: *GcHeader) void {
        if (self.map.get(h.id) == h) _ = self.map.remove(h.id);
        if (self.mark == h) self.mark = h.next;
    }
};

const testing = std.testing;

fn collect(heap: *gc.Heap, roots: []const *GcHeader) !void {
    try heap.beginCollect();
    for (roots) |r| heap.markHeader(r);
    heap.traceAll();
    heap.sweep();
}

test "doc 86 §9.6: an id index seeded from a restore's map resolves without a walk, and adopts what came after the map" {
    const gpa = testing.allocator;
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();
    const a = try heap.newTable();
    const b = try heap.newTable();
    var map: std.AutoHashMapUnmanaged(u32, *GcHeader) = .empty;
    try map.put(gpa, a.header.id, &a.header);
    try map.put(gpa, b.header.id, &b.header);
    // Allocated by the restore after it linked the mapped objects.
    const c = try heap.newTable();

    var ix: IdIndex = .{ .gpa = gpa };
    defer ix.deinit();
    try ix.adopt(map, &heap);
    try testing.expectEqual(@as(?*GcHeader, &a.header), try ix.resolve(&heap, a.header.id));
    try testing.expectEqual(@as(?*GcHeader, &b.header), try ix.resolve(&heap, b.header.id));
    try testing.expectEqual(@as(?*GcHeader, &c.header), try ix.resolve(&heap, c.header.id));
    try testing.expectEqual(@as(u64, 0), ix.walked);
}

test "doc 86 §9.6: an id index finds a new object by walking only the objects allocated since its last walk" {
    const gpa = testing.allocator;
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();
    const a = try heap.newTable();
    var ix: IdIndex = .{ .gpa = gpa };
    defer ix.deinit();
    try ix.adopt(.empty, &heap);

    const d = try heap.newTable();
    const e = try heap.newTable();
    try testing.expectEqual(@as(?*GcHeader, &e.header), try ix.resolve(&heap, e.header.id));
    try testing.expectEqual(@as(u64, 2), ix.walked);
    // Both are indexed now: no second walk.
    try testing.expectEqual(@as(?*GcHeader, &d.header), try ix.resolve(&heap, d.header.id));
    try testing.expectEqual(@as(?*GcHeader, &a.header), try ix.resolve(&heap, a.header.id));
    try testing.expectEqual(@as(u64, 2), ix.walked);
    // An id no object has: nothing new to walk, and not found.
    try testing.expectEqual(@as(?*GcHeader, null), try ix.resolve(&heap, heap.next_obj_id + 100));
    try testing.expectEqual(@as(u64, 2), ix.walked);
}

test "doc 86 §9.6: a sweep removes the ids it frees from the index and moves the mark past them" {
    const gpa = testing.allocator;
    var heap = gc.Heap.init(gpa);
    defer heap.deinit();
    const a = try heap.newTable();
    const b = try heap.newTable();
    var ix: IdIndex = .{ .gpa = gpa };
    defer ix.deinit();
    try ix.adopt(.empty, &heap);
    heap.id_index = &ix;
    const c = try heap.newTable();
    const d = try heap.newTable();
    // Walks c and d; the mark is d, the newest.
    try testing.expectEqual(@as(?*GcHeader, &c.header), try ix.resolve(&heap, c.header.id));
    try testing.expectEqual(@as(u64, 2), ix.walked);
    const b_id = b.header.id;
    const d_id = d.header.id;

    // Frees b and d (the mark), keeps a and c.
    try collect(&heap, &.{ &a.header, &c.header });
    try testing.expectEqual(@as(u32, 2), ix.map.count());
    try testing.expectEqual(@as(?*GcHeader, &c.header), ix.mark);
    try testing.expectEqual(@as(?*GcHeader, null), try ix.resolve(&heap, b_id));
    try testing.expectEqual(@as(?*GcHeader, null), try ix.resolve(&heap, d_id));
    try testing.expectEqual(@as(u64, 2), ix.walked);

    // A new object costs a walk of one: the mark survived the sweep.
    const f = try heap.newTable();
    try testing.expectEqual(@as(?*GcHeader, &f.header), try ix.resolve(&heap, f.header.id));
    try testing.expectEqual(@as(u64, 3), ix.walked);
    try testing.expectEqual(@as(?*GcHeader, &a.header), try ix.resolve(&heap, a.header.id));

    // Everything freed: the mark falls off the end of the list.
    try collect(&heap, &.{});
    try testing.expectEqual(@as(u32, 0), ix.map.count());
    try testing.expectEqual(@as(?*GcHeader, null), ix.mark);
    heap.id_index = null;
}
