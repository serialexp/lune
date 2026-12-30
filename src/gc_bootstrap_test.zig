const testing = @import("std").testing;
const Vm = @import("interp.zig").Vm;
const Value = @import("value.zig").Value;
const util = @import("interp_testutil.zig");
const kf = @import("keyframeser.zig");
const gpa = testing.allocator;

fn compare(a: *Vm, b: *Vm) !void {
    // The diagnostic lifetime count is not part of a keyframe.
    const before_a = a.heap.collections;
    const before_b = b.heap.collections;
    a.collect();
    b.collect();
    try testing.expectEqual(before_a + 1, a.heap.collections);
    try testing.expectEqual(before_b + 1, b.heap.collections);
    try testing.expectEqual(b.heap.next_gc, a.heap.next_gc);
    try testing.expectEqual(b.heap.object_count, a.heap.object_count);
    try testing.expectEqual(b.heap.strtab_count, a.heap.strtab_count);
    const left = try kf.encodeSnapshot(gpa, a);
    defer gpa.free(left);
    const right = try kf.encodeSnapshot(gpa, b);
    defer gpa.free(right);
    try testing.expectEqualSlices(u8, right, left);
}

test "doc 98: bootstrap collection equals ordinary through aliases, revocation and restore" {
    var a = try Vm.init(gpa);
    defer a.deinit();
    var b = try Vm.init(gpa);
    defer b.deinit();
    b.heap.bootstrap.pending = false;
    try compare(&a, &b);
    const initial = a.heap.bootstrap.tables;
    try testing.expect(initial > 1 and a.heap.bootstrap.objects > 100);
    try testing.expect(a.heap.bootstrap.valid);
    try compare(&a, &b);
    for ([_]*Vm{ &a, &b }) |vm| {
        const math = try vm.getOrCreateModuleTable("math");
        const key = try vm.heap.internValue("sin");
        const old = math.get(key);
        _ = try vm.heap.displayNumber(old.asHeap());
        try vm.globals.set(gpa, try vm.heap.internValue("alias"), old);
        var hint: u32 = math.hash.liveSlotOf(key).?;
        try math.setHinted(gpa, key, try vm.heap.internValue("replacement"), &hint);
        math.metatable = try vm.heap.newTable();
        _ = try vm.heap.intern("garbage");
    }
    try compare(&a, &b);
    try testing.expectEqual(initial - 1, a.heap.bootstrap.tables);
    try testing.expect(a.heap.lookupInterned("garbage") == null);
    try testing.expect(a.heap.lookupInterned("replacement") != null);
    for ([_]*Vm{ &a, &b }) |vm| {
        try vm.globals.set(gpa, try vm.heap.internValue("alias"), Value.nil());
        const key = try vm.heap.internValue("table");
        const pkg = try vm.getOrCreateModuleTable("package");
        const loaded = @import("table.zig").Table.fromHeader(pkg.get(try vm.heap.internValue("loaded")).asHeap());
        try loaded.set(gpa, key, Value.nil());
        try vm.globals.set(gpa, key, Value.nil());
    }
    try compare(&a, &b);
    try testing.expect(a.heap.bootstrap.tables < initial - 1);
    try compare(&a, &b);
    const image = try kf.encodeSnapshot(gpa, &a);
    defer gpa.free(image);
    const restored = try kf.restore(gpa, image, .of(""), .base());
    defer {
        restored.deinit();
        gpa.destroy(restored);
    }
    try compare(&a, restored);
}

test "doc 98: direct field and dynamic hash stores, array and metatable edges in every mode" {
    try util.expectProgramTuned(
        \\collect()
        \\math[1] = { n = 3 }
        \\setmetatable(math, { __index = { n = 4 } })
        \\collect()
        \\print(math[1].n, math.n)
        \\local function put(t, k, v) t[k] = v end
        \\local t = { pi = 1 }
        \\for i=1,100 do put(i < 90 and t or math, "pi", i) end
        \\collect()
        \\string.rep = { n = 9 }
        \\put(table, "insert", { n = 8 })
        \\collect()
        \\print(math.pi, string.rep.n, table.insert.n)
    , "3\t4\n100\t9\t8\n", .{ .setup = util.installCollect });
}
test "doc 98: failed reserve leaves bootstrap pending; image OOM falls back to full intern rebuild" {
    var failing = testing.FailingAllocator.init(gpa, .{});
    var vm = try Vm.init(failing.allocator());
    defer vm.deinit();
    failing.fail_index = failing.alloc_index;
    vm.collect();
    try testing.expectEqual(0, vm.heap.collections);
    try testing.expect(vm.heap.bootstrap.pending);
    failing.fail_index += 1;
    vm.collect();
    try testing.expectEqual(1, vm.heap.collections);
    try testing.expect(!vm.heap.bootstrap.valid and vm.heap.bootstrap.objects != 0);
    const key = vm.heap.lookupInterned("sin").?;
    vm.collect();
    try testing.expectEqual(key, vm.heap.lookupInterned("sin").?);
    failing.fail_index = @import("std").math.maxInt(usize);
    vm.collect();
    try testing.expect(vm.heap.bootstrap.valid);
}
