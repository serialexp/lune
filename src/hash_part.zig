//! The owned hash part (doc 49) — mahina's replacement for the
//! `std.HashMapUnmanaged` that used to back `Table.hash`.
//!
//! Why it exists: the tracing JIT's HREFK lowering (doc 49) must read the hash
//! part's nodes/mask inline from native code. The std map keeps keys, values,
//! and capacity behind a **private `Header` decl** with unspecified field
//! order — unreachable for `@offsetOf` and a churn hazard (Rule Z-1). This map
//! is `extern`-layout end to end: every offset the JIT needs is a comptime
//! fact of our own types.
//!
//! Shape (LuaJIT `lj_tab.c` heritage, adapted to open addressing):
//! - **Interleaved nodes** `{key, value}` (32 B) in one power-of-2 array — a
//!   field access touches one cacheline, not the std map's SoA two-to-three.
//! - **Linear probing**, `idx = hash & mask`, step 1. No metadata/fingerprint
//!   array in v1 (doc 49 P1b measures that choice).
//! - **Lua-style deletion**: removing a key nils the *value* and keeps the
//!   node until the next rehash squeezes it. Free ⇔ nil KEY; dead ⇔ live key
//!   tag + nil VALUE. Delete/reinsert of the same key resurrects the same
//!   slot, which is what keeps HREFK slot pins stable through
//!   `t.x = nil; t.x = 1.5` churn.
//! - **Dead heap keys hold no pointer**: on removal the key payload is
//!   zeroed; the stable `GcHeader.id` stays in `key_id` and the tag is
//!   preserved (doc 62 §3.2). GC marks live nodes only; a deleted key's object graph is
//!   collectable immediately and a later probe can never dereference a stale
//!   pointer. Dead-node key storage is internal — it is never exposed through
//!   the logical API as a `Value`.
//!
//! Determinism: the layout is a pure function of the deterministic `keyHash`
//! (heap keys hash by stable id, never address) and the guest's
//! insertion/deletion history — identical in all 8 modes and across
//! independent runs. Keyframe restore reconstructs the map logically
//! (insertion order), so physical layout may differ across the restore
//! boundary; that divergence is declared permissible (doc 49 §Determinism).
//!
//! Allocator-injected (Rule Z-4): every growing operation takes a `gpa`; the
//! struct never caches one.

const std = @import("std");
const value = @import("value.zig");
const Value = value.Value;

/// Deterministic key hash — moved here from `table.ValueContext` (doc 49);
/// `ValueContext.hash` now delegates to this. A heap key hashes its id with
/// one multiply (`heapHash`), any other key gets a fixed-width
/// splitmix64-style avalanche over `(tag, payload)` (`mixHash`): the key is
/// always 1 tag byte + 8 payload bytes, so there is nothing to *stream* (the
/// old per-lookup `Wyhash.final` was ~45–57% of table-heavy benchmark
/// runtime).
///
/// Determinism: a pure function of `(tag, payload)`, identical in all 8 modes
/// and on replay. Heap keys hash by their stable, deterministic object `id`,
/// NOT `payload.bits` (an ASLR-dependent address) — consistent with
/// `Value.eql`: equal heap keys are the same interned object, same id.
/// Distribution quality is a performance concern only, never correctness
/// (the probe still compares the full identity: `Ident.matches`).
pub fn keyHash(v: Value) u64 {
    return if (v.isHeap()) heapHash(v.asHeap().id) else mixHash(v.tag, v.payload.bits);
}

/// A heap key's hash. The id is a u32, so one multiply carries every id bit
/// into the product's high half, and rotating that half down makes it the
/// slot bits. A field lookup pays this for every string key; the avalanche
/// `mixHash` does cost it 10 more instructions.
inline fn heapHash(id: u64) u64 {
    return std.math.rotr(u64, id *% 0x9E3779B97F4A7C15, 32);
}

/// A scalar (non-heap) key's hash.
fn mixHash(tag: value.Tag, payload: u64) u64 {
    var x = payload ^ (@as(u64, @intFromEnum(tag)) *% 0x9E3779B97F4A7C15);
    x = (x ^ (x >> 30)) *% 0xBF58476D1CE4E5B9;
    x = (x ^ (x >> 27)) *% 0x94D049BB133111EB;
    return x ^ (x >> 31);
}

/// One slot: key + value, interleaved so a field access reads one cacheline.
/// A nil key tag means FREE regardless of order bytes, so
/// a fresh array is a single `@memset`.
///
/// The key is stored as a `Value`'s tag and payload, with the key's identity
/// in the bytes a `Value` leaves as padding. A heap key's identity is its
/// `GcHeader.id`, the same identity `Value.eql` compares. Keeping it in the
/// node lets a probe match keys without loading the key object's header:
/// one header load per lookup (the key being looked up) instead of two per
/// probed slot.
pub const Node = extern struct {
    key_tag: value.Tag,
    order_slot: u8 = 0,
    order_pos: u8 = 0,
    _pad: u8 = 0,
    /// Heap keys: `GcHeader.id`, live or dead. Scalar keys: 0.
    key_id: u32,
    /// Live heap keys: the object pointer (GC marks through it). Dead heap
    /// keys: 0, so a dead node holds no pointer. Scalar keys: the raw bits.
    key_payload: value.Payload,
    value: Value,

    /// The key as a `Value`. Live nodes only: a dead heap key has no pointer.
    pub fn key(n: *const Node) Value {
        return .{ .tag = n.key_tag, .payload = n.key_payload };
    }

    fn isFree(n: *const Node) bool {
        return n.key_tag == .nil;
    }

    fn setKey(n: *Node, k: Value, ident: Ident) void {
        n.key_tag = k.tag;
        n.key_id = ident.id;
        n.key_payload = k.payload;
    }

    /// The `keyHash` of this node's key, from the stored identity (no header
    /// load).
    fn hash(n: *const Node) u64 {
        return if (n.key_tag == .heap_ref) heapHash(n.key_id) else mixHash(n.key_tag, n.key_payload.bits);
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 32);
    std.debug.assert(@offsetOf(Node, "key_tag") == @offsetOf(Value, "tag"));
    std.debug.assert(@offsetOf(Node, "key_id") == 4);
    std.debug.assert(@offsetOf(Node, "key_payload") == @offsetOf(Value, "payload"));
    std.debug.assert(@offsetOf(Node, "value") == 16);
    // The all-zero-bytes-is-free invariant: nil is tag ordinal 0.
    std.debug.assert(@intFromEnum(value.Tag.nil) == 0);
}

/// A key's identity as a probe compares it, computed once per lookup: the
/// tag plus the stable id (heap keys) or the raw payload bits (scalars).
/// Equal identity is exactly `Value.eql` for the keys a hash part holds:
/// heap keys compare by id in both; integral floats are normalized to ints
/// and NaN is never a key (`Table.set` / `normalizeKey`), so equal numbers
/// have equal bits.
const Ident = struct {
    tag: value.Tag,
    id: u32,
    bits: u64,

    fn of(k: Value) Ident {
        std.debug.assert(k.tag != .row_view);
        if (k.isHeap()) return .{ .tag = k.tag, .id = k.asHeap().id, .bits = 0 };
        return .{ .tag = k.tag, .id = 0, .bits = k.payload.bits };
    }

    /// Does the (non-free) node's key have this identity? Live or dead.
    inline fn matches(self: Ident, n: *const Node) bool {
        if (n.key_tag != self.tag) return false;
        return if (self.tag == .heap_ref) n.key_id == self.id else n.key_payload.bits == self.bits;
    }

    fn hash(self: Ident) u64 {
        return if (self.tag == .heap_ref) heapHash(self.id) else mixHash(self.tag, self.bits);
    }
};

