//! Periodic byte-level RAW dependencies over allocated machine programs.
const std = @import("std");
const machine = @import("machine.zig");
const x = @import("../src/x64.zig");

pub const Space = union(enum) {
    gp: x.Reg,
    vec: u4,
    wire,
    values,
    out,
    checksum,
    stack,
    constants,
    cf,
    zf,

    pub fn eql(self: Space, other: Space) bool {
        const Tag = @typeInfo(Space).@"union".tag_type.?;
        if (@as(Tag, self) != @as(Tag, other)) return false;
        return switch (self) {
            .gp => |reg| reg == other.gp,
            .vec => |reg| reg == other.vec,
            else => true,
        };
    }
};
pub const Role = enum {
    address,
    stack_pointer,
    return_address,
    condition,
    zero,
    implicit,
    source,
    low,
    high,
    quotient,
    remainder,
    tied,
    result,
    undefined,
    flags,
};
pub const Slice = struct { space: Space, start: u32, size: u8, role: Role };
pub const Op = enum {
    mov,
    movbe,
    vmovd,
    vmovq,
    vmovdqu,
    vmovdqa,
    vpshufb,
    vpxor,
    vpor,
    vptest,
    add,
    imul,
    sub,
    shl,
    cmp,
    bswap,
    cmovb,
    xor,
    mul,
    div,
    jne,
    call,
    ret,
    vzeroupper,
};
pub const Operation = struct { op: Op, reads: []const Slice, writes: []const Slice };
pub const Input = struct { consumer: u8, input: u8, space: Space, start: u32, size: u8 };
pub const Edge = struct {
    consumer: u8,
    input: u8,
    space: Space,
    start: u32,
    size: u8,
    producer: u8,
    output: u8,
    distance: u1,
};
pub const Graph = struct {
    operations: []const Operation,
    /// Ordered by (consumer, input, start); producer/output index operations/writes.
    edges: []const Edge,
    invariants: []const Input,
    body_range: [2]usize,
    allocator: std.mem.Allocator,
    operands: []const Slice,
    edge_offsets: [max_operations + 1]u16,

    pub fn predecessors(self: *const Graph, consumer: usize) []const Edge {
        if (consumer >= self.operations.len) return &.{};
        return self.edges[self.edge_offsets[consumer]..self.edge_offsets[consumer + 1]];
    }

    pub fn deinit(self: *Graph) void {
        self.allocator.free(self.invariants);
        self.allocator.free(self.edges);
        self.allocator.free(self.operands);
        self.allocator.free(self.operations);
        self.* = undefined;
    }
};
// The ten-op measured SysV caller is part of every period, not extra body IR.
const prefix_len = 6;
const suffix_len = 4;
pub const max_operations = @as(machine.Program, .{}).ops.len + prefix_len + suffix_len;
const max_operands = 16; // VZEROUPPER writes one span in every YMM register.

// Logical, not mapped addresses. Match direct.trace's resolved pool addresses
// without needing encodings, RIPs, or the size of the body.
const mask_address = 0x488800;
const magic_address = mask_address + 32;
const divisor_address = magic_address + 8;

const Buffer = struct {
    ops: [max_operations]Operation = undefined,
    parts: [max_operations * max_operands]Slice = undefined,
    nops: usize = 0,
    nparts: usize = 0,

    fn append(self: *Buffer, op: Op, reads: []const Slice, writes: []const Slice) void {
        const mid = self.nparts + reads.len;
        const end = mid + writes.len;
        @memcpy(self.parts[self.nparts..mid], reads);
        @memcpy(self.parts[mid..end], writes);
        self.ops[self.nops] = .{
            .op = op,
            .reads = self.parts[self.nparts..mid],
            .writes = self.parts[mid..end],
        };
        self.nops += 1;
        self.nparts = end;
    }

    fn materialize(self: *const Buffer, ops: []Operation, parts: []Slice) void {
        @memcpy(parts, self.parts[0..self.nparts]);
        var offset: usize = 0;
        for (ops, self.ops[0..self.nops]) |*dst, src| {
            const mid = offset + src.reads.len;
            const end = mid + src.writes.len;
            dst.* = .{ .op = src.op, .reads = parts[offset..mid], .writes = parts[mid..end] };
            offset = end;
        }
    }
};

