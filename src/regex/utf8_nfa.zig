//! UTF-8 byte-level NFA lowering, byte equivalence classes, and reversed byte
//! NFA for the lazy DFA engine (doc 96 §1.3 Phase 3).
//!
//! Host-free, wasm32-freestanding clean. Converts a scalar-value Thompson NFA
//! (`CompiledProgram.insts`) into:
//! - a forward UTF-8 byte-range NFA (`FwdInst`),
//! - byte equivalence classes (`ByteClasses`, preserving `\n`, ASCII `\w`, and
//!   UTF-8 continuation-byte boundaries),
//! - a CSR reversed UTF-8 byte NFA (`RevEdge`) for anchored reverse DFA search.

const std = @import("std");
const types = @import("types.zig");
const compiler = @import("compiler.zig");

const CompiledProgram = compiler.CompiledProgram;
const Range = types.Range;
const AssertKind = types.AssertKind;

/// Hard cap on lowered byte-NFA instructions. Patterns exceeding this cleanly
/// skip the lazy DFA and run directly on the PikeVM oracle.
pub const max_byte_insts: usize = 65_536;

pub const BuildError = error{
    OutOfMemory,
    ByteNfaTooLarge,
};

pub const ByteRange = struct {
    lo: u8,
    hi: u8,
};

pub const ByteSeq = struct {
    len: u8,
    ranges: [4]ByteRange,
};

pub const FwdInst = union(enum(u8)) {
    byte_range: struct { lo: u8, hi: u8, next: u32 },
    assert: struct { kind: AssertKind, next: u32 },
    jmp: u32,
    split: struct { first: u32, second: u32 },
    save: struct { slot: u16, next: u32 },
    match: void,
};

pub const RevEdge = union(enum(u8)) {
    byte_range: struct { lo: u8, hi: u8, next: u32 },
    assert: struct { kind: AssertKind, next: u32 },
    epsilon: u32,
};

/// Partition of bytes `0..=255` into `num_classes` equivalence classes where all
/// bytes in a class agree on every NFA byte transition, `\n`, ASCII `\w`, and
/// UTF-8 continuation (`0x80..=0xBF`).
pub const ByteClasses = struct {
    class_of: [256]u8 = undefined,
    rep_byte: [256]u8 = undefined,
    num_classes: u16 = 0,

    pub fn build(insts: []const FwdInst) ByteClasses {
        var boundary: [256]bool = @splat(false);
        boundary[0] = true;

        // Always separate look-around & UTF-8 continuation boundaries so every
        // class has uniform `is_nl`, `is_word`, and `is_utf8_cont` properties.
        const fixed = [_]u8{
            '\n', '\n' + 1,
            '0',  '9' + 1,
            'A',  'Z' + 1,
            '_',  '_' + 1,
            'a',  'z' + 1,
            0x80, 0xC0,
        };
        for (fixed) |b| boundary[b] = true;

        for (insts) |inst| {
            switch (inst) {
                .byte_range => |br| {
                    boundary[br.lo] = true;
                    if (br.hi < 255) boundary[br.hi + 1] = true;
                },
                else => {},
            }
        }

        var bc: ByteClasses = .{};
        var cur: u16 = 0;
        for (0..256) |i| {
            const b: u8 = @intCast(i);
            if (i > 0 and boundary[i]) {
                cur += 1;
            }
            bc.class_of[i] = @intCast(cur);
            if (i == 0 or boundary[i]) {
                bc.rep_byte[cur] = b;
            }
        }
        bc.num_classes = cur + 1;
        return bc;
    }

    pub inline fn isNl(self: *const ByteClasses, cls: u16) bool {
        return self.rep_byte[cls] == '\n';
    }

    pub inline fn isWord(self: *const ByteClasses, cls: u16) bool {
        return types.isAsciiWord(self.rep_byte[cls]);
    }

    pub inline fn isUtf8Cont(self: *const ByteClasses, cls: u16) bool {
        return (self.rep_byte[cls] & 0xC0) == 0x80;
    }
};

pub const ByteNfa = struct {
    fwd: []FwdInst,
    fwd_start: u32,
    fwd_match: u32,
    rev_offsets: []u32,
    rev_edges: []RevEdge,
    byte_classes: ByteClasses,
    /// Approximate owned byte footprint of the byte NFA itself.
    mem_bytes: usize,

    pub fn deinit(self: *ByteNfa, gpa: std.mem.Allocator) void {
        gpa.free(self.fwd);
        gpa.free(self.rev_offsets);
        gpa.free(self.rev_edges);
    }
};