/// Small maps use two independent bytes in the key word's padding. The
/// forward byte of nodes[i] names the slot at insertion position i; the
/// inverse byte of nodes[slot] gives that key's position. Never overwrite
/// the forward byte when setting a key, even in an otherwise free slot.
pub const inline_capacity = 128;
pub const hole = 0xffffffff;

/// The alignment of the node array: 32, so a 32-byte node never straddles a
/// 64-byte cacheline.
pub const node_align: std.mem.Alignment = .@"32";

pub const HashPart = extern struct {
    /// Single allocation, `capacity` (= `mask + 1`, power of 2) nodes,
    /// 32-aligned. `null` ⇔ the map has never held an entry (mask 0).
    nodes: ?[*]align(32) Node = null,
    /// capacity − 1; 0 when `nodes == null`. The JIT's hrefk mask guard reads
    /// this field (`cmp dword [tbl + HASH_MASK_OFF], K`).
    mask: u32 = 0,
    /// Entries with a live (non-nil) value — the `count()` answer, and the
    /// field `guard_hash`/`guard_absent` native sequences compare
    /// (`ArrLayout.hash_size` points here).
    live: u32 = 0,
    /// Occupied slots: live + dead. Drives the load test.
    used: u32 = 0,
    /// Slots in insertion order, followed by inverse positions. Small maps
    /// use node padding instead. No pointers to keys, no per-walk allocation.
    order: ?[*]u32 = null,
    iter_len: u32 = 0,
    iter_pos: u32 = hole,

    fn blockLen(cap: usize) usize {
        return if (cap <= inline_capacity) cap else cap + cap / 4;
    }

    inline fn slotAt(self: *const HashPart, pos: u32) u32 {
        if (self.order) |slots| return slots[pos];
        const idx = self.nodes.?[pos].order_slot;
        return if (idx == 0xff) hole else idx;
    }

    inline fn position(self: *const HashPart, idx: u32) u32 {
        return if (self.order) |slots| slots[self.mask + 1 + idx] else self.nodes.?[idx].order_pos;
    }

    inline fn record(self: *HashPart, pos: u32, idx: u32) void {
        if (self.order) |slots| {
            slots[pos] = idx;
            slots[self.mask + 1 + idx] = pos;
        } else {
            self.nodes.?[pos].order_slot = @intCast(idx);
            self.nodes.?[idx].order_pos = @intCast(pos);
        }
    }

    // Filling the log requires at least capacity/4 slot reuses since the
    // previous compaction (75% load). Compact in place without moving nodes.
    noinline fn compact(self: *HashPart) void {
        var len: u32 = 0;
        for (0..self.iter_len) |i| {
            const idx = self.slotAt(@intCast(i));
            if (idx == hole) continue;
            if (self.nodes.?[idx].value.isNil()) self.nodes.?[idx].value.payload.bits = 0;
            self.record(len, idx);
            len += 1;
        }
        self.iter_len = len;
        self.iter_pos = hole;
    }

    inline fn append(self: *HashPart, idx: u32) void {
        if (self.iter_len > self.mask) self.compact();
        self.record(self.iter_len, idx);
        self.iter_len += 1;
    }

    noinline fn reuse(self: *HashPart, idx: u32) void {
        const pos = self.position(idx);
        // Draining the hash into the array discards the whole log in O(1).
        // A probe tombstone may still name an ordinal from before the drain.
        if (pos >= self.iter_len or self.slotAt(pos) != idx) return;
        if (self.order) |slots| slots[pos] = hole else self.nodes.?[pos].order_slot = 0xff;
        if (self.iter_pos == pos) self.iter_pos = hole;
    }

    pub const empty: HashPart = .{};
    pub const min_capacity: u32 = 4;
    /// The keys the first insertion's allocation holds: `reserve` for no
    /// more than this buys nothing.
    pub const first_alloc_keys: u32 = @intCast(loadLimit(min_capacity));

    pub const Entry = struct { key: Value, value_ptr: *Value };

    // ------------------------------------------------------------------
    // Logical layer — the std-map-shaped contract `table.zig` and the
    // external call sites consume. Dead nodes are ABSENT here.
    // ------------------------------------------------------------------

    pub fn count(self: *const HashPart) u32 {
        return self.live;
    }

    pub fn capacity(self: *const HashPart) u32 {
        return if (self.nodes == null) 0 else self.mask + 1;
    }

    pub fn deinit(self: *HashPart, gpa: std.mem.Allocator) void {
        if (self.nodes) |n| gpa.free(n[0..blockLen(self.capacity())]);
        self.* = .empty;
    }

    /// A copy in its own node block: the same nodes in the same slots, dead
    /// ones included, so the copy probes, iterates (`next` order) and grows
    /// exactly as this map would. Copy the order bytes, not the cursor.
    pub fn clone(self: *const HashPart, gpa: std.mem.Allocator) std.mem.Allocator.Error!HashPart {
        var out: HashPart = .{ .mask = self.mask, .live = self.live, .used = self.used };
        if (self.nodes) |n| {
            const nodes = try gpa.alignedAlloc(Node, node_align, blockLen(self.capacity()));
            @memcpy(nodes, n[0..nodes.len]);
            out.nodes = nodes.ptr;
            if (self.order != null) out.order = @ptrCast(nodes.ptr + self.capacity());
            out.iter_len = self.iter_len;
        }
        return out;
    }

    pub fn get(self: *const HashPart, key: Value) ?Value {
        const idx = self.liveSlotOf(key) orelse return null;
        return self.nodes.?[idx].value;
    }

    pub fn getPtr(self: *const HashPart, key: Value) ?*Value {
        const idx = self.liveSlotOf(key) orelse return null;
        return &self.nodes.?[idx].value;
    }

    pub fn contains(self: *const HashPart, key: Value) bool {
        return self.liveSlotOf(key) != null;
    }

    /// `get` through a slot hint the caller keeps per lookup site (the
    /// interpreter's global-access cache). The hinted slot is used only if it
    /// holds `key`'s identity with a live value; otherwise the normal probe
    /// runs and the hint is moved to where `key` was found. Always the same
    /// result as `get`: the hint can be stale, out of range, or from another
    /// table, and only the cost changes.
    pub fn getHinted(self: *const HashPart, key: Value, hint: *u32) ?Value {
        const ident = Ident.of(key);
        if (self.hintedNode(hint.*)) |n| {
            if (ident.matches(n) and !n.value.isNil()) return n.value;
        }
        const idx = self.liveSlotOfIdent(ident, key) orelse return null;
        hint.* = idx;
        return self.nodes.?[idx].value;
    }

    /// The hit half of `getHinted` for a heap key, inlined into the caller and
    /// calling nothing: the value if the hinted slot holds `key` live, else
    /// null, which means "not known here", not "absent" (the caller then
    /// takes `getHinted`). For the interpreter's global access, where a
    /// global's name is an interned string.
    pub inline fn heapHintHit(self: *const HashPart, key: Value, hint: u32) ?Value {
        if (!key.isHeap()) return null;
        const n = self.hintedNode(hint) orelse return null;
        if (n.key_tag != .heap_ref or n.key_id != key.asHeap().id or n.value.isNil()) return null;
        return n.value;
    }

    /// The node holding heap key `key` live, or null when `key` is absent
    /// (no node, or only a dead one). The probe of `liveSlotOf`, specialised
    /// to a heap key and inlined into the interpreter's `get_index` and
    /// `set_index`, where it calls nothing. A heap key matches by id alone.
    pub inline fn liveHeapNode(self: *const HashPart, key: Value) ?*Node {
        std.debug.assert(key.isHeap());
        return self.liveNodeInline(.heap_ref, key.asHeap().id);
    }

    /// `liveHeapNode` for an integer key (one outside the array part).
    pub inline fn liveIntNode(self: *const HashPart, i: i64) ?*Node {
        return self.liveNodeInline(.int, @bitCast(i));
    }

    /// The inline probe behind `liveHeapNode` / `liveIntNode`: a key whose
    /// tag is known at compile time, identified by its heap id or its
    /// payload bits (`Ident`).
    inline fn liveNodeInline(self: *const HashPart, comptime tag: value.Tag, payload: u64) ?*Node {
        const nodes = self.nodes orelse return null;
        const mask = self.mask;
        const h = if (tag == .heap_ref) heapHash(payload) else mixHash(tag, payload);
        var idx: u32 = @truncate(h & mask);
        var limit: u64 = @as(u64, mask) + 1;
        while (limit != 0) : (limit -= 1) {
            const n = &nodes[idx];
            if (n.isFree()) return null; // chain ends
            const same = n.key_tag == tag and if (tag == .heap_ref) n.key_id == payload else n.key_payload.bits == payload;
            if (same) {
                // A dead match proves logical absence.
                return if (n.value.isNil()) null else n;
            }
            idx = (idx + 1) & mask;
        }
        return null;
    }

    /// The node a hint names, or null when the map has no nodes or the hint
    /// is out of range (a hint can come from an earlier, larger layout, or
    /// from another table). Indexes through a slice so a safe build would
    /// catch an out-of-range read if the range test ever went wrong.
    inline fn hintedNode(self: *const HashPart, hint: u32) ?*Node {
        const nodes = self.nodes orelse return null;
        const all = nodes[0 .. @as(usize, self.mask) + 1];
        if (hint >= all.len) return null;
        return &all[hint];
    }

    /// Overwrite the value of a key already live at the hinted slot. Returns
    /// false (and changes nothing) when the hint misses or `val` is nil; the
    /// caller then takes the full store path. When it returns true the map is
    /// exactly as `put` would have left it: `put` on a live key only
    /// overwrites the value.
    pub fn setExistingHinted(self: *HashPart, key: Value, val: Value, hint: u32) bool {
        if (val.isNil()) return false;
        const n = self.hintedNode(hint) orelse return false;
        if (!Ident.of(key).matches(n) or n.value.isNil()) return false;
        n.value = val;
        return true;
    }

    /// Insert or overwrite. `val` must be non-nil (deletion goes through
    /// `remove` — a nil put would silently mint a dead entry and corrupt the
    /// live/used invariants); `key` must be non-nil, non-NaN-float (callers
    /// normalise and reject upstream, `Table.set`), and never a `row_view`
    /// (its payload packs a parent POINTER, which would violate the
    /// dead-nodes-are-pointer-free contract; row views never persist in the
    /// heap — doc 49 codex round-2).
    pub noinline fn put(self: *HashPart, gpa: std.mem.Allocator, key: Value, val: Value) std.mem.Allocator.Error!void {
        std.debug.assert(!val.isNil());
        std.debug.assert(!key.isNil());
        std.debug.assert(key.tag != .row_view);
        if (self.nodes == null) try self.rehashTo(gpa, min_capacity);
        const ident = Ident.of(key);
        while (true) {
            const nodes = self.nodes.?;
            const home: u32 = @truncate(ident.hash() & self.mask);
            // On the common empty home bucket there is no prior tombstone
            // and no probe chain. Keep the node address and index together.
            const idx = if (nodes[home].isFree()) home else self.probeForPut(ident);
            const n = &nodes[idx];
            if (n.isFree()) {
                if (@as(u64, self.used) + 1 > loadLimit(self.mask + 1)) {
                    try self.grow(gpa);
                    continue;
                }
                self.used += 1;
            } else if (!n.value.isNil()) {
                n.value = val;
                return;
            } else {
                // Resurrect in the same slot, or reuse an unrelated tombstone.
                self.reuse(idx);
            }
            // Keep a free ordinal for the following append. Only a log with
            // holes can reach its capacity at the 75% load limit.
            const pos = self.iter_len;
            self.iter_len = pos + 1;
            if (self.order) |slots| {
                slots[pos] = idx;
                slots[self.mask + 1 + idx] = pos;
            } else {
                nodes[pos].order_slot = @intCast(idx);
                n.order_pos = @intCast(pos);
            }
            n.setKey(key, ident);
            n.value = val;
            self.live += 1;
            if (self.iter_len > self.mask) self.compact();
            return;
        }
    }

    /// Restore into an empty map pre-sized for exactly `total` records.
    /// A deleted heap control has an ID but no pointer (possibly swept).
    /// Never recycle earlier tombstones while rebuilding insertion order.
    pub fn restoreOrdered(self: *HashPart, total: u32, key: Value, dead_id: ?u32, val: Value) error{DuplicateTableKey}!void {
        const ident: Ident = if (dead_id) |id| .{ .tag = .heap_ref, .id = id, .bits = 0 } else Ident.of(key);
        var idx: u32 = @truncate(ident.hash() & self.mask);
        while (!self.nodes.?[idx].isFree()) : (idx = (idx + 1) & self.mask) {
            if (ident.matches(&self.nodes.?[idx])) return error.DuplicateTableKey;
        }
        self.append(idx);
        const n = &self.nodes.?[idx];
        n.key_tag = ident.tag;
        n.key_id = ident.id;
        n.key_payload = key.payload;
        n.value = val;
        if (val.isNil()) n.value.payload.bits = total else self.live += 1;
        self.used += 1;
    }

    /// Remove a key. Lua-style: the node stays (dead) until the next rehash;
    /// a heap key's pointer is cleared (its id stays in `key_id`, which is
    /// what probes match on) so dead nodes hold no pointers. Returns true iff
    /// a live entry was removed.
    pub fn remove(self: *HashPart, key: Value) bool {
        const idx = self.liveSlotOf(key) orelse return false;
        const n = &self.nodes.?[idx];
        // Publication order (doc 49): value goes nil BEFORE the key loses its
        // pointer, so "non-nil value ⇒ valid live key" holds at every point.
        n.value = Value.nil();
        // Length is monotonic between compactions. Compaction must expire
        // tombstones explicitly before an old length can recur.
        n.value.payload.bits = self.iter_len;
        if (n.key_tag == .heap_ref) n.key_payload = .{ .bits = 0 };
        self.live -= 1;
        return true;
    }

    /// An integer moved into the array resumes there, not here. Once the last
    /// live key migrates no hash successor remains, even for deleted controls.
    /// Discard the log without disturbing probe chains or clearing capacity.
    pub fn migrated(self: *HashPart, key: Value) void {
        if (self.remove(key) and self.live == 0) {
            self.iter_len = 0;
            self.iter_pos = hole;
        }
    }

    /// Iterate LIVE entries (dead and free nodes are skipped), in slot order.
    /// The key comes by value (a node stores it as tag, id and payload, not
    /// as a `Value`); the value by mutable pointer, like the std map's
    /// iterator. Mutating the map while iterating invalidates the iterator
    /// (also like the std map).
    pub const Iterator = struct {
        nodes: [*]Node,
        remaining: u32,

        pub fn next(it: *Iterator) ?Entry {
            while (it.remaining != 0) {
                const n = &it.nodes[0];
                it.nodes += 1;
                it.remaining -= 1;
                if (!n.isFree() and !n.value.isNil())
                    return .{ .key = n.key(), .value_ptr = &n.value };
            }
            return null;
        }
    };

    pub fn iterator(self: *const HashPart) Iterator {
        const nodes = self.nodes orelse return .{ .nodes = undefined, .remaining = 0 };
        // Const-launder like the std map: `iterator()` on a const map still
        // yields mutable entry pointers; the table object is genuinely
        // heap-mutable and `*const` is only this accessor's view.
        return .{ .nodes = @constCast(nodes), .remaining = self.mask + 1 };
    }

    /// Also used by capture. Only deletions since the last new binding
    /// can serve as continuation points; their nil values encode that fact.
    pub const Ordered = struct {
        map: *const HashPart,
        i: u32 = 0,

        pub fn nextNode(it: *Ordered) ?*Node {
            while (it.i < it.map.iter_len) {
                const idx = it.map.slotAt(it.i);
                it.i += 1;
                if (idx == hole) continue;
                const n = &it.map.nodes.?[idx];
                if (n.value.isNil() and n.value.payload.bits != it.map.iter_len) continue;
                return n;
            }
            return null;
        }

        pub fn next(it: *Ordered) ?Entry {
            while (it.nextNode()) |n| {
                if (!n.value.isNil()) return .{ .key = n.key(), .value_ptr = &n.value };
            }
            return null;
        }
    };

    pub fn ordered(self: *const HashPart) Ordered {
        return .{ .map = self };
    }

    /// An absent hash control ends the walk. A deleted key still works
    /// until the next insertion. Live controls survive rehash and nested
    /// walks: probe for their slot and resume from its inverse position.
    pub fn nextNode(self: *HashPart, ctrl: ?Value) ?*Node {
        if (self.live == 0) return null;
        if (ctrl) |c| {
            if (self.isLastReturned(c)) return self.liveFromNode(self.iter_pos + 1);
            if (c.tag == .row_view or c.isNil()) return null;
            const ident = Ident.of(c);
            const slot = self.probeForPut(ident);
            const n = &self.nodes.?[slot];
            if (!ident.matches(n)) return null;
            const pos = self.position(slot);
            if (n.value.isNil() and (n.value.payload.bits != self.iter_len or
                pos >= self.iter_len or self.slotAt(pos) != slot)) return null;
            return self.liveFromNode(pos + 1);
        }
        return self.liveFromNode(0);
    }

    pub fn nextLive(self: *HashPart, ctrl: ?Value) ?Entry {
        const n = self.nextNode(ctrl) orelse return null;
        return .{ .key = n.key(), .value_ptr = &n.value };
    }

    pub inline fn isLastReturned(self: *const HashPart, c: Value) bool {
        if (self.iter_pos >= self.iter_len) return false;
        const n = &self.nodes.?[self.slotAt(self.iter_pos)];
        return n.key_tag == c.tag and n.key_payload.bits == c.payload.bits and !n.value.isNil();
    }

    inline fn liveFromNode(self: *HashPart, first: u32) ?*Node {
        var lo = first;
        while (lo < self.iter_len) : (lo += 1) {
            const idx = self.slotAt(lo);
            if (idx == hole) continue;
            const n = &self.nodes.?[idx];
            if (n.value.isNil()) continue;
            self.iter_pos = lo;
            return n;
        }
        return null;
    }

    pub inline fn liveFrom(self: *HashPart, first: u32) ?Entry {
        const n = self.liveFromNode(first) orelse return null;
        return .{ .key = n.key(), .value_ptr = &n.value };
    }

    // ------------------------------------------------------------------
    // Internal probe layer (doc 49): slot arithmetic for put/resurrect, the
    // recorder's hrefk slot capture, GC's live walk, and tests.
    // ------------------------------------------------------------------

    /// Slot of the LIVE node for `key`, or null (absent OR dead — a dead
    /// match proves logical absence and stops the probe: a key occupies at
    /// most one node, live or dead). This is the recorder's `hashSlotOf`
    /// backing: hrefk pins live slots only.
    pub inline fn liveSlotOf(self: *const HashPart, key: Value) ?u32 {
        return self.liveSlotOfIdent(Ident.of(key), key);
    }

    inline fn liveSlotOfIdent(self: *const HashPart, ident: Ident, key: Value) ?u32 {
        const nodes = self.nodes orelse return null;
        const mask = self.mask;
        var idx: u32 = @truncate(ident.hash() & mask);
        var limit: u64 = @as(u64, mask) + 1;
        while (limit != 0) : (limit -= 1) {
            const n = &nodes[idx];
            if (n.isFree()) return null; // chain ends
            if (ident.matches(n)) {
                // A dead match proves logical absence.
                if (n.value.isNil()) return null;
                if (std.debug.runtime_safety) std.debug.assert(n.key().eql(key));
                return idx;
            }
            idx = (idx + 1) & mask;
        }
        return null;
    }

    /// Find the unique matching live/dead node, or the first reusable
    /// slot if absent. The node itself encodes the result: a non-nil value
    /// is always a live match, a free tag needs a load check, and a dead
    /// slot appends regardless of whether the same key is being re-added.
    inline fn probeForPut(self: *const HashPart, ident: Ident) u32 {
        const nodes = self.nodes.?;
        const mask = self.mask;
        var idx: u32 = @truncate(ident.hash() & mask);
        var first_dead: u32 = hole;
        while (true) : (idx = (idx + 1) & mask) {
            const n = &nodes[idx];
            if (n.isFree()) return if (first_dead == hole) idx else first_dead;
            if (ident.matches(n)) return idx;
            if (n.value.isNil() and first_dead == hole) first_dead = idx;
        }
    }

    /// Max occupied slots (live + dead) for a capacity: 75% load.
    fn loadLimit(cap: u64) u64 {
        return cap * 3 / 4;
    }

    /// Allocate an empty map at the capacity `n` insertions of new keys grow
    /// it to — the smallest one `n` fits under the load limit — so they
    /// insert without a rehash. A table constructor's hash fields (doc 72
    /// P0). Layout stays a pure function of the guest's history: the
    /// constructor's field count is part of it.
    pub fn reserve(self: *HashPart, gpa: std.mem.Allocator, n: u32) std.mem.Allocator.Error!void {
        std.debug.assert(self.nodes == null);
        if (n == 0) return;
        var cap: u64 = min_capacity;
        while (n > loadLimit(cap)) cap <<= 1;
        // No old log to walk or free. Initialize only the node area; each
        // order slot becomes readable when its binding is published.
        const nodes = try gpa.alignedAlloc(Node, node_align, blockLen(@intCast(cap)));
        @memset(std.mem.sliceAsBytes(nodes[0..@intCast(cap)]), 0);
        self.nodes = nodes.ptr;
        self.mask = @intCast(cap - 1);
        if (cap > inline_capacity) self.order = @ptrCast(nodes.ptr + @as(usize, @intCast(cap)));
    }

    /// Grow (or shrink, after heavy deletion) to the smallest power-of-2
    /// capacity that fits `live + 1` under the load limit. Overflow-safe: the
    /// arithmetic is u64 and `live` is bounded by addressable memory / 32.
    fn grow(self: *HashPart, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        var cap: u64 = min_capacity;
        while (@as(u64, self.live) + 1 > loadLimit(cap)) cap <<= 1;
        try self.rehashTo(gpa, @intCast(cap));
    }

    /// Re-probe in insertion order. Copying whole nodes would trample the
    /// independent order bytes of the destination. Nothing changes on OOM.
    fn rehashTo(self: *HashPart, gpa: std.mem.Allocator, new_cap: u32) std.mem.Allocator.Error!void {
        std.debug.assert(std.math.isPowerOfTwo(new_cap));
        std.debug.assert(@as(u64, self.live) + 1 <= loadLimit(new_cap));
        const nodes = try gpa.alignedAlloc(Node, node_align, blockLen(new_cap));
        @memset(std.mem.sliceAsBytes(nodes[0..new_cap]), 0);
        var fresh: HashPart = .{ .nodes = nodes.ptr, .mask = new_cap - 1, .live = self.live, .used = self.live };
        if (new_cap > inline_capacity) fresh.order = @ptrCast(nodes.ptr + new_cap);
        if (self.nodes) |old| {
            var it = self.ordered();
            while (it.nextNode()) |n| {
                if (n.value.isNil()) continue;
                var idx: u32 = @truncate(n.hash() & fresh.mask);
                while (!nodes[idx].isFree()) idx = (idx + 1) & fresh.mask;
                nodes[idx].key_tag = n.key_tag;
                nodes[idx].key_id = n.key_id;
                nodes[idx].key_payload = n.key_payload;
                nodes[idx].value = n.value;
                fresh.record(fresh.iter_len, idx);
                fresh.iter_len += 1;
            }
            gpa.free(old[0..blockLen(self.capacity())]);
        }
        self.* = fresh;
    }
};

