//! Emission of nonmoving size classes. The process owns only generated code,
//! anonymous slabs and a private frame; no allocator or VM symbol is linked.
const std = @import("std");
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
const V = @import("machine.zig").ValueCode;
const call = @import("stream.zig").call;
const A = x.Assembler;
const Label = x.Label;
// Object offsets 0..23 retain the dense array ABI. Follow only initialized
// tagged slots [data,end); mark before pushing to prevent cyclic re-entry.
pub const mark = 24;
pub const link = 32;
pub const end = 40;
pub const display_id = 48;
pub const identity = 56;
pub const header = 64;
pub const tag = 6;
const classes = 6;
const Class = struct { slabs: i32, free: i32, stride: i32 };
const abi = @import("abi.zig");
const Site = struct { row: []const u64, label: Label };
pub const Heap = struct {
    base: i32,
    slab: i32,
    stress: bool,
    general: bool,
    sites: []Site,
    cursor: usize = 0,
    globals: ir.Id,
    collect: Label,
    trace: Label,
    used: [classes]bool = @splat(false),
    pub const space = 64 + classes * 16;
    pub const budget = 0;
    const grey = 8;
    const serial = 16;
    pub const retry = 24;
    pub const display = 32;
    const live = 40;
    fn class(h: Heap, i: usize) Class {
        const slot = h.base + 64 + @as(i32, @intCast(i)) * 16;
        return .{ .slabs = slot, .free = slot + 8, .stride = @as(i32, 128) << @intCast(i) };
    }
    fn appendSites(a: *A, g: *const ir.Graph, sites: *std.ArrayList(Site)) !void {
        var points: std.ArrayList(usize) = .empty;
        for (g.blocks.items) |b| for (b.first..b.end) |i| {
            const op = g.ops.items[i];
            if (op == .environment or (op == .invoke and op.invoke.collects) or op == .store_tail or (op == .array and op.array.managed) or (g.general and (op == .store or op == .set_field))) try points.append(g.arena, i);
        };
        if (points.items.len == 0) return;
        const maps = try @import("roots.zig").maps(g, points.items);
        const width = (g.count + 63) / 64;
        for (0..points.items.len) |i| try sites.append(g.arena, .{ .row = maps[i * width ..][0..width], .label = try a.label() });
    }
    pub fn init(a: *A, g: *const ir.Graph, base: i32) !?Heap {
        var sites: std.ArrayList(Site) = .empty;
        if (g.bodies.len == 0) try appendSites(a, g, &sites) else for (g.bodies) |b| try appendSites(a, b.graph, &sites);
        if (sites.items.len == 0 and !g.general) return null;
        for (0..space / 8) |i| try a.movMemImm32(.r15, base + @as(i32, @intCast(i * 8)), 0);
        try a.movMemImm32(.r15, base + budget, 65536);
        return .{ .base = base, .sites = sites.items, .globals = g.globals, .slab = g.options.slab_bytes, .stress = g.options.stress_gc, .general = g.general, .collect = try a.label(), .trace = try a.label() };
    }
    pub fn storeMap(h: *Heap, v: V) !void {
        const site = h.sites[h.cursor];
        h.cursor += 1;
        try h.spill(v, site);
    }
    fn publish(h: *Heap, v: V, site: Site) !void {
        try h.spill(v, site);
        try call(v.a, h.collect);
    }
    fn spill(_: *Heap, v: V, site: Site) !void {
        // Only allocated register homes need spilling; the collector never
        // writes through a root, and preserves all callee-saved homes.
        const a = v.a;
        for (site.row, 0..) |mask, word| {
            var bits = mask;
            while (bits != 0) : (bits &= bits - 1) {
                const id: ir.Id = @intCast(word * 64 + @ctz(bits));
                if (v.homes[id]) |r| try a.movMemReg(.rbp, V.offset(id), r);
                if (v.xmm[id]) |r| try a.movsdMemReg(.rbp, V.offset(id), r);
            }
        }
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x05 });
        try a.recordFixup(site.label);
        try a.movMemReg(.rbp, abi.map, .rax);
        try a.movMemImm32(.rbp, abi.words, @intCast(site.row.len));
    }
    pub fn create(h: *Heap, v: V, dst: ir.Id, capacity: u32, fields: u32, fail: Label) !void {
        const a = v.a;
        const site = h.sites[h.cursor];
        h.cursor += 1;
        const bytes = header + (capacity + fields + 1) * 16;
        var i: usize = 0;
        while (i < classes and h.class(i).stride < bytes) i += 1;
        if (i == classes) return error.UnsupportedLargeObject;
        h.used[i] = true;
        const c = h.class(i);
        const attempt = try a.label();
        const bump = try a.label();
        const refill = try a.label();
        const mapped = try a.label();
        const ready = try a.label();
        try a.movMemImm32(.r15, h.base + retry, 0);
        if (!h.stress) {
            try a.cmpQwordMemImm32(.r15, h.base + budget, 0);
            try a.jcc(.g, attempt);
        }
        try h.publish(v, site);
        a.bind(attempt);
        try a.movRegMem(.rax, .r15, c.free);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.e, bump);
        try a.movRegMem(.rcx, .rax, link);
        try a.movMemReg(.r15, c.free, .rcx);
        try a.jmp(ready);
        a.bind(bump);
        try a.movRegMem(.rdx, .r15, c.slabs);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, refill);
        const take = try a.label();
        a.bind(take);
        try a.movRegMem(.rax, .rdx, 8);
        try a.cmpRegMem(.rax, .rdx, 16);
        try a.jcc(.ae, refill);
        try a.movRegReg(.rcx, .rax);
        try a.addRegImm32(.rcx, c.stride);
        try a.movMemReg(.rdx, 8, .rcx);
        try a.jmp(ready);
        a.bind(refill);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rsi, @intCast(h.slab));
        try a.movRegImm32(.rdx, 3);
        // Each class allocates from a single active slab until exhausted.
        try a.movRegImm32(.r10, 0x22);
        try a.movRegImm64(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try a.movRegImm32(.rax, 9);
        try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ge, mapped);
        try a.cmpQwordMemImm32(.r15, h.base + retry, 0);
        try a.jcc(.ne, fail);
        try a.movMemImm32(.r15, h.base + retry, 1);
        try h.publish(v, site);
        try a.jmp(attempt);
        a.bind(mapped);
        try a.movRegReg(.rdx, .rax);
        try a.movRegMem(.rcx, .r15, c.slabs);
        try a.movMemReg(.rdx, 0, .rcx);
        try a.movMemReg(.r15, c.slabs, .rdx);
        try a.addRegImm32(.rax, 64);
        try a.movMemReg(.rdx, 8, .rax);
        try a.addRegImm32(.rax, @divFloor(h.slab - 64, c.stride) * c.stride);
        try a.movMemReg(.rdx, 16, .rax);
        try a.jmp(take);
        a.bind(ready);
        try a.movRegImm32(.rcx, @intCast(c.stride));
        try a.subMemReg(.r15, h.base + budget, .rcx);
        try h.assignIdentity(a);
        try a.movMemImm32(.rax, 0, 0);
        try a.movMemImm32(.rax, 8, @intCast(capacity));
        try a.movMemImm32(.rax, mark, 0);
        try a.movMemImm32(.rax, display_id, 0);
        try a.movRegReg(.rdi, .rax);
        try a.addRegImm32(.rdi, header);
        try a.movMemReg(.rax, 16, .rdi);
        try v.write(dst, .rax);
        try v.tag(dst, tag);
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, (capacity + fields + 1) * 2);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xab }); // rep stosq
        try v.read(dst, .rax);
        try a.movMemReg(.rax, end, .rdi);
    }
    fn assignIdentity(h: Heap, a: *A) !void {
        try a.movRegMem(.rcx, .r15, h.base + serial);
        try a.addRegImm32(.rcx, 1);
        try a.movMemReg(.r15, h.base + serial, .rcx);
        try a.movMemReg(.rax, identity, .rcx);
    }
    // rsi walks a tagged range, rdi points one past it. Enqueue only
    // managed references. The mark remains set until the sweep pass.
    fn shade(h: Heap, a: *A) !void {
        const skip = try a.label();
        try a.cmpQwordMemImm32(.rax, mark, 0);
        try a.jcc(.ne, skip);
        try a.movMemImm32(.rax, mark, 1);
        try a.movRegMem(.rcx, .r15, h.base + grey);
        try a.movMemReg(.rax, link, .rcx);
        try a.movMemReg(.r15, h.base + grey, .rax);
        a.bind(skip);
    }
    fn sweep(h: Heap, a: *A, c: Class) !void {
        const slab = try a.label();
        const next = try a.label();
        const recycled = try a.label();
        const advance = try a.label();
        const keep = try a.label();
        const done = try a.label();
        try a.movMemImm32(.r15, c.free, 0);
        try a.movRegReg(.r8, .r15);
        try a.addRegImm32(.r8, c.slabs);
        a.bind(slab);
        try a.movRegMem(.rdi, .r8, 0);
        try a.cmpRegImm32(.rdi, 0);
        try a.jcc(.e, done);
        try a.movRegMem(.r9, .r15, c.free);
        try a.movRegMem(.rdx, .rdi, 8);
        try a.movRegReg(.rsi, .rdi);
        try a.addRegImm32(.rsi, 64);
        try a.xorRegReg(.r10, .r10);
        a.bind(next);
        try a.subRegImm32(.rdx, c.stride);
        try a.cmpQwordMemImm32(.rdx, mark, 0);
        try a.jcc(.e, recycled);
        try a.movMemImm32(.rdx, mark, 0);
        if (h.general) try a.addRegMem(.r10, .rdx, @import("table_probe.zig").mapped);
        try a.addRegImm32(.r10, c.stride);
        try a.jmp(advance);
        a.bind(recycled);
        if (h.general) {
            const mapped = @import("table_probe.zig").mapped;
            const local = try a.label();
            try a.cmpQwordMemImm32(.rdx, mapped, 0);
            try a.jcc(.e, local);
            try a.push(.rdi);
            try a.push(.rsi);
            try a.movRegMem(.rdi, .rdx, 16);
            try a.movRegMem(.rsi, .rdx, mapped);
            try a.movMemImm32(.rdx, mapped, 0);
            try a.movRegImm32(.rax, 11);
            try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
            try a.pop(.rsi);
            try a.pop(.rdi);
            a.bind(local);
        }
        try a.movRegMem(.rax, .r15, c.free);
        try a.movMemReg(.rdx, link, .rax);
        try a.movMemReg(.r15, c.free, .rdx);
        a.bind(advance);
        try a.cmpRegReg(.rdx, .rsi);
        try a.jcc(.a, next);
        try a.cmpRegImm32(.r10, 0);
        try a.jcc(.ne, keep);
        // Roll back the slab's free-list segment before releasing its pages.
        try a.movMemReg(.r15, c.free, .r9);
        try a.movRegMem(.rax, .rdi, 0);
        try a.movMemReg(.r8, 0, .rax);
        try a.movRegImm32(.rax, 11);
        try a.movRegImm32(.rsi, @intCast(h.slab));
        try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
        try a.jmp(slab);
        a.bind(keep);
        try a.addMemReg(.r15, h.base + live, .r10);
        try a.movRegReg(.r8, .rdi);
        try a.jmp(slab);
        a.bind(done);
    }
    // rdi one past the first descending value, r8 number of tagged values.
    fn span(h: Heap, a: *A) !void {
        const loop = try a.label();
        const done = try a.label();
        const skip = try a.label();
        try a.cmpRegImm32(.r8, 0);
        try a.jcc(.e, done);
        a.bind(loop);
        try a.subRegImm32(.rdi, 16);
        try a.cmpQwordMemImm32(.rdi, 8, tag);
        try a.jcc(.b, skip);
        try a.movRegMem(.rax, .rdi, 0);
        try h.shade(a);
        a.bind(skip);
        try a.subRegImm32(.r8, 1);
        try a.jcc(.ne, loop);
        a.bind(done);
    }
    pub fn emit(h: Heap, a: *A, ranges: *@import("code_map.zig").Map) !void {
        a.bind(h.collect);
        try a.movMemImm32(.r15, h.base + live, 0);
        if (h.globals != 0) {
            try a.movRegReg(.rdi, .r15);
            try a.movRegImm32(.r8, h.globals);
            try h.span(a);
        }
        const frame = try a.label();
        try a.movRegReg(.r10, .rbp);
        a.bind(frame);
        try a.movRegMem(.rdi, .r10, abi.tail_ptr);
        try a.movRegMem(.r8, .r10, abi.tail_count);
        try h.span(a);
        try a.movRegMem(.rsi, .r10, abi.map);
        try a.movRegReg(.rdi, .r10);
        try a.movRegMem(.r8, .r10, abi.words);
        try a.movRegReg(.rax, .r8);
        try a.shlRegImm8(.rax, 3);
        try a.addMemReg(.r15, h.base + live, .rax);
        const word = try a.label();
        const bit = try a.label();
        const skip = try a.label();
        a.bind(word);
        try a.movRegMem(.rdx, .rsi, 0);
        try a.movRegImm32(.r9, 64);
        a.bind(bit);
        try a.subRegImm32(.rdi, 16);
        try a.shrRegImm8(.rdx, 1);
        try a.jcc(.ae, skip);
        try a.cmpQwordMemImm32(.rdi, 8, tag);
        try a.jcc(.b, skip);
        try a.movRegMem(.rax, .rdi, 0);
        try h.shade(a);
        a.bind(skip);
        try a.subRegImm32(.r9, 1);
        try a.jcc(.ne, bit);
        try a.addRegImm32(.rsi, 8);
        try a.subRegImm32(.r8, 1);
        try a.jcc(.ne, word);
        try a.movRegMem(.r10, .r10, abi.parent);
        try a.cmpRegImm32(.r10, 0);
        try a.jcc(.ne, frame);
        a.bind(h.trace);
        const sweep_start = try a.label();
        const slot = try a.label();
        const step = try a.label();
        try a.movRegMem(.rdx, .r15, h.base + grey);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, sweep_start);
        try a.movRegMem(.rax, .rdx, link);
        try a.movMemReg(.r15, h.base + grey, .rax);
        try a.movRegMem(.rsi, .rdx, 16);
        try a.movRegMem(.rdi, .rdx, end);
        a.bind(slot);
        try a.cmpRegReg(.rsi, .rdi);
        try a.jcc(.ae, h.trace);
        try a.cmpQwordMemImm32(.rsi, 8, tag);
        try a.jcc(.b, step);
        try a.movRegMem(.rax, .rsi, 0);
        try h.shade(a);
        a.bind(step);
        try a.addRegImm32(.rsi, 16);
        try a.jmp(slot);
        a.bind(sweep_start);
        for (h.used, 0..) |used, i| if (used) try h.sweep(a, h.class(i));
        try a.movRegMem(.rax, .r15, h.base + live);
        try a.movRegImm32(.rcx, 65536);
        try a.cmpRegReg(.rax, .rcx);
        try a.cmovccRegReg(.b, .rax, .rcx);
        try a.movMemReg(.r15, h.base + budget, .rax);
        try a.ret();
        try ranges.end(.shared, a.code.items.len);
        for (h.sites) |s| {
            a.bind(s.label);
            try a.code.appendSlice(a.gpa, std.mem.sliceAsBytes(s.row));
        }
        try ranges.end(.maps, a.code.items.len);
    }
};