/// Swap forward zero-width assertions for reverse (right-to-left) scanning.
pub inline fn reverseAssert(kind: AssertKind) AssertKind {
    return switch (kind) {
        .start_text => .end_text,
        .end_text => .start_text,
        .start_line => .end_line,
        .end_line => .start_line,
        .word_boundary => .word_boundary,
        .not_word_boundary => .not_word_boundary,
    };
}

/// Lower a compiled scalar-value NFA program into forward + reverse UTF-8 byte NFAs.
pub fn build(gpa: std.mem.Allocator, prog: *const CompiledProgram) BuildError!ByteNfa {
    const m = prog.insts.len;
    if (m == 0) return error.ByteNfaTooLarge;

    var insts: std.ArrayList(FwdInst) = .empty;
    defer insts.deinit(gpa);

    // Reserve one entry slot per scalar NFA instruction [0..m-1] so every jmp /
    // split target is known upfront and resolves in O(1).
    if (m > max_byte_insts) return error.ByteNfaTooLarge;
    try insts.resize(gpa, m);
    for (insts.items) |*slot| slot.* = .{ .jmp = 0 };

    var suffix_map: std.AutoHashMapUnmanaged(SuffixKey, u32) = .empty;
    defer suffix_map.deinit(gpa);
    var roots: std.ArrayList(u32) = .empty;
    defer roots.deinit(gpa);
    var seqs: std.ArrayList(ByteSeq) = .empty;
    defer seqs.deinit(gpa);

    var fwd_match: u32 = @intCast(m - 1);

    for (prog.insts, 0..) |inst, idx| {
        const next_idx: u32 = if (idx + 1 < m) @intCast(idx + 1) else @intCast(m - 1);
        switch (inst) {
            .save => |slot| {
                insts.items[idx] = .{ .save = .{ .slot = slot, .next = next_idx } };
            },
            .jmp => |target| {
                insts.items[idx] = .{ .jmp = target };
            },
            .split => |sp| {
                insts.items[idx] = .{ .split = .{ .first = sp.first, .second = sp.second } };
            },
            .assert => |kind| {
                insts.items[idx] = .{ .assert = .{ .kind = kind, .next = next_idx } };
            },
            .match => {
                insts.items[idx] = .match;
                fwd_match = @intCast(idx);
            },
            .char => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
                if (n == 1) {
                    insts.items[idx] = .{ .byte_range = .{ .lo = buf[0], .hi = buf[0], .next = next_idx } };
                } else {
                    var target = next_idx;
                    var j: usize = n;
                    while (j > 1) {
                        j -= 1;
                        target = try appendInst(gpa, &insts, .{
                            .byte_range = .{ .lo = buf[j], .hi = buf[j], .next = target },
                        });
                    }
                    insts.items[idx] = .{ .byte_range = .{ .lo = buf[0], .hi = buf[0], .next = target } };
                }
            },
            .any_char => {
                const ranges = [_]Range{
                    .{ .lo = 0x0000, .hi = 0xD7FF },
                    .{ .lo = 0xE000, .hi = 0x10FFFF },
                };
                try compileRangesIntoSlot(gpa, &insts, &suffix_map, &roots, &seqs, @intCast(idx), next_idx, &ranges);
            },
            .any_char_not_nl => {
                const ranges = [_]Range{
                    .{ .lo = 0x0000, .hi = 0x0009 },
                    .{ .lo = 0x000B, .hi = 0xD7FF },
                    .{ .lo = 0xE000, .hi = 0x10FFFF },
                };
                try compileRangesIntoSlot(gpa, &insts, &suffix_map, &roots, &seqs, @intCast(idx), next_idx, &ranges);
            },
            .char_class => |cc| {
                const ranges = prog.ranges[cc.start .. cc.start + cc.len];
                try compileRangesIntoSlot(gpa, &insts, &suffix_map, &roots, &seqs, @intCast(idx), next_idx, ranges);
            },
        }
    }

    const fwd = try insts.toOwnedSlice(gpa);
    errdefer gpa.free(fwd);

    const byte_classes = ByteClasses.build(fwd);

    // Build CSR reverse NFA by counting incoming edges per state, then filling.
    const n_states = fwd.len;
    const rev_offsets = try gpa.alloc(u32, n_states + 1);
    errdefer gpa.free(rev_offsets);
    @memset(rev_offsets, 0);

    for (fwd) |inst| {
        switch (inst) {
            .byte_range => |br| rev_offsets[br.next + 1] += 1,
            .assert => |a| rev_offsets[a.next + 1] += 1,
            .jmp => |t| rev_offsets[t + 1] += 1,
            .save => |sv| rev_offsets[sv.next + 1] += 1,
            .split => |sp| {
                rev_offsets[sp.first + 1] += 1;
                rev_offsets[sp.second + 1] += 1;
            },
            .match => {},
        }
    }
    for (1..n_states + 1) |i| {
        rev_offsets[i] += rev_offsets[i - 1];
    }

    const total_edges = rev_offsets[n_states];
    const rev_edges = try gpa.alloc(RevEdge, total_edges);
    errdefer gpa.free(rev_edges);

    const cursors = try gpa.dupe(u32, rev_offsets[0..n_states]);
    defer gpa.free(cursors);

    for (fwd, 0..) |inst, u_usize| {
        const u: u32 = @intCast(u_usize);
        switch (inst) {
            .byte_range => |br| {
                const p = cursors[br.next];
                cursors[br.next] = p + 1;
                rev_edges[p] = .{ .byte_range = .{ .lo = br.lo, .hi = br.hi, .next = u } };
            },
            .assert => |a| {
                const p = cursors[a.next];
                cursors[a.next] = p + 1;
                rev_edges[p] = .{ .assert = .{ .kind = reverseAssert(a.kind), .next = u } };
            },
            .jmp => |t| {
                const p = cursors[t];
                cursors[t] = p + 1;
                rev_edges[p] = .{ .epsilon = u };
            },
            .save => |sv| {
                const p = cursors[sv.next];
                cursors[sv.next] = p + 1;
                rev_edges[p] = .{ .epsilon = u };
            },
            .split => |sp| {
                const p1 = cursors[sp.first];
                cursors[sp.first] = p1 + 1;
                rev_edges[p1] = .{ .epsilon = u };
                const p2 = cursors[sp.second];
                cursors[sp.second] = p2 + 1;
                rev_edges[p2] = .{ .epsilon = u };
            },
            .match => {},
        }
    }

    const mem_bytes =
        fwd.len * @sizeOf(FwdInst) +
        rev_offsets.len * @sizeOf(u32) +
        rev_edges.len * @sizeOf(RevEdge);

    return .{
        .fwd = fwd,
        .fwd_start = 0,
        .fwd_match = fwd_match,
        .rev_offsets = rev_offsets,
        .rev_edges = rev_edges,
        .byte_classes = byte_classes,
        .mem_bytes = mem_bytes,
    };
}