// ----------------------------------------------------------------------
// Tests (P1). `std.testing.allocator` leak-checks every path (Rule Z-4).
// ----------------------------------------------------------------------

const testing = std.testing;

test "reserve allocates the capacity the insertions would grow to" {
    const gpa = testing.allocator;
    for ([_]u32{ 1, 2, 3, 4, 6, 7, 12, 13, 100 }) |n| {
        var grown: HashPart = .empty;
        defer grown.deinit(gpa);
        var sized: HashPart = .empty;
        defer sized.deinit(gpa);
        try sized.reserve(gpa, n);
        const cap = sized.capacity();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            try grown.put(gpa, Value.int(i), Value.int(i));
            try sized.put(gpa, Value.int(i), Value.int(i));
        }
        try testing.expectEqual(grown.capacity(), cap);
        try testing.expectEqual(cap, sized.capacity()); // no rehash
        try testing.expectEqual(n, sized.count());
    }
}

test "basic put/get/overwrite/contains round-trip" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), m.count());
    try testing.expect(m.get(Value.int(1)) == null);

    try m.put(gpa, Value.int(1), Value.int(10));
    try m.put(gpa, Value.int(2), Value.float(2.5));
    try testing.expectEqual(@as(u32, 2), m.count());
    try testing.expectEqual(@as(i64, 10), m.get(Value.int(1)).?.asInt());
    try testing.expectEqual(@as(f64, 2.5), m.get(Value.int(2)).?.asFloat());
    try testing.expect(m.contains(Value.int(1)));
    try testing.expect(!m.contains(Value.int(3)));

    // Overwrite: count unchanged, value replaced, slot unchanged.
    const slot_before = m.liveSlotOf(Value.int(1)).?;
    try m.put(gpa, Value.int(1), Value.int(11));
    try testing.expectEqual(@as(u32, 2), m.count());
    try testing.expectEqual(@as(i64, 11), m.get(Value.int(1)).?.asInt());
    try testing.expectEqual(slot_before, m.liveSlotOf(Value.int(1)).?);
}

