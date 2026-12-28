//! Offline only. Parse declarations with the pinned Zig parser, never with
//! line/regex heuristics. No compiler change or invocation of generated code.
const std = @import("std");
const Ast = std.zig.Ast;
const Hash = std.crypto.hash.sha2.Sha256;
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Row = struct {
    name: Str,
    digest: [32]u8,
    fn less(_: void, a: Row, b: Row) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};
const Inventory = struct {
    arena: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,

    fn add(self: *Inventory, name: Str, hash: Hash) !void {
        var h = hash;
        try self.rows.append(self.arena, .{ .name = name, .digest = h.finalResult() });
    }

    fn nameOf(self: *Inventory, parent: Str, child: Str) !Str {
        return std.fmt.allocPrint(self.arena, "{s}.{s}", .{ parent, child });
    }

    // The NUL delimiter preserves token boundaries. Comments are not code.
    fn update(h: *Hash, tree: Ast, start: u32, end: u32) void {
        var i = start;
        while (i < end) : (i += 1) {
            switch (tree.tokenTag(i)) {
                .doc_comment, .container_doc_comment => continue,
                else => {},
            }
            h.update(tree.tokenSlice(i));
            h.update("\x00");
        }
    }

    fn members(self: *Inventory, tree: Ast, prefix: Str, nodes: []const Ast.Node.Index) anyerror!void {
        var anonymous: usize = 0;
        for (nodes) |node| {
            if (tree.nodeTag(node) == .test_decl) continue;
            const first = tree.firstToken(node);
            const end = tree.lastToken(node) + 1;
            var h = Hash.init(.{});
            var fn_buf: [1]Ast.Node.Index = undefined;
            if (tree.fullFnProto(&fn_buf, node)) |f| {
                const name = tree.tokenSlice(f.name_token orelse return error.MissingFunctionName);
                update(&h, tree, first, end);
                try self.add(try self.nameOf(try self.nameOf("fn", prefix), name), h);
            } else if (tree.fullVarDecl(node)) |v| {
                const name = try self.nameOf(prefix, tree.tokenSlice(v.ast.mut_token + 1));
                var buf: [2]Ast.Node.Index = undefined;
                if (v.ast.init_node.unwrap()) |init| if (tree.fullContainerDecl(&buf, init)) |c| {
                    // Hash type layout/order, but don't charge every method
                    // for a change to a neighbouring method.
                    update(&h, tree, first, c.ast.main_token + 1);
                    var at = c.ast.main_token + 1;
                    for (c.ast.members) |child| {
                        const child_end = tree.lastToken(child) + 1;
                        if (tree.fullContainerField(child)) |field| {
                            var item = Hash.init(.{});
                            update(&item, tree, tree.firstToken(child), child_end);
                            if (tree.tokenTag(c.ast.main_token) != .keyword_struct) {
                                try self.add(try self.nameOf(name, tree.tokenSlice(field.ast.main_token)), item);
                            }
                            update(&h, tree, at, child_end);
                        } else update(&h, tree, at, tree.firstToken(child));
                        at = child_end;
                    }
                    update(&h, tree, at, end);
                    try self.add(name, h);
                    try self.members(tree, name, c.ast.members);
                    continue;
                };
                update(&h, tree, first, end);
                try self.add(name, h);
            } else if (tree.fullContainerField(node) == null) {
                update(&h, tree, first, end);
                try self.add(try std.fmt.allocPrint(self.arena, "{s}.#{d}", .{ prefix, anonymous }), h);
                anonymous += 1;
            }
        }
    }

    fn imports(self: *Inventory, tree: Ast, path: Str) !void {
        var i: u32 = 0;
        while (tree.tokenTag(i) != .eof) : (i += 1) {
            if (tree.tokenTag(i) != .builtin) continue;
            const builtin = tree.tokenSlice(i);
            const embed = eq(builtin, "@embedFile");
            if (eq(builtin, "@cImport")) return error.UnsealedImport;
            if (!embed and !eq(builtin, "@import")) continue;
            if (tree.tokenTag(i + 2) != .string_literal or tree.tokenTag(i + 3) != .r_paren) return error.ComputedImport;
            const target = try std.zig.string_literal.parseAlloc(self.arena, tree.tokenSlice(i + 2));
            if (embed) {
                if (!std.mem.endsWith(u8, target, "-leaf") or std.mem.findScalar(u8, target, '/') != null) return error.UnsealedEmbed;
                var h = Hash.init(.{});
                h.update(target);
                try self.add(try self.nameOf("leaf", target[0 .. target.len - 5]), h);
                continue;
            }
            if (!allowed(path, target)) return error.UnsealedImport;
        }
    }

    fn source(self: *Inventory, path: Str, src: [:0]const u8) !void {
        if (std.mem.findScalar(u8, src, 0) != null) return error.InvalidSource;
        var tree = try Ast.parse(self.arena, src, .{});
        defer tree.deinit(self.arena);
        if (tree.errors.len != 0) return error.InvalidSource;
        if (eq(path, "build.zig")) {
            var buf: [1]Ast.Node.Index = undefined;
            var found = false;
            // The standalone tool configuration sits inside build(), next
            // to independent trial judge registrations. Seal just its tokens.
            var begin: ?u32 = null;
            var standalone = false;
            var i: u32 = 0;
            while (tree.tokenTag(i) != .eof) : (i += 1) {
                if (eq(tree.tokenSlice(i), "\"aot-tools\"")) begin = i;
                if (eq(tree.tokenSlice(i), "\"trial-tools\"")) {
                    var h = Hash.init(.{});
                    update(&h, tree, begin orelse return error.MissingToolBuild, i);
                    try self.add("build.standalone", h);
                    standalone = true;
                    break;
                }
            }
            if (!standalone) return error.MissingToolBuild;
            for (tree.rootDecls()) |node| {
                const f = tree.fullFnProto(&buf, node) orelse continue;
                if (!eq(tree.tokenSlice(f.name_token.?), "addTextLeaves")) continue;
                try self.members(tree, "build", &.{node});
                found = true;
            }
            if (!found) return error.MissingLeafBuild;
            return;
        }
        try self.imports(tree, path);
        const prefix = if (std.mem.startsWith(u8, path, "aot/whole/")) path[10 .. path.len - 4] else path[0 .. path.len - 4];
        try self.members(tree, prefix, tree.rootDecls());
    }

    fn file(self: *Inventory, io: std.Io, path: Str) !void {
        const src = try std.Io.Dir.cwd().readFileAllocOptions(io, path, self.arena, .limited(4 << 20), .@"1", 0);
        if (std.mem.endsWith(u8, path, ".zig")) return self.source(path, src);
        var h = Hash.init(.{});
        h.update(src);
        try self.add(path, h);
    }
};