fn span(space: Space, start: u32, size: u8, role: Role) Slice {
    return .{ .space = space, .start = start, .size = size, .role = role };
}
fn gp(reg: x.Reg, size: u8, role: Role) Slice {
    return span(.{ .gp = reg }, 0, size, role);
}
fn vec(reg: u4, size: u8, role: Role) Slice {
    return span(.{ .vec = reg }, 0, size, role);
}
fn upper(part: Slice, full_size: u8) Slice {
    return span(part.space, part.size, full_size - part.size, .zero);
}
fn gpMove(buf: *Buffer, dst: x.Reg, src: x.Reg, size: u8) void {
    const write = gp(dst, size, .result);
    const outputs = [2]Slice{ write, upper(write, 8) };
    buf.append(.mov, &.{gp(src, size, .source)}, outputs[0..if (size == 4) 2 else 1]);
}
fn stackBoundary(buf: *Buffer, op: enum { call, ret }) void {
    const address = gp(.rsp, 8, .address);
    const rsp = gp(.rsp, 8, .stack_pointer);
    const slot = span(.stack, 0, 8, .return_address);
    switch (op) {
        .call => buf.append(.call, &.{address}, &.{ rsp, slot }),
        .ret => buf.append(.ret, &.{ address, slot }, &.{rsp}),
    }
}
const condition = span(.zf, 0, 1, .condition);
const flags = [2]Slice{ span(.cf, 0, 1, .flags), span(.zf, 0, 1, .flags) };
const zf_undefined = span(.zf, 0, 1, .undefined);
const cf_undefined = span(.cf, 0, 1, .undefined);

fn callerPrefix(buf: *Buffer) void {
    gpMove(buf, .r8, .r15, 8);
    gpMove(buf, .rcx, .rbx, 4);
    gpMove(buf, .rdx, .r14, 8);
    gpMove(buf, .rsi, .r12, 8);
    gpMove(buf, .rdi, .r13, 8);
    stackBoundary(buf, .call);
}
fn callerSuffix(buf: *Buffer) void {
    buf.append(.cmp, &.{gp(.rax, 4, .source)}, &flags);
    buf.append(.jne, &.{condition}, &.{});
    const low = gp(.rbx, 4, .result);
    buf.append(.sub, &.{gp(.rbx, 4, .tied)}, &.{ low, upper(low, 8), flags[0], flags[1] });
    buf.append(.jne, &.{condition}, &.{});
}

const Lower = struct {
    p: *const machine.Program,
    allocation: *const machine.Allocation,

    fn reg(self: Lower, id: ?machine.Id, bank: machine.Bank) !u4 {
        const v = id orelse return error.MissingOperand;
        if (v >= self.p.count or self.p.values[v].bank != bank) return error.BadAssignment;
        return self.allocation[v];
    }
    fn gpr(self: Lower, id: ?machine.Id) !x.Reg {
        return @fromBackingInt(try self.reg(id, .gp));
    }
    fn vector(self: Lower, id: ?machine.Id, size: u8, role: Role) !Slice {
        return vec(try self.reg(id, .vec), size, role);
    }
};