test "growth keeps every entry reachable and squeezes dead nodes" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);

    var i: i64 = 0;
    while (i < 100) : (i += 1) try m.put(gpa, Value.int(i), Value.int(i * 3));
    try testing.expectEqual(@as(u32, 100), m.count());
    i = 0;
    while (i < 100) : (i += 1)
        try testing.expectEqual(@as(i64, i * 3), m.get(Value.int(i)).?.asInt());
    // Load invariant held throughout.
    try testing.expect(@as(u64, m.used) <= @as(u64, m.mask + 1) * 3 / 4);

    // Delete most entries, then insert enough fresh keys that a rehash must
    // trip: it squeezes dead nodes, and every insert after it keeps
    // used == live (no removes in between), so the end state proves the
    // squeeze happened.
    i = 0;
    while (i < 90) : (i += 1) try testing.expect(m.remove(Value.int(i)));
    try testing.expectEqual(@as(u32, 10), m.count());
    try testing.expect(m.used > m.live); // dead nodes present
    var j: i64 = 1000;
    while (j < 1200) : (j += 1) try m.put(gpa, Value.int(j), Value.int(j));
    try testing.expectEqual(m.live, m.used);
    // Survivors intact.
    i = 90;
    while (i < 100) : (i += 1)
        try testing.expectEqual(@as(i64, i * 3), m.get(Value.int(i)).?.asInt());
}

