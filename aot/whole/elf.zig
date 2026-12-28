//! Linux x86-64, static PIE. Relative references only. Publish exclusively
//! after the whole program has lowered, never leave a partial executable.
const std = @import("std");
const Elf = std.elf.Elf64;
const Header = extern struct { file: Elf.Ehdr, load: Elf.Phdr, stack: Elf.Phdr };

// A leaf can use aligned SIMD loads from its internal constant pool.
// Alignment is relative to the mapped ELF, not the start of the code slice.
pub fn alignLeaf(a: *@import("../../src/x64.zig").Assembler) !void {
    while ((@sizeOf(Header) + a.code.items.len) % 64 != 0) try a.code.append(a.gpa, 0xcc);
}

pub fn publish(io: std.Io, path: []const u8, code: []const u8) !void {
    const size = @sizeOf(Header) + code.len;
    const h = Header{
        .file = .{
            .ident = .{ .class = .@"64", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
            .type = .DYN,
            .machine = .X86_64,
            .version = 1,
            .entry = @sizeOf(Header),
            .phoff = @offsetOf(Header, "load"),
            .shoff = 0,
            .flags = .{ .int = 0 },
            .ehsize = @sizeOf(Elf.Ehdr),
            .phentsize = @sizeOf(Elf.Phdr),
            .phnum = 2,
            .shentsize = 0,
            .shnum = 0,
            .shstrndx = 0,
        },
        .load = .{ .type = .LOAD, .flags = .{ .R = true, .X = true }, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = size, .memsz = size, .@"align" = 4096 },
        .stack = .{ .type = .GNU_STACK, .flags = .{ .R = true, .W = true }, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = 0, .memsz = 0, .@"align" = 16 },
    };
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = .executable_file });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, std.mem.asBytes(&h));
    try file.file.writeStreamingAll(io, code);
    try file.link(io);
}