const Memory = struct {
    address: Slice,
    data: Slice,
};
fn memory(inst: machine.Inst, size: u8, role: Role) !Memory {
    const mem = inst.mem orelse return error.MissingOperand;
    const space: Space = switch (mem.base) {
        .rdi => .wire,
        .rsi => .values,
        .rdx => .out,
        .r8 => .checksum,
        else => return error.UnsupportedMemoryBase,
    };
    if (mem.disp < 0) return error.OutOfBounds;
    return .{ .address = gp(mem.base, 8, .address), .data = span(space, @intCast(mem.disp), size, role) };
}
fn decoded(buf: *Buffer, lower: Lower, inst: machine.Inst) !void {
    // Scalar VMOVD/Q have a narrower vector data slice than the encoded
    // XMM register name. Other VEX.128 writes zero the upper 16 bytes.
    const width = @backingInt(inst.width);
    const vector_width: u8 = if (inst.width == .y) 32 else 16;
    switch (inst.op) {
        .load, .movbe => {
            const dst = try lower.gpr(inst.dst);
            const narrow = inst.op == .movbe;
            if (narrow and dst != .rax) return error.BadAssignment;
            const size: u8 = if (narrow) 4 else 8;
            const mem = try memory(inst, size, .source);
            if (narrow and @backingInt(mem.address.space.gp) >= 8) return error.BadAssignment;
            const out = gp(dst, size, .result);
            const outputs = [2]Slice{ out, upper(out, 8) };
            buf.append(if (narrow) .movbe else .mov, &.{ mem.address, mem.data }, outputs[0..if (narrow) 2 else 1]);
        },
        .patch => {
            const mem = try memory(inst, 1, .result);
            buf.append(.mov, &.{ gp(.rcx, 1, .source), mem.address }, &.{mem.data});
        },
        .merge_byte => {
            if (try lower.gpr(inst.dst) != .rax) return error.BadAssignment;
            // MOV AL, CL does not read the old AL and does not write RAX[1:8].
            buf.append(.mov, &.{gp(.rcx, 1, .source)}, &.{gp(.rax, 1, .result)});
        },
        .shl, .sub => {
            const dst = try lower.gpr(inst.dst);
            if (inst.op == .shl and inst.imm > 255 or inst.op == .sub and inst.imm > 0x7fffffff)
                return error.BadImmediate;
            buf.append(if (inst.op == .shl) .shl else .sub, &.{gp(dst, 8, .tied)}, &.{ gp(dst, 8, .result), flags[0], flags[1] });
        },
        .mask => buf.append(.vmovdqa, &.{span(.constants, mask_address, 32, .source)}, &.{try lower.vector(inst.dst, 32, .result)}),
        .from_gp => {
            const out = try lower.vector(inst.dst, 8, .result);
            buf.append(.vmovq, &.{gp(try lower.gpr(inst.lhs), 8, .source)}, &.{ out, upper(out, 32) });
        },
        .vload, .vstore => {
            const op: Op = switch (inst.width) {
                .d => .vmovd,
                .q => .vmovq,
                .x, .y => .vmovdqu,
            };
            if (inst.op == .vload) {
                const mem = try memory(inst, width, .source);
                const out = try lower.vector(inst.dst, width, .result);
                const outputs = [2]Slice{ out, upper(out, 32) };
                buf.append(op, &.{ mem.address, mem.data }, outputs[0..if (width < 32) 2 else 1]);
            } else {
                const mem = try memory(inst, width, .result);
                buf.append(op, &.{ try lower.vector(inst.lhs, width, .source), mem.address }, &.{mem.data});
            }
        },
        .shuffle, .shuffle_mem, .vxor, .vor => {
            const op: Op = switch (inst.op) {
                .shuffle, .shuffle_mem => .vpshufb,
                .vxor => .vpxor,
                .vor => .vpor,
                else => unreachable,
            };
            const rhs = if (inst.op == .shuffle_mem)
                span(.constants, mask_address, vector_width, .source)
            else
                try lower.vector(inst.rhs, vector_width, .source);
            const out = try lower.vector(inst.dst, vector_width, .result);
            const outputs = [2]Slice{ out, upper(out, 32) };
            buf.append(op, &.{ try lower.vector(inst.lhs, vector_width, .source), rhs }, outputs[0..if (vector_width < 32) 2 else 1]);
        },
        .vtest => {
            const input = try lower.vector(inst.lhs, vector_width, .source);
            buf.append(.vptest, &.{ input, input }, &flags);
        },
        .header, .check => {
            if (inst.imm > 0xffff) return error.BadImmediate;
            const store = inst.op == .header;
            const mem = try memory(inst, 2, if (store) .result else .source);
            if (store) {
                buf.append(.mov, &.{mem.address}, &.{mem.data});
            } else {
                if (@backingInt(mem.address.space.gp) >= 8) return error.BadAssignment;
                buf.append(.cmp, &.{ mem.address, mem.data }, &flags);
            }
        },
        .reject => buf.append(.jne, &.{condition}, &.{}),
        .bswap => {
            if (try lower.gpr(inst.dst) != .rax) return error.BadAssignment;
            const out = gp(.rax, 4, .result);
            buf.append(.bswap, &.{gp(.rax, 4, .tied)}, &.{ out, upper(out, 8) });
        },
        .add => {
            const dst = try lower.gpr(inst.dst);
            const mem = try memory(inst, 8, .source);
            buf.append(.add, &.{ gp(dst, 8, .tied), mem.address, mem.data }, &.{ gp(dst, 8, .result), flags[0], flags[1] });
        },
        .imul => {
            if (try lower.gpr(inst.dst) != .rax) return error.BadAssignment;
            buf.append(.imul, &.{ gp(.rax, 8, .tied), span(.constants, magic_address, 8, .source) }, &.{ gp(.rax, 8, .result), flags[0], zf_undefined });
        },
        .zero => {
            if (try lower.gpr(inst.dst) != .rdx) return error.BadAssignment;
            const out = gp(.rdx, 4, .zero);
            buf.append(.xor, &.{}, &.{ out, upper(out, 8), flags[0], flags[1] });
        },
        .mul, .div => {
            if (try lower.gpr(inst.lhs) != .rax or try lower.gpr(inst.dst) != .rdx) return error.BadAssignment;
            const constant = span(.constants, divisor_address, 8, .source);
            if (inst.op == .div) {
                if (try lower.gpr(inst.rhs) != .rdx) return error.BadAssignment;
                buf.append(.div, &.{ gp(.rax, 8, .implicit), gp(.rdx, 8, .implicit), constant }, &.{ gp(.rax, 8, .quotient), gp(.rdx, 8, .remainder), cf_undefined, zf_undefined });
            } else {
                buf.append(.mul, &.{ gp(.rax, 8, .implicit), constant }, &.{ gp(.rax, 8, .low), gp(.rdx, 8, .high), flags[0], zf_undefined });
            }
        },
        .copy => gpMove(buf, try lower.gpr(inst.dst), try lower.gpr(inst.lhs), 8),
        .cmovb => {
            const dst = try lower.gpr(inst.dst);
            buf.append(.cmovb, &.{ span(.cf, 0, 1, .condition), gp(dst, 8, .tied), gp(try lower.gpr(inst.rhs), 8, .source) }, &.{gp(dst, 8, .result)});
        },
        .store => {
            const mem = try memory(inst, 8, .result);
            buf.append(.mov, &.{ gp(try lower.gpr(inst.lhs), 8, .source), mem.address }, &.{mem.data});
        },
        .success => {
            const out = gp(.rax, 4, .result);
            buf.append(.mov, &.{}, &.{ out, upper(out, 8) });
        },
        .clear => {
            var writes: [16]Slice = undefined;
            for (&writes, 0..) |*out, i| out.* = span(.{ .vec = @intCast(i) }, 16, 16, .zero);
            buf.append(.vzeroupper, &.{}, &writes);
        },
        .ret => stackBoundary(buf, .ret),
    }
}
const Layout = struct {
    words: u8,

    // Banks and memory regions are disjoint. The three RIP operands share
    // the contiguous 48-byte pool, regardless of their logical address.
    const gp_base = 0;
    const vec_base = gp_base + 16 * 8;
    const wire_base = vec_base + 16 * 32;
    const values_base = wire_base + 66;
    const out_base = values_base + 64;
    const checksum_base = out_base + 66;
    const stack_base = checksum_base + 8;
    const constants_base = stack_base + 8;
    const cf_base = constants_base + 48;
    const zf_base = cf_base + 1;
    const byte_count = zf_base + 1;

    fn subrange(self: Layout, part: Slice) !struct { start: usize, end: usize } {
        const payload = @as(usize, self.words) * 4;
        const area: struct { base: usize, len: usize } = switch (part.space) {
            .gp => |reg| .{ .base = gp_base + @as(usize, @backingInt(reg)) * 8, .len = 8 },
            .vec => |reg| .{ .base = vec_base + @as(usize, reg) * 32, .len = 32 },
            .wire => .{ .base = wire_base, .len = payload + 2 },
            .values => .{ .base = values_base, .len = payload },
            .out => .{ .base = out_base, .len = payload + 2 },
            .checksum => .{ .base = checksum_base, .len = 8 },
            .stack => .{ .base = stack_base, .len = 8 },
            .constants => .{ .base = constants_base, .len = 48 },
            .cf => .{ .base = cf_base, .len = 1 },
            .zf => .{ .base = zf_base, .len = 1 },
        };
        const origin: u32 = if (part.space == .constants) mask_address else 0;
        if (part.start < origin or part.size == 0 or part.size > 64) return error.OutOfBounds;
        const start = part.start - origin;
        if (@as(u64, start) + part.size > area.len) return error.OutOfBounds;
        return .{ .start = area.base + start, .end = area.base + start + part.size };
    }
};