fn allowed(path: Str, target: Str) bool {
    if (eq(target, "std")) return true;
    if (eq(path, "aot_whole.zig")) return eq(target, "jit_unwind") or eq(target, "aot/whole/compile.zig") or eq(target, "aot/whole/passes.zig");
    if (eq(path, "src/x64.zig")) return false;
    if (eq(path, "aot/machine.zig") or eq(path, "aot/machine_x64.zig")) return eq(target, "../src/x64.zig") or eq(target, "machine.zig");
    if (std.mem.findScalar(u8, target, '/') == null) return std.mem.endsWith(u8, target, ".zig") and std.mem.startsWith(u8, path, "aot/whole/");
    if (!std.mem.startsWith(u8, path, "aot/whole/") or std.mem.findScalar(u8, path[10..], '/') != null) return false;
    if (eq(target, "../machine_x64.zig")) return true;
    for ([_]Str{ "x64", "bytecode", "value", "string", "arith", "io", "nativegen_mcode", "fmath", "diag", "gc", "parser", "compiler", "bc_liveness", "bc_names" }) |name| {
        if (std.mem.startsWith(u8, target, "../../src/") and std.mem.endsWith(u8, target, ".zig") and target.len == name.len + 14 and eq(target[10 .. target.len - 4], name)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var inv = Inventory{ .arena = gpa };
    var dir = try std.Io.Dir.cwd().openDir(init.io, "aot/whole", .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind == .sym_link) return error.UnsealedSymlink;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig") or std.mem.startsWith(u8, entry.path, "reference/")) continue;
        try inv.file(init.io, try std.mem.concat(gpa, u8, &.{ "aot/whole/", entry.path }));
    }
    for ([_]Str{ "aot_whole.zig", "aot/machine.zig", "aot/machine_x64.zig", "src/x64.zig", "aot/whole/leaf.ld", "build.zig" }) |path| try inv.file(init.io, path);
    std.mem.sort(Row, inv.rows.items, {}, Row.less);
    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var previous: Str = "";
    for (inv.rows.items) |row| {
        if (eq(previous, row.name)) return error.DuplicateIdentity;
        try out.writer.print("{s}\t{s}\n", .{ row.name, std.fmt.bytesToHex(row.digest, .lower) });
        previous = row.name;
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}

test "enumerate new IR, library, method, constant and embedded leaf from syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var inv = Inventory{ .arena = arena.allocator() };
    try inv.source("aot/whole/ir.zig",
        \\pub const Inst = union(enum) { fresh: u32, nop };
        \\pub const Library = enum { added, pub fn emit() void {} };
        \\const table = [_]u8{1,2};
        \\const bytes = @embedFile("new-leaf");
    );
    for ([_]Str{ "ir.Inst.fresh", "ir.Inst.nop", "ir.Library.added", "fn.ir.Library.emit", "ir.table", "leaf.new" }) |wanted| {
        for (inv.rows.items) |row| {
            if (eq(wanted, row.name)) break;
        } else return error.MissingDeclaration;
    }
}

test "token seals ignore comments and whitespace but not code or data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var inv = Inventory{ .arena = arena.allocator() };
    for ([_][:0]const u8{
        "const n=1;fn f()u8{return n;}",
        "//! note\nconst n = 1; // note\n/// doc\nfn f() u8 { return n; }",
        "const n=2;fn f()u8{return 3;}",
    }) |src| try inv.source("aot/whole/sample.zig", src);
    for (0..2) |i| {
        try std.testing.expect(eq(&inv.rows.items[i].digest, &inv.rows.items[i + 2].digest));
        try std.testing.expect(!eq(&inv.rows.items[i].digest, &inv.rows.items[i + 4].digest));
    }
    for ([_][:0]const u8{
        "const hidden=@import(\"../hidden.zig\");",
        "const hidden=@import(\"reference/decimal.zig\");",
        "const hidden=@import(\"../../src/hide.zig\");",
    }) |src| try std.testing.expectError(error.UnsealedImport, inv.source("aot/whole/sample.zig", src));
    try std.testing.expectError(error.UnsealedImport, inv.source("aot/whole/sub/child.zig", "const x=@import(\"../../src/compiler.zig\");"));
    try std.testing.expectError(error.ComputedImport, inv.source("aot/whole/sample.zig", "const x=@import(name);"));
    try std.testing.expectError(error.UnsealedEmbed, inv.source("aot/whole/sample.zig", "const x=@embedFile(\"hidden\");"));
}
