//! Unit tests for Phase 2C table-fallback-v1 CFG gate, lifetime proof,
//! explicit cyclic-lifetime refusal, and standalone ELF emission.
const std = @import("std");
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const cfg = @import("table_fallback_cfg.zig");
const proof = @import("table_fallback_proof.zig");
const table_fallback = @import("table_fallback.zig");
const Options = @import("passes.zig").Options;

fn compileSource(gpa: std.mem.Allocator, source: [:0]const u8, failure: *proof.FailureInfo) !?[]u8 {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var opts = Options{};
    return table_fallback.compile(gpa, chunk.proto, "test.lua", &opts, failure);
}

fn analyzeSource(gpa: std.mem.Allocator, source: [:0]const u8) !struct {
    has_scratch: bool,
    has_owned_parent: bool,
    has_transfer_drop: bool,
    sites: usize,
} {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    try std.testing.expect(budget.needs_dynamic_table);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var f_info = proof.FailureInfo{};
    const prog = try proof.analyze(arena.allocator(), chunk.proto, budget, &f_info);
    var has_scratch = false;
    var has_owned_parent = false;
    var has_transfer_drop = false;
    for (prog.sites) |s| {
        if (s.lifetime == .loop_scratch) has_scratch = true;
        if (s.owns_children) has_owned_parent = true;
    }
    for (prog.protos[0].move_action) |ma| {
        if (ma == .transfer_drop_dst) has_transfer_drop = true;
    }
    return .{
        .has_scratch = has_scratch,
        .has_owned_parent = has_owned_parent,
        .has_transfer_drop = has_transfer_drop,
        .sites = prog.sites.len,
    };
}

test "table_fallback: pure top-level bool array does NOT intercept pinned legacy images" {
    const src =
        \\local n = tonumber(arg[1]) or 10
        \\local dirty = {}
        \\for i = 1, n do dirty[i] = false end
        \\for i = 1, n do dirty[i] = true end
        \\local c = 0
        \\for i = 1, n do if dirty[i] then c = c + 1 end end
        \\print(c)
    ;
    var diags = Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    var tree = try parser.parse(std.testing.allocator, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(std.testing.allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(std.testing.allocator, &heap, src, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    try std.testing.expect(!budget.needs_dynamic_table);
}

test "table_fallback: explicit UnprovedTableLifetime refusal on cyclic table references" {
    const src =
        \\local a = {}
        \\local b = {}
        \\a.next = b
        \\b.next = a
        \\print(a.next == b)
    ;
    var failure = proof.FailureInfo{};
    try std.testing.expectError(error.UnprovedTableLifetime, compileSource(std.testing.allocator, src, &failure));
    try std.testing.expectEqualStrings("cyclic_table_lifetime", failure.op);
    try std.testing.expect(failure.line >= 1);
}

test "table_fallback: self-cycle refused with UnprovedTableLifetime" {
    const src =
        \\local a = {}
        \\a.self = a
        \\print(a.self == a)
    ;
    var failure = proof.FailureInfo{};
    try std.testing.expectError(error.UnprovedTableLifetime, compileSource(std.testing.allocator, src, &failure));
    try std.testing.expectEqualStrings("cyclic_table_lifetime", failure.op);
}

test "table_fallback: lifetime classification (loop_scratch, owned_child, transfer_drop_dst)" {
    // 1. Loop-local scratch table
    const scratch_src =
        \\local n = tonumber(arg[1]) or 100
        \\local total = 0
        \\for i = 1, n do
        \\  local t = {}
        \\  t["k"] = i
        \\  t[-i] = i * 2
        \\  total = total + t["k"] + t[-i]
        \\end
        \\print(total)
    ;
    const r1 = try analyzeSource(std.testing.allocator, scratch_src);
    try std.testing.expect(r1.has_scratch);

    // 2. Unique owned child overwritten in parent table
    const owned_src =
        \\local n = tonumber(arg[1]) or 100
        \\local state = {}
        \\local acc = 0
        \\for i = 1, n do
        \\  local cur = {}
        \\  cur[1] = i
        \\  cur["v"] = i + 1
        \\  state["cur"] = cur
        \\  acc = acc + state["cur"][1]
        \\end
        \\print(acc)
    ;
    const r2 = try analyzeSource(std.testing.allocator, owned_src);
    try std.testing.expect(r2.has_owned_parent);

    // 3. Unique variable ownership transfer (growing_replaced_tables pattern)
    const replace_src =
        \\local current = {}
        \\local total = 0
        \\for stage = 1, 4 do
        \\  local next_table = {}
        \\  for i = 1, stage * 10 do
        \\    next_table[i] = i * stage
        \\  end
        \\  current = next_table
        \\  total = total + current[stage]
        \\end
        \\print(total)
    ;
    const r3 = try analyzeSource(std.testing.allocator, replace_src);
    try std.testing.expect(r3.has_transfer_drop);
}

test "table_fallback: emits standalone x86-64-v3 image for mixed-key dynamic table" {
    const src =
        \\local t = {}
        \\t[1] = 10
        \\t[-5] = 20
        \\t[true] = 30
        \\t["hi"] = 40
        \\t[2.5] = 50
        \\print(t[1.0], t[-5], t[true], t["hi"], t[2.5], #t)
    ;
    var failure = proof.FailureInfo{};
    const code = (try compileSource(std.testing.allocator, src, &failure)).?;
    defer std.testing.allocator.free(code);
    try std.testing.expect(code.len > 1000);
}

test "table_fallback: aliasing & captured child disables owns_children soundly and compiles" {
    const src =
        \\local p1 = {}
        \\p1[1] = { x = 100 }
        \\local keep = p1[1]
        \\p1[1] = { x = 999 }
        \\local p2 = {}
        \\local s = { x = 42 }
        \\p2[1] = s
        \\p2[2] = s
        \\p2[1] = { x = 7 }
        \\local p3 = {}
        \\p3[1] = { x = 55 }
        \\p3[1] = p3[1]
        \\local p4 = {}
        \\local cap = { x = 10 }
        \\p4[1] = cap
        \\local function rc() return cap.x end
        \\p4[1] = { x = 20 }
        \\print(keep.x, p1[1].x, p2[1].x, p2[2].x, p3[1].x, rc(), p4[1].x)
    ;
    const r = try analyzeSource(std.testing.allocator, src);
    try std.testing.expect(!r.has_owned_parent);
    var failure = proof.FailureInfo{};
    const code = (try compileSource(std.testing.allocator, src, &failure)).?;
    defer std.testing.allocator.free(code);
    try std.testing.expect(code.len > 1000);
}