// 0 means invariant. Other entries store a byte's latest (op, write, period).
// Two neighboring bytes coalesce only when all three components are equal.
const Definition = packed struct(u16) {
    producer: u6 = 0,
    output: u4 = 0,
    distance: u1 = 0,
    present: bool = false,
    padding: u4 = 0,
};
const Last = [Layout.byte_count]Definition;

fn setWrites(last: *Last, layout: Layout, writes: []const Slice, producer: u6, distance: u1) !void {
    for (writes, 0..) |part, j| {
        const range = try layout.subrange(part);
        const def = Definition{ .producer = producer, .output = @intCast(j), .distance = distance, .present = true };
        if (distance == 1) {
            for (last[range.start..range.end]) |old| {
                if (old.present and old.producer == producer) return error.OverlappingOutputs;
            }
        }
        @memset(last[range.start..range.end], def);
    }
}

const Counts = struct { edges: usize = 0, invariants: usize = 0 };
const Emit = struct { edges: []Edge, invariants: []Input, offsets: *[max_operations + 1]u16 };

fn walk(layout: Layout, ops: []const Operation, initial: *const Last, emit: ?Emit) !Counts {
    var last = initial.*;
    var count: Counts = .{};
    for (ops, 0..) |op, i| {
        const consumer: u8 = @intCast(i);
        if (emit) |dst| dst.offsets[i] = @intCast(count.edges);
        for (op.reads, 0..) |part, j| {
            const range = try layout.subrange(part);
            var b = range.start;
            while (b < range.end) {
                const start = b;
                const source = last[b];
                const key: u16 = @bitCast(source);
                b += 1;
                while (b < range.end and @as(u16, @bitCast(last[b])) == key) b += 1;
                if (source.present) {
                    if (emit) |dst| dst.edges[count.edges] = .{
                        .consumer = consumer,
                        .input = @intCast(j),
                        .space = part.space,
                        .start = part.start + @as(u32, @intCast(start - range.start)),
                        .size = @intCast(b - start),
                        .producer = source.producer,
                        .output = source.output,
                        .distance = source.distance,
                    };
                    count.edges += 1;
                } else {
                    if (emit) |dst| dst.invariants[count.invariants] = .{
                        .consumer = consumer,
                        .input = @intCast(j),
                        .space = part.space,
                        .start = part.start + @as(u32, @intCast(start - range.start)),
                        .size = @intCast(b - start),
                    };
                    count.invariants += 1;
                }
            }
        }
        try setWrites(&last, layout, op.writes, @intCast(i), 0);
    }
    if (emit) |dst| dst.offsets[ops.len] = @intCast(count.edges);
    return count;
}