const SuffixKey = struct {
    lo: u8,
    hi: u8,
    next: u32,
};

fn appendInst(gpa: std.mem.Allocator, insts: *std.ArrayList(FwdInst), inst: FwdInst) BuildError!u32 {
    if (insts.items.len >= max_byte_insts) return error.ByteNfaTooLarge;
    const id: u32 = @intCast(insts.items.len);
    try insts.append(gpa, inst);
    return id;
}

fn compileRangesIntoSlot(
    gpa: std.mem.Allocator,
    insts: *std.ArrayList(FwdInst),
    suffix_map: *std.AutoHashMapUnmanaged(SuffixKey, u32),
    roots: *std.ArrayList(u32),
    seqs: *std.ArrayList(ByteSeq),
    slot_idx: u32,
    next_idx: u32,
    ranges: []const Range,
) BuildError!void {
    if (ranges.len == 0) {
        // Empty class (e.g. `[^\u{0}-\u{10FFFF}]`): impossible byte transition.
        // `0xFF` never occurs in valid UTF-8, so `[0xFF..0xFE]` or an unreachable
        // assert works; `lo = 1, hi = 0` never matches any byte.
        insts.items[slot_idx] = .{ .byte_range = .{ .lo = 1, .hi = 0, .next = next_idx } };
        return;
    }

    suffix_map.clearRetainingCapacity();
    roots.clearRetainingCapacity();
    seqs.clearRetainingCapacity();

    for (ranges) |r| {
        try splitScalarRangeToUtf8(gpa, r.lo, r.hi, seqs);
    }

    // Build suffix-merged DAG for each emitted UTF-8 byte sequence.
    for (seqs.items) |seq| {
        var target = next_idx;
        var j: usize = seq.len;
        while (j > 0) {
            j -= 1;
            const br = seq.ranges[j];
            const key = SuffixKey{ .lo = br.lo, .hi = br.hi, .next = target };
            if (suffix_map.get(key)) |existing| {
                target = existing;
            } else {
                const nid = try appendInst(gpa, insts, .{
                    .byte_range = .{ .lo = br.lo, .hi = br.hi, .next = target },
                });
                try suffix_map.put(gpa, key, nid);
                target = nid;
            }
        }
        // Append root if not already present (dedup).
        var dup = false;
        for (roots.items) |ex| {
            if (ex == target) {
                dup = true;
                break;
            }
        }
        if (!dup) try roots.append(gpa, target);
    }

    if (roots.items.len == 0) {
        insts.items[slot_idx] = .{ .byte_range = .{ .lo = 1, .hi = 0, .next = next_idx } };
    } else if (roots.items.len == 1) {
        insts.items[slot_idx] = .{ .jmp = roots.items[0] };
    } else {
        // Build right-skewed split tree from roots[0..len].
        var tail = roots.items[roots.items.len - 1];
        var k: usize = roots.items.len - 1;
        while (k > 1) {
            k -= 1;
            tail = try appendInst(gpa, insts, .{
                .split = .{ .first = roots.items[k], .second = tail },
            });
        }
        insts.items[slot_idx] = .{
            .split = .{ .first = roots.items[0], .second = tail },
        };
    }
}