test "Lua-style deletion: dead node keeps the slot; reinsert resurrects it" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);

    var i: i64 = 0;
    while (i < 8) : (i += 1) try m.put(gpa, Value.int(i), Value.int(i));
    const slot = m.liveSlotOf(Value.int(3)).?;
    const used_before = m.used;

    try testing.expect(m.remove(Value.int(3)));
    try testing.expect(m.get(Value.int(3)) == null); // logically absent
    try testing.expect(m.getPtr(Value.int(3)) == null);
    try testing.expect(!m.contains(Value.int(3)));
    try testing.expectEqual(used_before, m.used); // node stayed (dead)
    try testing.expect(m.liveSlotOf(Value.int(3)) == null);

    // Reinsert: SAME slot (resurrection), used unchanged.
    try m.put(gpa, Value.int(3), Value.int(33));
    try testing.expectEqual(slot, m.liveSlotOf(Value.int(3)).?);
    try testing.expectEqual(used_before, m.used);
    try testing.expectEqual(@as(i64, 33), m.get(Value.int(3)).?.asInt());

    // remove of an absent key and of an already-dead key are no-ops.
    try testing.expect(!m.remove(Value.int(99)));
    try testing.expect(m.remove(Value.int(3)));
    try testing.expect(!m.remove(Value.int(3)));
}

test "iterator yields live entries only, in slot order" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);

    var i: i64 = 0;
    while (i < 10) : (i += 1) try m.put(gpa, Value.int(i), Value.int(i * 2));
    try testing.expect(m.remove(Value.int(4)));
    try testing.expect(m.remove(Value.int(7)));

    var seen: u32 = 0;
    var sum: i64 = 0;
    var it = m.iterator();
    while (it.next()) |e| {
        seen += 1;
        try testing.expect(!e.value_ptr.isNil());
        sum += e.key.asInt();
    }
    try testing.expectEqual(m.count(), seen);
    try testing.expectEqual(@as(i64, 45 - 4 - 7), sum);

    // Empty-map iterator.
    var e: HashPart = .empty;
    var it2 = e.iterator();
    try testing.expect(it2.next() == null);
}

