//! Doc 98. A certificate is a set of reachable, unchanged hash parts.
//! Its leaf union stays at the tail of the ordinary allocation list, so
//! capture, debugging and teardown still see exactly the same objects.
const std = @import("std");
const Heap = @import("gc.zig").Heap;
const Header = @import("object.zig").GcHeader;
const String = @import("string.zig").String;
const Table = @import("table.zig").Table;

pub const Generation = struct {
    pending: bool = false,
    rebuilding: bool = false,
    tables: usize = 0,
    reached: usize = 0,
    first: ?*Header = null,
    objects: usize = 0,
    strings: usize = 0,
    image: []?*String = &.{},
    valid: bool = false,

    pub fn deinit(self: *Generation, gpa: std.mem.Allocator) void {
        gpa.free(self.image);
    }

    /// Never grant on contents alone: only fresh registry tables, and on
    /// rebuild only candidates that did not pass through a hash writer.
    fn eligible(t: *Table, verify: bool) bool {
        if (t.hash.live == 0 or t.hash.capacity() > 512) return false;
        var it = t.hash.iterator();
        while (it.next()) |entry| {
            if (!entry.key.isHeap() or entry.key.heapType() != .string) return false;
            if (verify and !entry.key.asHeap().flags.witnessed) return false;
            const v = entry.value_ptr.*;
            if (v.isRowView()) return false;
            if (!v.isHeap()) continue;
            if (v.heapType() != .native or !v.asHeap().flags.registry) return false;
            if (verify and !v.asHeap().flags.witnessed) return false;
        }
        return true;
    }

    pub fn skip(self: *Generation, t: *Table) bool {
        if (!t.header.flags.clean_hash or self.tables == 0) return false;
        if (std.debug.runtime_safety) std.debug.assert(eligible(t, true));
        self.reached += 1;
        return true;
    }

    /// Called after saved stacks and before any weak processing. All old
    /// marks must be forgotten, including young aliases to a former leaf.
    pub fn restart(self: *Generation, heap: *Heap) bool {
        if (self.reached == self.tables) {
            self.reached = 0;
            return false;
        }
        var obj = heap.objects;
        while (obj) |h| : (obj = h.next) {
            h.color = .white;
            h.flags.witnessed = false;
        }
        self.* = .{ .rebuilding = true, .image = self.image };
        return true;
    }

    pub fn certify(self: *Generation, heap: *Heap) void {
        self.pending = false;
        self.rebuilding = false;
        var obj = heap.objects;
        while (obj) |h| : (obj = h.next) {
            if (h.type != .table or !(h.flags.registry or h.flags.clean_hash)) continue;
            h.flags.registry = false;
            const t = Table.fromHeader(h);
            h.flags.clean_hash = heap.id_index == null and eligible(t, false);
            if (!h.flags.clean_hash) continue;
            self.tables += 1;
            var it = t.hash.iterator();
            while (it.next()) |entry| {
                entry.key.asHeap().flags.witnessed = true;
                const v = entry.value_ptr.*;
                if (v.isHeap()) v.asHeap().flags.witnessed = true;
            }
        }
        if (self.tables == 0) return;
        var slot = &heap.objects;
        while (slot.*) |h| {
            if (!h.flags.witnessed) {
                slot = &h.next;
                continue;
            }
            slot.* = h.next;
            h.next = self.first;
            self.first = h;
            h.color = .black;
            self.objects += 1;
            if (h.type == .string) self.strings += 1;
        }
        slot.* = self.first;
    }

    /// Re-thread from scratch, suffix first. Ordinary insertion prepends,
    /// so only resize and chain promotion can invalidate the captured tails.
    pub fn capture(self: *Generation, heap: *Heap) void {
        if (self.first == null or heap.strtab_any_dense or heap.strtab.len > 4096) return;
        if (self.image.len != heap.strtab.len) {
            heap.gpa.free(self.image);
            self.image = &.{};
            self.image = heap.gpa.alloc(?*String, heap.strtab.len) catch return;
        }
        @memset(self.image, null);
        var obj = self.first;
        while (obj) |h| : (obj = h.next) if (h.type == .string) link(self.image, String.fromHeader(h));
        @memcpy(heap.strtab, self.image);
        obj = heap.objects;
        while (obj != self.first) : (obj = obj.?.next) {
            if (obj.?.type == .string) link(heap.strtab, String.fromHeader(obj.?));
        }
        self.valid = true;
    }

    fn link(heads: []?*String, s: *String) void {
        const idx = @as(usize, @truncate(s.hash)) & (heads.len - 1);
        s.next_intern = heads[idx];
        heads[idx] = s;
    }
};