fn utf8LenOfScalar(cp: u21) u8 {
    if (cp <= 0x7F) return 1;
    if (cp <= 0x7FF) return 2;
    if (cp <= 0xFFFF) return 3;
    return 4;
}

fn maxScalarOfUtf8Len(k: u8) u21 {
    return switch (k) {
        1 => 0x7F,
        2 => 0x7FF,
        3 => 0xFFFF,
        else => 0x10FFFF,
    };
}

/// Standard Cox / `regex-syntax` UTF-8 scalar range splitter.
/// Input `[lo, hi]` must be valid Unicode scalar values (`lo <= hi`, no surrogates).
pub fn splitScalarRangeToUtf8(
    gpa: std.mem.Allocator,
    lo_in: u21,
    hi_in: u21,
    out: *std.ArrayList(ByteSeq),
) error{OutOfMemory}!void {
    var stack: [32]Range = undefined;
    var sp: usize = 0;
    stack[sp] = .{ .lo = lo_in, .hi = hi_in };
    sp += 1;

    while (sp > 0) {
        sp -= 1;
        const cur = stack[sp];
        const start = cur.lo;
        const end = cur.hi;

        // Split across surrogate hole just in case a caller passed an unsplit range.
        if (start <= 0xDFFF and end >= 0xD800) {
            if (end > 0xDFFF) {
                stack[sp] = .{ .lo = 0xE000, .hi = end };
                sp += 1;
            }
            if (start < 0xD800) {
                stack[sp] = .{ .lo = start, .hi = 0xD7FF };
                sp += 1;
            }
            continue;
        }

        const k_start = utf8LenOfScalar(start);
        const k_end = utf8LenOfScalar(end);
        if (k_start != k_end) {
            const split_hi = maxScalarOfUtf8Len(k_start);
            stack[sp] = .{ .lo = split_hi + 1, .hi = end };
            sp += 1;
            stack[sp] = .{ .lo = start, .hi = split_hi };
            sp += 1;
            continue;
        }

        if (k_start == 1) {
            try out.append(gpa, .{
                .len = 1,
                .ranges = .{
                    .{ .lo = @intCast(start), .hi = @intCast(end) },
                    .{ .lo = 0, .hi = 0 },
                    .{ .lo = 0, .hi = 0 },
                    .{ .lo = 0, .hi = 0 },
                },
            });
            continue;
        }

        // Align continuation bit-groups (6 bits per trailing UTF-8 byte).
        var did_split = false;
        var n: u5 = 1;
        while (n < k_start) : (n += 1) {
            const mask: u21 = (@as(u21, 1) << (n * 6)) - 1;
            if ((start & ~mask) != (end & ~mask)) {
                if ((start & mask) != 0) {
                    const mid = start | mask;
                    stack[sp] = .{ .lo = mid + 1, .hi = end };
                    sp += 1;
                    stack[sp] = .{ .lo = start, .hi = mid };
                    sp += 1;
                    did_split = true;
                    break;
                }
                if ((end & mask) != mask) {
                    const mid = end & ~mask;
                    stack[sp] = .{ .lo = mid, .hi = end };
                    sp += 1;
                    stack[sp] = .{ .lo = start, .hi = mid - 1 };
                    sp += 1;
                    did_split = true;
                    break;
                }
            }
        }
        if (did_split) continue;

        var lo_bytes: [4]u8 = undefined;
        var hi_bytes: [4]u8 = undefined;
        const n_lo = std.unicode.utf8Encode(start, &lo_bytes) catch unreachable;
        const n_hi = std.unicode.utf8Encode(end, &hi_bytes) catch unreachable;
        if (std.debug.runtime_safety) std.debug.assert(n_lo == n_hi and n_lo == k_start);

        var seq = ByteSeq{
            .len = k_start,
            .ranges = .{
                .{ .lo = 0, .hi = 0 },
                .{ .lo = 0, .hi = 0 },
                .{ .lo = 0, .hi = 0 },
                .{ .lo = 0, .hi = 0 },
            },
        };
        for (0..k_start) |bi| {
            seq.ranges[bi] = .{ .lo = lo_bytes[bi], .hi = hi_bytes[bi] };
        }
        try out.append(gpa, seq);
    }
}