test "layout is a deterministic pure function of the operation history" {
    const gpa = testing.allocator;
    var a: HashPart = .empty;
    defer a.deinit(gpa);
    var b: HashPart = .empty;
    defer b.deinit(gpa);

    // Same history → identical physical layout (slot-for-slot), the property
    // hrefk's recorded (slot, mask) and the trace-artifact byte-identity
    // contract rest on (doc 49 §Determinism).
    const ops = [_]struct { del: bool, k: i64 }{
        .{ .del = false, .k = 1 },  .{ .del = false, .k = 9 },
        .{ .del = false, .k = 17 }, .{ .del = false, .k = 2 },
        .{ .del = true, .k = 9 },   .{ .del = false, .k = 25 },
        .{ .del = false, .k = 9 },  .{ .del = true, .k = 1 },
        .{ .del = false, .k = 33 }, .{ .del = false, .k = 5 },
    };
    for (&[_]*HashPart{ &a, &b }) |m| {
        for (ops) |op| {
            if (op.del) {
                _ = m.remove(Value.int(op.k));
            } else {
                try m.put(gpa, Value.int(op.k), Value.int(op.k * 7));
            }
        }
    }
    try testing.expectEqual(a.mask, b.mask);
    try testing.expectEqual(a.live, b.live);
    try testing.expectEqual(a.used, b.used);
    var s: u32 = 0;
    while (s <= a.mask) : (s += 1) {
        try testing.expectEqual(a.nodes.?[s].key_tag, b.nodes.?[s].key_tag);
        try testing.expectEqual(a.nodes.?[s].key_id, b.nodes.?[s].key_id);
        try testing.expectEqual(a.nodes.?[s].key_payload.bits, b.nodes.?[s].key_payload.bits);
        try testing.expectEqual(a.nodes.?[s].value.tag, b.nodes.?[s].value.tag);
    }
}

test "collision chains: unrelated dead slot is reusable, chains stay reachable" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);

    // Build enough keys that chains exist, then delete/insert across them.
    var i: i64 = 0;
    while (i < 24) : (i += 1) try m.put(gpa, Value.int(i), Value.int(i));
    const cap_before = m.mask + 1;
    try testing.expect(m.remove(Value.int(11)));
    // Insert a fresh key while the dead node exists — regardless of whether
    // it lands on 11's chain, every other key must remain reachable and
    // occupancy must not grow past the dead-reuse accounting.
    try m.put(gpa, Value.int(1000), Value.int(1000));
    try testing.expectEqual(cap_before, m.mask + 1); // no spurious growth
    i = 0;
    while (i < 24) : (i += 1) {
        if (i == 11) {
            try testing.expect(m.get(Value.int(i)) == null);
        } else {
            try testing.expectEqual(@as(i64, i), m.get(Value.int(i)).?.asInt());
        }
    }
    try testing.expectEqual(@as(i64, 1000), m.get(Value.int(1000)).?.asInt());
}

test "put under allocator failure leaves the map consistent" {
    // Sweep failure indices through a build; on OOM the map must still hold
    // every previously-inserted entry and satisfy its counters.
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var m: HashPart = .empty;
        defer m.deinit(std.testing.allocator); // free with the real allocator
        var inserted: i64 = 0;
        var i: i64 = 0;
        while (i < 40) : (i += 1) {
            m.put(gpa, Value.int(i), Value.int(i)) catch break;
            inserted = i + 1;
        }
        // Everything inserted before the failure is intact.
        var k: i64 = 0;
        while (k < inserted) : (k += 1)
            try testing.expectEqual(@as(i64, k), m.get(Value.int(k)).?.asInt());
        try testing.expectEqual(@as(u32, @intCast(inserted)), m.count());
        try testing.expect(@as(u64, m.used) >= m.live);
    }
}

test "keyHash is pure and distributes distinct scalar keys" {
    // Same key → same hash (purity); distinct small ints → distinct hashes
    // (sanity, not a distribution proof).
    const h1 = keyHash(Value.int(7));
    try testing.expectEqual(h1, keyHash(Value.int(7)));
    var seen = std.AutoHashMapUnmanaged(u64, void).empty;
    defer seen.deinit(testing.allocator);
    var i: i64 = 0;
    while (i < 64) : (i += 1) {
        const gop = try seen.getOrPut(testing.allocator, keyHash(Value.int(i)));
        try testing.expect(!gop.found_existing);
    }
    try testing.expect(keyHash(Value.int(1)) != keyHash(Value.float(1.5)));
    try testing.expect(keyHash(Value.boolean(true)) != keyHash(Value.int(1)));
}

const GcHeader = @import("object.zig").GcHeader;

test "heap keys match by id, so a different object with the same id is the same key" {
    // A restored VM can run a program compiled in another heap: its global
    // names are other objects with the same ids (keyframe restore keeps ids).
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var a: GcHeader = .{ .type = .string, .id = 10 };
    var a_other: GcHeader = .{ .type = .string, .id = 10 };
    var b: GcHeader = .{ .type = .string, .id = 11 };

    try m.put(gpa, Value.heap(&a), Value.int(1));
    try testing.expectEqual(@as(i64, 1), m.get(Value.heap(&a_other)).?.asInt());
    try testing.expect(m.get(Value.heap(&b)) == null);
    // Storing under the other object overwrites; it doesn't add a key.
    try m.put(gpa, Value.heap(&a_other), Value.int(2));
    try testing.expectEqual(@as(u32, 1), m.count());
    try testing.expectEqual(@as(i64, 2), m.get(Value.heap(&a)).?.asInt());

    // Removal leaves a dead node that holds the id but no pointer.
    const slot = m.liveSlotOf(Value.heap(&a)).?;
    try testing.expect(m.remove(Value.heap(&a_other)));
    const n = &m.nodes.?[slot];
    try testing.expectEqual(@as(u32, 10), n.key_id);
    try testing.expectEqual(@as(u64, 0), n.key_payload.bits);
    try testing.expect(m.get(Value.heap(&a)) == null);
    // Reinserting resurrects the same slot with the new pointer.
    try m.put(gpa, Value.heap(&a), Value.int(3));
    try testing.expectEqual(slot, m.liveSlotOf(Value.heap(&a_other)).?);
    try testing.expectEqual(@intFromPtr(&a), @intFromPtr(n.key().asHeap()));

    var it = m.iterator();
    const e = it.next().?;
    try testing.expectEqual(@as(u32, 10), e.key.asHeap().id);
    try testing.expect(it.next() == null);
}

