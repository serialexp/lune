//! Program-visible compact `bytes` heap object (doc 94, Option A).
//!
//! Owns one contiguous, fixed-length `[]u8` allocation (exact byte length, no
//! presence bitmap, no slot-0 hole). Mutable in place (`b[i] = v`, `b:fill`,
//! `b:copy`, `b:pack_into`), content-compared by `==`, refused as a table key
//! on write (Q4=B), and byte-charged against GC pacing (`gc.stringUnits`).
//!
//! Pure Zig, zero `std.Io`/OS use — wasm32-freestanding clean (Rule Z-2).

const std = @import("std");
const object = @import("object.zig");
const value = @import("value.zig");
const byte_ops = @import("bytes.zig");

const GcHeader = object.GcHeader;
const Value = value.Value;

/// Interrupt poll granularity for multi-megabyte native operations on `bytes`
/// (doc 94 §2.5): zero overhead below 1 MiB, millisecond Ctrl-C response on
/// 100 MB+ inputs.
pub const interrupt_chunk_bytes: usize = 1024 * 1024;

/// FIPS 180-4 SHA-256 maximum message length: 2^64 - 1 bits = 2^61 - 1 bytes.
/// Bounding `Sha256.total_len` to this value prevents both u64 byte-count
/// overflow in `std.crypto.hash.sha2.Sha256.update` and silent 64-bit
/// bit-length truncation in `final()`.
pub const max_sha256_bytes: u64 = (@as(u64, 1) << 61) - 1;

pub const Bytes = struct {
    header: GcHeader,
    len: usize,
    /// Exact `len`-byte allocation owned by the heap allocator; null iff `len == 0`.
    data: ?[*]u8,

    /// Raw allocation of an uninitialized `len`-byte buffer — caller must fill
    /// all `len` bytes before exposing the object. GC-linking is `Heap`'s job.
    pub fn createUninit(gpa: std.mem.Allocator, len: usize) std.mem.Allocator.Error!*Bytes {
        const self = try gpa.create(Bytes);
        errdefer gpa.destroy(self);
        const data: ?[*]u8 = if (len == 0) null else (try gpa.alloc(u8, len)).ptr;
        self.* = .{
            .header = GcHeader.init(.bytes),
            .len = len,
            .data = data,
        };
        return self;
    }

    pub fn createFilled(gpa: std.mem.Allocator, len: usize, fill: u8) std.mem.Allocator.Error!*Bytes {
        const self = try createUninit(gpa, len);
        if (len != 0) @memset(self.mutBytes(), fill);
        return self;
    }

    pub fn createCopy(gpa: std.mem.Allocator, src: []const u8) std.mem.Allocator.Error!*Bytes {
        const self = try createUninit(gpa, src.len);
        if (src.len != 0) @memcpy(self.mutBytes(), src);
        return self;
    }

    pub fn destroy(self: *Bytes, gpa: std.mem.Allocator) void {
        if (self.data) |p| gpa.free(p[0..self.len]);
        gpa.destroy(self);
    }

    pub inline fn fromHeader(h: *GcHeader) *Bytes {
        std.debug.assert(h.type == .bytes);
        return @alignCast(@fieldParentPtr("header", h));
    }

    pub inline fn bytes(self: *const Bytes) []const u8 {
        return if (self.data) |p| p[0..self.len] else &.{};
    }

    pub inline fn mutBytes(self: *Bytes) []u8 {
        return if (self.data) |p| p[0..self.len] else &.{};
    }

    pub inline fn asBytes(v: Value) ?*Bytes {
        if (v.isHeap() and v.heapType() == .bytes) return fromHeader(v.asHeap());
        return null;
    }
};

/// Program-visible incremental SHA-256 hasher (`type(h) == "userdata"`,
/// `__name = "SHA256"`, doc 94 §6). Wraps `std.crypto.hash.sha2.Sha256` directly
/// (105 bytes of plain deterministic state, zero extra heap allocations).
/// `state.buf` tail bytes are always zeroed on init/restore so no uninitialized
/// memory exists inside the object.
pub const Sha256Obj = struct {
    header: GcHeader,
    state: std.crypto.hash.sha2.Sha256,

    pub fn create(gpa: std.mem.Allocator) std.mem.Allocator.Error!*Sha256Obj {
        const self = try gpa.create(Sha256Obj);
        var state = std.crypto.hash.sha2.Sha256.init(.{});
        @memset(&state.buf, 0);
        self.* = .{
            .header = GcHeader.init(.sha256),
            .state = state,
        };
        return self;
    }

    pub fn createFromState(gpa: std.mem.Allocator, src: *const std.crypto.hash.sha2.Sha256) std.mem.Allocator.Error!*Sha256Obj {
        const self = try gpa.create(Sha256Obj);
        var state = src.*;
        if (state.buf_len < state.buf.len) {
            @memset(state.buf[state.buf_len..], 0);
        }
        self.* = .{
            .header = GcHeader.init(.sha256),
            .state = state,
        };
        return self;
    }

    pub fn destroy(self: *Sha256Obj, gpa: std.mem.Allocator) void {
        gpa.destroy(self);
    }

    pub inline fn fromHeader(h: *GcHeader) *Sha256Obj {
        std.debug.assert(h.type == .sha256);
        return @alignCast(@fieldParentPtr("header", h));
    }

    pub inline fn asSha256(v: Value) ?*Sha256Obj {
        if (v.isHeap() and v.heapType() == .sha256) return fromHeader(v.asHeap());
        return null;
    }
};

/// Content equality over two byte slices using fast SIMD `bytes.eql`, polling
/// `interruptPending` every `interrupt_chunk_bytes` so a 100 MB+ `a == b`
/// honours Ctrl-C without slowing down small buffers.
pub fn eqlInterruptible(heap: anytype, a: []const u8, b: []const u8) error{Interrupted}!bool {
    if (a.len != b.len) return false;
    if (a.len <= interrupt_chunk_bytes) return byte_ops.eql(a, b);
    var off: usize = 0;
    while (off < a.len) {
        if (heap.interruptPending()) return error.Interrupted;
        const end = @min(off + interrupt_chunk_bytes, a.len);
        if (!byte_ops.eql(a[off..end], b[off..end])) return false;
        off = end;
    }
    return true;
}

test "Bytes create, mutate, slice, destroy without leaking" {
    const gpa = std.testing.allocator;
    const empty = try Bytes.createFilled(gpa, 0, 0xaa);
    defer empty.destroy(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectEqual(@as(?[*]u8, null), empty.data);
    try std.testing.expectEqualSlices(u8, &.{}, empty.bytes());

    const b = try Bytes.createCopy(gpa, "hello");
    defer b.destroy(gpa);
    try std.testing.expectEqual(@as(usize, 5), b.len);
    try std.testing.expectEqualStrings("hello", b.bytes());
    b.mutBytes()[0] = 'H';
    try std.testing.expectEqualStrings("Hello", b.bytes());
}