fn construct(allocator: std.mem.Allocator, buf: *const Buffer, layout: Layout, body_range: [2]usize) !Graph {
    var seed: Last = @splat(.{});
    const ops = buf.ops[0..buf.nops];
    // On entry every byte written anywhere in the period has a definition
    // from the previous period. No WAR/WAW edges are added.
    for (ops, 0..) |op, i| try setWrites(&seed, layout, op.writes, @intCast(i), 1);

    // Count before allocation: graph storage is exact and no growth, hashing,
    // or per-operation allocation occurs in the byte walk.
    const counts = try walk(layout, ops, &seed, null);
    const operations = try allocator.alloc(Operation, ops.len);
    errdefer allocator.free(operations);
    const operands = try allocator.alloc(Slice, buf.nparts);
    errdefer allocator.free(operands);
    const edges = try allocator.alloc(Edge, counts.edges);
    errdefer allocator.free(edges);
    const invariants = try allocator.alloc(Input, counts.invariants);
    errdefer allocator.free(invariants);
    var offsets: [max_operations + 1]u16 = @splat(0);
    _ = try walk(layout, ops, &seed, .{ .edges = edges, .invariants = invariants, .offsets = &offsets });
    buf.materialize(operations, operands);
    return .{
        .operations = operations,
        .edges = edges,
        .invariants = invariants,
        .body_range = body_range,
        .allocator = allocator,
        .operands = operands,
        .edge_offsets = offsets,
    };
}