test "slot hints: stale, out-of-range, foreign and dead hints give the plain lookup's answer" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var hs: [40]GcHeader = undefined;
    for (&hs, 0..) |*h, i| h.* = .{ .type = .string, .id = @intCast(100 + i) };
    for (hs[0..8], 0..) |*h, i| try m.put(gpa, Value.heap(h), Value.int(@intCast(i)));
    const k = Value.heap(&hs[3]);

    // A cold hint (slot 0) misses, then points at the key.
    var hint: u32 = 0;
    try testing.expectEqual(@as(i64, 3), m.getHinted(k, &hint).?.asInt());
    try testing.expectEqual(m.liveSlotOf(k).?, hint);
    try testing.expectEqual(@as(i64, 3), m.heapHintHit(k, hint).?.asInt());
    // Out of range.
    hint = m.mask + 100;
    try testing.expect(m.heapHintHit(k, hint) == null);
    try testing.expectEqual(@as(i64, 3), m.getHinted(k, &hint).?.asInt());
    // Another key's slot.
    hint = m.liveSlotOf(Value.heap(&hs[5])).?;
    try testing.expect(m.heapHintHit(k, hint) == null);
    try testing.expect(!m.setExistingHinted(k, Value.int(99), hint));
    try testing.expectEqual(@as(i64, 5), m.get(Value.heap(&hs[5])).?.asInt());
    try testing.expectEqual(@as(i64, 3), m.getHinted(k, &hint).?.asInt());

    // An in-place store through a good hint; a nil store never takes it.
    try testing.expect(m.setExistingHinted(k, Value.int(30), hint));
    try testing.expectEqual(@as(i64, 30), m.get(k).?.asInt());
    try testing.expect(!m.setExistingHinted(k, Value.nil(), hint));

    // A removed key: the hint still names its (now dead) slot.
    try testing.expect(m.remove(k));
    try testing.expect(m.heapHintHit(k, hint) == null);
    try testing.expect(!m.setExistingHinted(k, Value.int(1), hint));
    try testing.expect(m.getHinted(k, &hint) == null);
    try m.put(gpa, k, Value.int(4));

    // Growth moves keys: the old hint is just stale.
    const mask_before = m.mask;
    for (hs[8..], 0..) |*h, i| try m.put(gpa, Value.heap(h), Value.int(@intCast(8 + i)));
    try testing.expect(m.mask != mask_before);
    for (&hs, 0..) |*h, i| {
        var hh = hint;
        const want: i64 = if (i == 3) 4 else @intCast(i);
        try testing.expectEqual(want, m.getHinted(Value.heap(h), &hh).?.asInt());
        try testing.expectEqual(m.liveSlotOf(Value.heap(h)).?, hh);
    }

    // A hint from another table is only a hint.
    var other: HashPart = .empty;
    defer other.deinit(gpa);
    try other.put(gpa, Value.heap(&hs[0]), Value.int(-1));
    var foreign = m.liveSlotOf(k).?;
    try testing.expect(other.getHinted(k, &foreign) == null);
    try testing.expectEqual(@as(i64, -1), other.getHinted(Value.heap(&hs[0]), &foreign).?.asInt());

    // Scalar keys never take the heap hit path.
    try m.put(gpa, Value.int(7), Value.int(70));
    var ih = m.liveSlotOf(Value.int(7)).?;
    try testing.expect(m.heapHintHit(Value.int(7), ih) == null);
    try testing.expectEqual(@as(i64, 70), m.getHinted(Value.int(7), &ih).?.asInt());
}

test "slot hints across shrink, same-capacity rebuild and dead-slot reuse" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var hs: [64]GcHeader = undefined;
    for (&hs, 0..) |*h, i| h.* = .{ .type = .string, .id = @intCast(200 + i) };
    for (hs[0..40], 0..) |*h, i| try m.put(gpa, Value.heap(h), Value.int(@intCast(i)));

    // Every key's hint before the rebuilds.
    var hints: [40]u32 = undefined;
    for (hs[0..40], &hints) |*h, *hint| hint.* = m.liveSlotOf(Value.heap(h)).?;

    // Same-capacity rebuild: dead nodes squeezed out, keys may move.
    for (hs[0..30]) |*h| try testing.expect(m.remove(Value.heap(h)));
    const cap = m.mask + 1;
    try testing.expect(cap > 16); // so `cap - 1` is out of range after the shrink
    try m.rehashTo(gpa, cap);
    try testing.expectEqual(cap, m.mask + 1);
    for (hs[0..40], &hints, 0..) |*h, *hint, i| {
        const k = Value.heap(h);
        if (i < 30) {
            try testing.expect(m.heapHintHit(k, hint.*) == null);
            try testing.expect(m.getHinted(k, hint) == null);
        } else {
            if (m.heapHintHit(k, hint.*)) |v| try testing.expectEqual(@as(i64, @intCast(i)), v.asInt());
            try testing.expectEqual(@as(i64, @intCast(i)), m.getHinted(k, hint).?.asInt());
            try testing.expectEqual(m.liveSlotOf(k).?, hint.*);
        }
    }

    // Shrink: hints from the bigger layout. Half of them are the key's slot
    // there, half are past the small layout's end.
    for (hs[30..40], hints[0..10], 0..) |*h, *hint, i| {
        hint.* = if (i % 2 == 0) m.liveSlotOf(Value.heap(h)).? else cap - 1;
    }
    try m.rehashTo(gpa, 16);
    try testing.expectEqual(@as(u32, 15), m.mask);
    for (hs[30..40], hints[0..10], 30..) |*h, *hint, i| {
        const k = Value.heap(h);
        if (m.heapHintHit(k, hint.*)) |v| try testing.expectEqual(@as(i64, @intCast(i)), v.asInt());
        try testing.expectEqual(@as(i64, @intCast(i)), m.getHinted(k, hint).?.asInt());
    }

    // Dead-slot reuse: another key takes the removed key's slot, and the
    // removed key's hint then names a live node that isn't it.
    const gone = Value.heap(&hs[35]);
    const gone_slot = m.liveSlotOf(gone).?;
    try testing.expect(m.remove(gone));
    var reused = false;
    for (hs[40..]) |*h| {
        try m.put(gpa, Value.heap(h), Value.int(1000));
        if (m.liveSlotOf(Value.heap(h)) == gone_slot) {
            reused = true;
            break;
        }
    }
    try testing.expect(reused);
    var gone_hint = gone_slot;
    try testing.expect(m.heapHintHit(gone, gone_hint) == null);
    try testing.expect(!m.setExistingHinted(gone, Value.int(5), gone_hint));
    try testing.expect(m.getHinted(gone, &gone_hint) == null);
}

test "slot hints hit through another object with the same id" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var a: GcHeader = .{ .type = .string, .id = 10 };
    var a_other: GcHeader = .{ .type = .string, .id = 10 };
    try m.put(gpa, Value.heap(&a), Value.int(1));
    const slot = m.liveSlotOf(Value.heap(&a)).?;

    try testing.expectEqual(@as(i64, 1), m.heapHintHit(Value.heap(&a_other), slot).?.asInt());
    var hint = slot;
    try testing.expectEqual(@as(i64, 1), m.getHinted(Value.heap(&a_other), &hint).?.asInt());
    try testing.expectEqual(slot, hint);
    try testing.expect(m.setExistingHinted(Value.heap(&a_other), Value.int(2), slot));
    try testing.expectEqual(@as(i64, 2), m.get(Value.heap(&a)).?.asInt());
    try testing.expectEqual(@as(u32, 1), m.count());
}