// ============================================================================
// Unit tests
// ============================================================================

const testing = std.testing;

fn seqsMatchUtf8(seqs: []const ByteSeq, bytes: []const u8) bool {
    for (seqs) |s| {
        if (s.len != bytes.len) continue;
        var ok = true;
        for (0..s.len) |i| {
            if (bytes[i] < s.ranges[i].lo or bytes[i] > s.ranges[i].hi) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

test "utf8_nfa: splitScalarRangeToUtf8 exact coverage across Unicode ranges" {
    const gpa = testing.allocator;
    const cases = [_]Range{
        .{ .lo = 0x0000, .hi = 0x007F },
        .{ .lo = 0x0080, .hi = 0x07FF },
        .{ .lo = 0x0041, .hi = 0x0456 },
        .{ .lo = 0x07FE, .hi = 0x0805 },
        .{ .lo = 0x0805, .hi = 0xD7FA },
        .{ .lo = 0xD700, .hi = 0xE100 },
        .{ .lo = 0xFF00, .hi = 0x10100 },
        .{ .lo = 0x0000, .hi = 0x10FFFF },
    };

    for (cases) |c| {
        var seqs: std.ArrayList(ByteSeq) = .empty;
        defer seqs.deinit(gpa);
        try splitScalarRangeToUtf8(gpa, c.lo, c.hi, &seqs);

        // Verify boundary codepoints + strided full-space sweep.
        const probes = [_]u21{
            0x0000, 0x000A, 0x0040, 0x0041, 0x007F, 0x0080, 0x0123, 0x0456, 0x0457,
            0x07FD, 0x07FE, 0x07FF, 0x0800, 0x0805, 0x0806, 0xD700, 0xD7FA, 0xD7FB,
            0xD7FF, 0xE000, 0xE100, 0xE101, 0xFF00, 0xFFFF, 0x10000, 0x10100, 0x10101,
            0x10FFFF,
        };
        for (probes) |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            const expected = cp >= c.lo and cp <= c.hi;
            try testing.expectEqual(expected, seqsMatchUtf8(seqs.items, buf[0..n]));
        }

        // Dense check around boundaries and full strided sweep of all 1.1M scalars.
        var cp: u32 = 0;
        while (cp <= 0x10FFFF) : (cp += 97) {
            if (cp >= 0xD800 and cp <= 0xDFFF) continue;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch unreachable;
            const expected = cp >= c.lo and cp <= c.hi;
            try testing.expectEqual(expected, seqsMatchUtf8(seqs.items, buf[0..n]));
        }
    }
}