/// Build the modeled success-path period, with buffer bounds for `words`
/// 32-bit payload elements. `allocation` must be the physical assignment
/// for this program.
pub fn build(allocator: std.mem.Allocator, program: *const machine.Program, allocation: *const machine.Allocation, words: u8) !Graph {
    if (words == 0 or words > 16) return error.InvalidLayout;
    if (program.len == 0 or program.len > program.ops.len or program.count > program.values.len) return error.InvalidProgram;
    if (program.ops[program.len - 1].op != .ret) return error.InvalidProgram;
    const lower: Lower = .{ .p = program, .allocation = allocation };
    var buf: Buffer = .{};
    callerPrefix(&buf);
    for (program.ops[0..program.len], 0..) |inst, i| {
        if (inst.op == .ret and i + 1 != program.len) return error.InvalidProgram;
        try decoded(&buf, lower, inst);
    }
    const stop = buf.nops;
    callerSuffix(&buf);
    return construct(allocator, &buf, .{ .words = words }, .{ prefix_len, stop });
}
const testing = std.testing;
const native = @import("packed_native.zig");

fn graphFor(plan: native.Plan) !Graph {
    const program = try native.lower(plan);
    const allocation = try native.allocate(&program);
    return build(testing.allocator, &program, &allocation, plan.count);
}

fn hasEdge(graph: *const Graph, producer: usize, output: u8, consumer: usize, input: u8, distance: u1, space: Space, start: u32, size: u8) bool {
    for (graph.predecessors(consumer)) |e| {
        if (e.producer == producer and e.output == output and e.input == input and e.distance == distance and
            e.space.eql(space) and e.start == start and e.size == size) return true;
    }
    return false;
}

fn findOp(graph: *const Graph, opcode: Op) !usize {
    for (graph.operations, 0..) |op, i| if (op.op == opcode) return i;
    return error.NoSuchOperation;
}