test "nextLive: inline and wide order survive overwrite, compaction, clone and nested walks" {
    const gpa = testing.allocator;
    for ([_]u32{ 3, 5, 10, 50, 96, 97, 5000 }) |count_keys| {
        var m: HashPart = .empty;
        defer m.deinit(gpa);
        for (0..count_keys) |i| try m.put(gpa, Value.int(-@as(i64, @intCast(i))), Value.int(@intCast(i)));
        try testing.expectEqual(count_keys > 96, m.order != null);
        const first = m.nextLive(null).?.key;
        try m.put(gpa, first, Value.int(999));
        try testing.expect(m.nextLive(null).?.key.eql(first));
        // Rotate the head more than twice through the entire slot log. Each
        // resurrection must retain its physical slot but move to the tail.
        for (0..count_keys * 4 + 1) |i| {
            const k = Value.int(-@as(i64, @intCast(i % count_keys)));
            try testing.expect(m.nextLive(null).?.key.eql(k));
            const slot = m.liveSlotOf(k).?;
            try testing.expect(m.remove(k));
            try testing.expect(!m.isLastReturned(k));
            try testing.expect(m.nextLive(k) != null);
            try m.put(gpa, k, Value.boolean(false));
            try testing.expectEqual(slot, m.liveSlotOf(k).?);
            try testing.expect(m.nextLive(k) == null);
        }
        var copy = try m.clone(gpa);
        defer copy.deinit(gpa);
        var ctrl: ?Value = null;
        for (0..count_keys) |i| {
            const e = copy.nextLive(ctrl).?;
            try testing.expectEqual(-@as(i64, @intCast((i + 1) % count_keys)), e.key.asInt());
            try testing.expect(copy.isLastReturned(e.key));
            ctrl = e.key;
            _ = copy.nextLive(null);
        }
        try testing.expect(copy.nextLive(ctrl) == null);
    }
}

test "nextLive: a live control sees additions through rehash; unknown and expired controls stop" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var hs: [2]GcHeader = .{ .{ .type = .table, .id = 2 }, .{ .type = .table, .id = 1 } };
    const keys = [_]Value{ Value.heap(&hs[0]), Value.float(-1.5), Value.boolean(false), Value.heap(&hs[1]), Value.int(70) };
    for (keys[0..2]) |k| try m.put(gpa, k, Value.int(1));
    const first = m.nextLive(null).?.key;
    try testing.expect(first.eql(keys[0]));
    for (keys[2..]) |k| try m.put(gpa, k, Value.int(1));
    var prev = first;
    for (keys[1..]) |want| {
        const k = m.nextLive(prev).?.key;
        try testing.expect(k.eql(want));
        prev = k;
    }
    try testing.expect(m.nextLive(Value.int(69)) == null);
    try testing.expect(m.remove(first));
    try testing.expect(m.remove(keys[1]));
    try testing.expect(m.nextLive(first).?.key.eql(keys[2]));
    try m.put(gpa, Value.int(12), Value.int(1));
    try testing.expect(m.nextLive(first) == null);
    try testing.expect(m.nextLive(prev).?.key.eql(Value.int(12)));
}

test "nextLive: delete each current key with no allocation or slot movement" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    var i: i64 = 0;
    while (i < 5000) : (i += 1) try m.put(gpa, Value.int(@mod(i * 7919, 100003)), Value.int(i));
    var ctrl: ?Value = null;
    i = 0;
    while (m.nextLive(ctrl)) |e| : (i += 1) {
        try testing.expectEqual(i, e.value_ptr.asInt());
        try testing.expect(m.remove(e.key));
        ctrl = e.key;
    }
    try testing.expectEqual(@as(i64, 5000), i);
    try testing.expectEqual(@as(u32, 0), m.count());
}

test "nextLive: unrelated reuse of a dead slot appends and invalidates the old cursor" {
    const gpa = testing.allocator;
    var m: HashPart = .empty;
    defer m.deinit(gpa);
    try m.put(gpa, Value.int(1), Value.int(1));
    try m.put(gpa, Value.int(2), Value.int(2));
    const first = m.nextLive(null).?.key;
    try testing.expect(m.remove(first));
    var i: i64 = 3;
    while (m.probeForPut(Ident.of(Value.int(i))) != m.probeForPut(Ident.of(first))) i += 1;
    try m.put(gpa, Value.int(i), Value.int(i));
    try testing.expect(m.nextLive(first) == null);
    try testing.expectEqual(@as(i64, 2), m.nextLive(null).?.key.asInt());
    try testing.expectEqual(i, m.liveFrom(m.iter_pos + 1).?.key.asInt());
}

test "heapHash spreads strided runs of heap ids over the slots" {
    // Interning allocates heap ids in runs, often a fixed number of objects
    // apart (a name and its function, a key and its value table). Each run of
    // 64 ids, at every stride, must spread over a 128-slot table about as
    // well as a random hash would (≈ 50 distinct slots), and the high bits a
    // fingerprinting map reads must vary too.
    for ([_]u64{ 1, 2, 3, 4, 5, 8, 16, 64, 1024 }) |stride| {
        var homes: [128]bool = @splat(false);
        var tops: [128]bool = @splat(false);
        var distinct: usize = 0;
        var distinct_top: usize = 0;
        var k: u64 = 0;
        while (k < 64) : (k += 1) {
            const h = heapHash(1000 + k * stride);
            if (!homes[h & 127]) distinct += 1;
            homes[h & 127] = true;
            if (!tops[h >> 57]) distinct_top += 1;
            tops[h >> 57] = true;
        }
        try std.testing.expect(distinct >= 44);
        try std.testing.expect(distinct_top >= 44);
    }
}

test "nextLive: seeded mutation histories match an independent ordered list" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x737563636573736f);
    const random = prng.random();
    for ([_]usize{ 7, 96, 257 }) |limit| {
        var m: HashPart = .empty;
        defer m.deinit(gpa);
        // A packed reference list, deliberately independent of hashing, slots,
        // tombstones and cursors. Negative integer keys never enter an array.
        var keys: [257]i64 = undefined;
        var values: [257]i64 = undefined;
        var len: usize = 0;
        for (0..6000) |step| {
            const k = -1 - @as(i64, @intCast(random.uintLessThan(usize, limit)));
            var at: usize = 0;
            while (at < len and keys[at] != k) at += 1;
            const op = random.uintLessThan(u8, 5);
            if (op < 2) {
                try testing.expectEqual(at < len, m.remove(Value.int(k)));
                if (at < len) {
                    len -= 1;
                    for (at..len) |i| {
                        keys[i] = keys[i + 1];
                        values[i] = values[i + 1];
                    }
                    const successor = m.nextLive(Value.int(k));
                    if (at == len) {
                        try testing.expect(successor == null);
                    } else {
                        try testing.expectEqual(keys[at], successor.?.key.asInt());
                    }
                }
            }
            if (op != 0) {
                const v: i64 = @intCast(step);
                try m.put(gpa, Value.int(k), Value.int(v));
                if (at == len or op == 1) {
                    keys[len] = k;
                    values[len] = v;
                    len += 1;
                } else values[at] = v;
            }
            try testing.expectEqual(len, m.count());
            if (step % 23 != 0 and step != 5999) continue;
            var ctrl: ?Value = null;
            for (0..len) |i| {
                const entry = m.nextLive(ctrl).?;
                try testing.expectEqual(keys[i], entry.key.asInt());
                try testing.expectEqual(values[i], entry.value_ptr.asInt());
                ctrl = entry.key;
                if (i % 5 == 0) _ = m.nextLive(null); // disturb the cursor
            }
            try testing.expect(m.nextLive(ctrl) == null);
        }
        if (limit > 96) try testing.expect(m.order != null);
    }
}