// Independent oracle: for each read byte, search backward over one complete
// period. Then count maximal contiguous runs to check the coalescing too.
fn checkSources(graph: *const Graph) !void {
    var edges: usize = 0;
    var invariants: usize = 0;
    for (graph.operations, 0..) |op, i| {
        for (op.reads, 0..) |read, j| {
            var previous: ?Definition = null;
            for (read.start..read.start + @as(u32, read.size)) |byte| {
                var expected: Definition = .{};
                for (1..graph.operations.len + 1) |delta| {
                    const k = (i + graph.operations.len - delta) % graph.operations.len;
                    for (graph.operations[k].writes, 0..) |write, w| {
                        if (write.space.eql(read.space) and write.start <= byte and byte < write.start + @as(u32, write.size)) {
                            expected = .{ .producer = @intCast(k), .output = @intCast(w), .distance = @intFromBool(delta > i), .present = true };
                            break;
                        }
                    }
                    if (expected.present) break;
                }
                var matches: usize = 0;
                if (expected.present) {
                    for (graph.predecessors(i)) |e| {
                        if (e.input != j or byte < e.start or byte >= e.start + @as(u32, e.size)) continue;
                        try testing.expect(e.consumer == i and e.space.eql(read.space) and e.producer == expected.producer and
                            e.output == expected.output and e.distance == expected.distance);
                        matches += 1;
                    }
                } else {
                    for (graph.invariants) |e| {
                        if (e.consumer == i and e.input == j and e.start <= byte and byte < e.start + @as(u32, e.size)) {
                            try testing.expect(e.space.eql(read.space));
                            matches += 1;
                        }
                    }
                }
                try testing.expectEqual(@as(usize, 1), matches);
                if (previous == null or @as(u16, @bitCast(previous.?)) != @as(u16, @bitCast(expected))) {
                    if (expected.present) edges += 1 else invariants += 1;
                    previous = expected;
                }
            }
        }
    }
    try testing.expectEqual(edges, graph.edges.len);
    try testing.expectEqual(invariants, graph.invariants.len);
}

test "machine graph models byte overlap, checksum carry and the complete timed caller" {
    var graph = try graphFor(.{});
    defer graph.deinit();
    const begin, const end = graph.body_range;
    try testing.expectEqual(@as(usize, 6), begin);
    try testing.expectEqual(end + 4, graph.operations.len);
    try testing.expectEqual(.call, graph.operations[5].op);
    try testing.expectEqual(.ret, graph.operations[end - 1].op);
    try testing.expect(hasEdge(&graph, end - 1, 0, 5, 0, 1, .{ .gp = .rsp }, 0, 8));
    try testing.expect(hasEdge(&graph, 5, 0, end - 1, 0, 0, .{ .gp = .rsp }, 0, 8));
    try testing.expect(hasEdge(&graph, 5, 1, end - 1, 1, 0, .stack, 0, 8));
    try testing.expect(hasEdge(&graph, end + 2, 0, 1, 0, 1, .{ .gp = .rbx }, 0, 4));
    try testing.expect(hasEdge(&graph, end + 2, 0, end + 2, 0, 1, .{ .gp = .rbx }, 0, 4));
    try testing.expect(hasEdge(&graph, end + 2, 3, end + 3, 0, 0, .zf, 0, 1));
    try testing.expect(hasEdge(&graph, end - 2, 0, end, 0, 0, .{ .gp = .rax }, 0, 4));
    try testing.expect(hasEdge(&graph, 1, 0, begin, 0, 0, .{ .gp = .rcx }, 0, 1));
    try testing.expect(hasEdge(&graph, begin, 0, begin + 1, 1, 0, .wire, 2, 1));
    try testing.expect(hasEdge(&graph, begin, 0, try findOp(&graph, .movbe), 1, 0, .wire, 2, 1));
    const vtest = try findOp(&graph, .vptest);
    try testing.expect(hasEdge(&graph, vtest, 1, vtest + 1, 0, 0, .zf, 0, 1));
    const add = try findOp(&graph, .add);
    try testing.expect(hasEdge(&graph, add + 3, 0, add, 2, 1, .checksum, 0, 8));
    const imul = try findOp(&graph, .imul);
    try testing.expectEqual(magic_address, graph.operations[imul].reads[1].start);
    try testing.expectEqual(divisor_address, graph.operations[imul + 1].reads[1].start);
    try testing.expectEqual(.undefined, graph.operations[imul + 1].writes[3].role);
    try checkSources(&graph);
}

test "machine graph distinguishes AL writes, VEX zeros, CMOVB, and DIV implicit operands" {
    var rebuilt = try graphFor(.{ .rebuild = true, .mask = true, .reduction = .early, .clean = true });
    defer rebuilt.deinit();
    const shl = try findOp(&rebuilt, .shl);
    const move = try findOp(&rebuilt, .vmovq);
    const bswap = try findOp(&rebuilt, .bswap);
    const rax: Space = .{ .gp = .rax };
    try testing.expect(hasEdge(&rebuilt, shl + 1, 0, move, 0, 0, rax, 0, 1));
    try testing.expect(hasEdge(&rebuilt, shl, 0, move, 0, 0, rax, 1, 7));
    try testing.expect(hasEdge(&rebuilt, shl + 1, 0, bswap, 0, 0, rax, 0, 1));
    try testing.expect(hasEdge(&rebuilt, shl, 0, bswap, 0, 0, rax, 1, 3));
    try testing.expect(hasEdge(&rebuilt, bswap, 1, bswap + 1, 0, 0, rax, 4, 4));
    const cmov = try findOp(&rebuilt, .cmovb);
    try testing.expect(hasEdge(&rebuilt, cmov - 1, 1, cmov, 0, 0, .cf, 0, 1));
    const clear = try findOp(&rebuilt, .vzeroupper);
    try testing.expectEqual(@as(usize, 16), rebuilt.operations[clear].writes.len);
    try testing.expectEqual(@as(u8, 16), rebuilt.operations[clear].writes[15].start);
    try checkSources(&rebuilt);

    var divide = try graphFor(.{ .count = 9, .first = 4, .last = 32, .reduction = .divide });
    defer divide.deinit();
    const vmovd = try findOp(&divide, .vmovd);
    try testing.expectEqual(@as(u8, 4), divide.operations[vmovd].writes[0].size);
    try testing.expectEqual(@as(u8, 28), divide.operations[vmovd].writes[1].size);
    const div = try findOp(&divide, .div);
    const rdx: Space = .{ .gp = .rdx };
    try testing.expect(hasEdge(&divide, div - 1, 0, div, 1, 0, rdx, 0, 4));
    try testing.expect(hasEdge(&divide, div - 1, 1, div, 1, 0, rdx, 4, 4));
    try testing.expectEqual(.undefined, divide.operations[div].writes[2].role);
    try testing.expectEqual(.undefined, divide.operations[div].writes[3].role);
    try checkSources(&divide);
}

test "machine graph validates region extent and rejects overlapping writes" {
    const program = try native.lower(.{ .count = 16, .first = 32, .last = 32 });
    const allocation = try native.allocate(&program);
    try testing.expectError(error.OutOfBounds, build(testing.allocator, &program, &allocation, 10));
    var wide = try build(testing.allocator, &program, &allocation, 16);
    defer wide.deinit();
    try checkSources(&wide);
    var buf: Buffer = .{};
    buf.append(.mov, &.{}, &.{ span(.wire, 2, 3, .result), span(.wire, 4, 1, .result) });
    try testing.expectError(error.OverlappingOutputs, construct(testing.allocator, &buf, .{ .words = 10 }, .{ 0, 1 }));
}

test "machine graph splits carried and local spans at the youngest byte writer" {
    var buf: Buffer = .{};
    const full = span(.checksum, 0, 8, .source);
    buf.append(.mov, &.{full}, &.{});
    buf.append(.mov, &.{}, &.{span(.checksum, 0, 8, .result)});
    buf.append(.mov, &.{}, &.{span(.checksum, 2, 1, .result)});
    buf.append(.mov, &.{full}, &.{});
    var graph = try construct(testing.allocator, &buf, .{ .words = 10 }, .{ 0, 4 });
    defer graph.deinit();
    try testing.expectEqual(@as(usize, 6), graph.edges.len);
    try testing.expectEqual(@as(usize, 0), graph.invariants.len);
    for ([_]usize{ 0, 3 }, 0..) |consumer, i| {
        const pred = graph.predecessors(consumer);
        try testing.expectEqual(@as(usize, 3), pred.len);
        const distance: u1 = @intFromBool(i == 0);
        for (pred, [_]u8{ 1, 2, 1 }, [_]u32{ 0, 2, 3 }, [_]u8{ 2, 1, 5 }) |e, producer, start, size| {
            try testing.expect(e.producer == producer and e.start == start and e.size == size and e.distance == distance);
        }
    }
    try checkSources(&graph);
}
