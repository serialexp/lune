//! External AST Architecture Gate for the Unified AOT Pipeline (doc 94).
//!
//! Lives outside `aot/whole/` so frozen `aot/trials/inventory.zig` does not
//! inventory it. Parses `aot/whole/*.zig` with `std.zig.Ast` and enforces:
//!   1. Single-pipeline `compile.zig` frontend allowlist & single compile call.
//!   2. At most two `pub fn compile(...)` declarations (`compile.zig`, `u_compile.zig`).
//!   3. Strict 9-stratum acyclic stage-import DAG (`u_cache` strictly earlier
//!      than `u_avx2`; zero horizontal imports inside Stratum 6; no unlisted files).
//!   4. Raw assembler isolation (`../../src/x64.zig`, `../machine_x64.zig`,
//!      `.raw` / `cli_print_rt.raw`, `elf.alignLeaf`) confined to `u_cache.zig`,
//!      the 10 allowlisted Phase 1 leaves, `elf.zig` (owner of `alignLeaf`), and
//!      the explicit test-only allowlist (`u_test.zig`, `dense_alloc_test.zig`).
//!   5. Structural bug-class bans in production `aot/whole/*.zig` (`u_*.zig` and
//!      pipeline modules): `[256]` array types, `u256` / `StaticBitSet(256)`
//!      register masks, `@as(u8, ...) * ...` byte-offset multiplies, and
//!      unguarded `unreachable` outside `comptime` / `test` blocks.

const std = @import("std");
const Ast = std.zig.Ast;

pub const ViolationKind = enum {
    parse_error,
    unlisted_file,
    compile_disallowed_import,
    compile_multiple_calls,
    compile_missing_u_compile_call,
    unauthorized_compile_decl,
    missing_required_compile_decl,
    dag_violation,
    disallowed_raw_x64_import,
    disallowed_machine_x64_import,
    disallowed_raw_access,
    disallowed_align_leaf_call,
    banned_fixed_256_array,
    banned_u256_mask,
    banned_u8_offset_mul,
    banned_unreachable,
    non_opaque_checked_asm,
    disallowed_stage_import,
};

pub const Violation = struct {
    kind: ViolationKind,
    file: []const u8,
    line: u32,
    detail: []const u8,
};

pub const SourceFile = struct {
    name: []const u8,
    src: [:0]const u8,
};

const compile_import_allowlist = [_][]const u8{
    "std",
    "../../src/diag.zig",
    "../../src/gc.zig",
    "../../src/parser.zig",
    "../../src/compiler.zig",
    "../../src/nativegen_mcode.zig",
    "passes.zig",
    "globals.zig",
    "source_file.zig",
    "elf.zig",
    "u_compile.zig",
};

const phase1_leaves = [_][]const u8{
    "cli_startup.zig",
    "cli_print_rt.zig",
    "cli_print_float.zig",
    "cli_print_powers.zig",
    "cli_number_parse.zig",
    "cli_number_exact.zig",
    "cli_number_powers.zig",
    "cli_arith_mod.zig",
    "cli_arith_gap.zig",
    "dense_alloc.zig",
};

const carried_host_infra = [_][]const u8{
    "elf.zig",
    "passes.zig",
    "globals.zig",
    "source_file.zig",
    "census.zig",
    "code_map.zig",
};

const test_only_allowlist = [_][]const u8{
    "u_test.zig",
    "dense_alloc_test.zig",
};

const u_stage_src_allowlist = [_][]const u8{
    "../../src/bytecode.zig",
    "../../src/bc_names.zig",
    "../../src/value.zig",
    "../../src/string.zig",
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn containsStr(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (eq(item, needle)) return true;
    }
    return false;
}

/// Returns the DAG stratum (0..8) for unified pipeline modules, or null if not
/// a DAG stage module.
pub fn dagStratum(filename: []const u8) ?u8 {
    if (eq(filename, "u_cfg.zig")) return 0;
    if (eq(filename, "u_proof.zig")) return 1;
    if (eq(filename, "u_layout.zig")) return 2;
    if (eq(filename, "u_plan.zig")) return 3;
    if (eq(filename, "u_cache.zig")) return 4;
    if (eq(filename, "u_avx2.zig")) return 5;
    if (eq(filename, "u_fault.zig") or
        eq(filename, "u_rt.zig") or
        eq(filename, "u_ops.zig") or
        eq(filename, "u_table_emit.zig") or
        eq(filename, "u_call_emit.zig") or
        eq(filename, "u_ctrl_emit.zig") or
        eq(filename, "u_vec.zig")) return 6;
    if (eq(filename, "u_emit.zig")) return 7;
    if (eq(filename, "u_compile.zig")) return 8;
    return null;
}

fn isAllowedFile(filename: []const u8) bool {
    if (eq(filename, "compile.zig")) return true;
    if (dagStratum(filename) != null) return true;
    if (containsStr(&phase1_leaves, filename)) return true;
    if (containsStr(&carried_host_infra, filename)) return true;
    if (containsStr(&test_only_allowlist, filename)) return true;
    return false;
}

fn isTestOnly(filename: []const u8) bool {
    return containsStr(&test_only_allowlist, filename);
}

fn isRawX64Allowed(filename: []const u8) bool {
    if (eq(filename, "u_cache.zig")) return true;
    if (eq(filename, "elf.zig")) return true;
    if (containsStr(&phase1_leaves, filename)) return true;
    if (isTestOnly(filename)) return true;
    return false;
}

fn isRawLeafHelperAllowed(filename: []const u8) bool {
    if (eq(filename, "u_cache.zig")) return true;
    if (containsStr(&phase1_leaves, filename)) return true;
    if (isTestOnly(filename)) return true;
    return false;
}

fn isAlignLeafAllowed(filename: []const u8) bool {
    if (eq(filename, "u_cache.zig")) return true;
    if (eq(filename, "elf.zig")) return true;
    if (containsStr(&phase1_leaves, filename)) return true;
    if (isTestOnly(filename)) return true;
    return false;
}

fn tokenLine(tree: Ast, tok: Ast.TokenIndex) u32 {
    const loc = tree.tokenLocation(0, tok);
    return @intCast(loc.line + 1);
}

pub const Checker = struct {
    arena: std.mem.Allocator,
    violations: std.ArrayList(Violation) = .empty,

    fn add(self: *Checker, kind: ViolationKind, file: []const u8, line: u32, detail: []const u8) !void {
        try self.violations.append(self.arena, .{
            .kind = kind,
            .file = file,
            .line = line,
            .detail = detail,
        });
    }

    /// Collect token-range spans of `test { ... }` and `comptime { ... }` / `comptime ...`
    /// blocks so structural checks can ignore unreachable/test-only constructs accurately.
    fn markExcludedTokens(self: *Checker, tree: Ast, excluded: []bool) !void {
        const num_nodes: u32 = @intCast(tree.nodes.len);
        var idx: u32 = 0;
        while (idx < num_nodes) : (idx += 1) {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(idx));
            const tag = tree.nodeTag(node);
            if (tag == .test_decl or tag == .@"comptime") {
                const first = tree.firstToken(node);
                const last = tree.lastToken(node);
                var t = first;
                while (t <= last and t < excluded.len) : (t += 1) {
                    excluded[t] = true;
                }
            }
        }
        _ = self;
    }

    fn checkImports(self: *Checker, tree: Ast, filename: []const u8) !void {
        const src_stratum = dagStratum(filename);
        const test_only = isTestOnly(filename);
        const num_tokens: u32 = @intCast(tree.tokens.len);
        var i: u32 = 0;
        while (i < num_tokens) : (i += 1) {
            if (tree.tokenTag(i) != .builtin) continue;
            if (!eq(tree.tokenSlice(i), "@import")) continue;
            if (i + 3 >= num_tokens) continue;
            if (tree.tokenTag(i + 1) != .l_paren or tree.tokenTag(i + 2) != .string_literal) continue;
            const target = std.zig.string_literal.parseAlloc(self.arena, tree.tokenSlice(i + 2)) catch continue;
            const line = tokenLine(tree, i);

            // 1. compile.zig complete frontend allowlist
            if (eq(filename, "compile.zig")) {
                if (!containsStr(&compile_import_allowlist, target)) {
                    try self.add(.compile_disallowed_import, filename, line, try std.fmt.allocPrint(
                        self.arena,
                        "compile.zig imports disallowed module \"{s}\"",
                        .{target},
                    ));
                }
            }

            // 2. Raw x64.zig and ../machine_x64.zig isolation
            if (eq(target, "../../src/x64.zig") or std.mem.endsWith(u8, target, "/x64.zig") or eq(target, "x64.zig")) {
                if (!isRawX64Allowed(filename)) {
                    try self.add(.disallowed_raw_x64_import, filename, line, try std.fmt.allocPrint(
                        self.arena,
                        "disallowed raw assembler import \"{s}\"",
                        .{target},
                    ));
                }
            }
            if (eq(target, "../machine_x64.zig") or std.mem.endsWith(u8, target, "/machine_x64.zig") or eq(target, "machine_x64.zig")) {
                if (!test_only and !eq(filename, "u_cache.zig")) {
                    try self.add(.disallowed_machine_x64_import, filename, line, try std.fmt.allocPrint(
                        self.arena,
                        "disallowed transitive raw assembler import \"{s}\"",
                        .{target},
                    ));
                }
            }

            // 3. Strict acyclic 9-stratum DAG check + tight u_*.zig import allowlist (M1)
            if (!test_only) {
                if (dagStratum(target)) |dst_stratum| {
                    if (src_stratum) |s_stratum| {
                        if (dst_stratum >= s_stratum) {
                            try self.add(.dag_violation, filename, line, try std.fmt.allocPrint(
                                self.arena,
                                "stratum {d} ({s}) may not import stratum {d} ({s})",
                                .{ s_stratum, filename, dst_stratum, target },
                            ));
                        }
                    } else if (!eq(filename, "compile.zig")) {
                        try self.add(.dag_violation, filename, line, try std.fmt.allocPrint(
                            self.arena,
                            "non-DAG module {s} may not import DAG stage {s}",
                            .{ filename, target },
                        ));
                    }
                } else if (src_stratum != null) {
                    const ok_import = eq(target, "std") or
                        containsStr(&u_stage_src_allowlist, target) or
                        containsStr(&carried_host_infra, target) or
                        (eq(filename, "u_cache.zig") and (eq(target, "../../src/x64.zig") or containsStr(&phase1_leaves, target)));
                    if (!ok_import) {
                        try self.add(.disallowed_stage_import, filename, line, try std.fmt.allocPrint(
                            self.arena,
                            "DAG module {s} imports disallowed external module \"{s}\"",
                            .{ filename, target },
                        ));
                    }
                }
            }
        }
    }

    fn checkCompileDeclsAndCalls(
        self: *Checker,
        tree: Ast,
        filename: []const u8,
        found_compile_zig: *bool,
        found_u_compile_zig: *bool,
    ) !void {
        var fn_buf: [1]Ast.Node.Index = undefined;
        for (tree.rootDecls()) |node| {
            const proto = tree.fullFnProto(&fn_buf, node) orelse continue;
            const name_tok = proto.name_token orelse continue;
            const fn_name = tree.tokenSlice(name_tok);
            const is_pub = proto.visib_token != null and tree.tokenTag(proto.visib_token.?) == .keyword_pub;
            if (!is_pub or !eq(fn_name, "compile")) continue;

            if (eq(filename, "compile.zig")) {
                found_compile_zig.* = true;
            } else if (eq(filename, "u_compile.zig")) {
                found_u_compile_zig.* = true;
            } else {
                try self.add(.unauthorized_compile_decl, filename, tokenLine(tree, name_tok), "only compile.zig and u_compile.zig may export pub fn compile(...)");
            }
        }

        // In compile.zig, check that at most ONE *.compile(...) call exists and it targets u_compile.compile
        if (eq(filename, "compile.zig")) {
            const num_tokens: u32 = @intCast(tree.tokens.len);
            const excluded = try self.arena.alloc(bool, num_tokens);
            @memset(excluded, false);
            try self.markExcludedTokens(tree, excluded);

            var compile_calls: u32 = 0;
            var saw_u_compile: bool = false;
            var i: u32 = 1;
            while (i + 2 < num_tokens) : (i += 1) {
                if (excluded[i]) continue;
                if (tree.tokenTag(i) == .period and
                    tree.tokenTag(i + 1) == .identifier and
                    eq(tree.tokenSlice(i + 1), "compile") and
                    tree.tokenTag(i + 2) == .l_paren)
                {
                    const recv = if (tree.tokenTag(i - 1) == .identifier) tree.tokenSlice(i - 1) else "<expr>";
                    compile_calls += 1;
                    if (eq(recv, "u_compile")) {
                        saw_u_compile = true;
                    }
                    if (compile_calls > 1 or !eq(recv, "u_compile")) {
                        try self.add(.compile_multiple_calls, filename, tokenLine(tree, i + 1), try std.fmt.allocPrint(
                            self.arena,
                            "compile.zig must invoke only u_compile.compile(...) (saw {s}.compile, call #{d})",
                            .{ recv, compile_calls },
                        ));
                    }
                }
            }
            if (!saw_u_compile) {
                try self.add(.compile_missing_u_compile_call, filename, 1, "compile.zig does not invoke u_compile.compile(...)");
            }
        }
    }

    fn checkCheckedAsmOpaque(self: *Checker, tree: Ast, filename: []const u8) !void {
        if (!eq(filename, "u_cache.zig")) return;
        var found_opaque = false;
        for (tree.rootDecls()) |node| {
            const vd = tree.fullVarDecl(node) orelse continue;
            if (vd.visib_token == null or tree.tokenTag(vd.visib_token.?) != .keyword_pub) continue;
            if (tree.tokenTag(vd.ast.mut_token) != .keyword_const) continue;
            const name_tok = vd.ast.mut_token + 1;
            if (name_tok >= tree.tokens.len or tree.tokenTag(name_tok) != .identifier) continue;
            if (!eq(tree.tokenSlice(name_tok), "CheckedAsm")) continue;
            const init_node = vd.ast.init_node.unwrap() orelse {
                try self.add(.non_opaque_checked_asm, filename, tokenLine(tree, name_tok), "CheckedAsm must be initialized as `opaque { ... }`");
                return;
            };
            const main_tok = tree.nodeMainToken(init_node);
            if (main_tok < tree.tokens.len and tree.tokenTag(main_tok) == .keyword_opaque) {
                found_opaque = true;
            } else {
                try self.add(.non_opaque_checked_asm, filename, tokenLine(tree, name_tok), "CheckedAsm must be declared `pub const CheckedAsm = opaque { ... }` (not struct/alias)");
                return;
            }
        }
        if (!found_opaque) {
            try self.add(.non_opaque_checked_asm, filename, 1, "u_cache.zig missing required `pub const CheckedAsm = opaque { ... }` declaration");
        }
    }

    fn checkRawAccessAndStructuralBans(self: *Checker, tree: Ast, filename: []const u8) !void {
        if (isTestOnly(filename)) return;
        const num_tokens: u32 = @intCast(tree.tokens.len);
        const excluded = try self.arena.alloc(bool, num_tokens);
        @memset(excluded, false);
        try self.markExcludedTokens(tree, excluded);

        const check_structural = dagStratum(filename) != null or eq(filename, "compile.zig");

        // Walk AST nodes for unguarded `unreachable` outside test/comptime
        if (check_structural) {
            const num_nodes: u32 = @intCast(tree.nodes.len);
            var n: u32 = 0;
            while (n < num_nodes) : (n += 1) {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
                if (tree.nodeTag(node) == .unreachable_literal) {
                    const tok = tree.nodeMainToken(node);
                    if (tok < excluded.len and !excluded[tok]) {
                        try self.add(.banned_unreachable, filename, tokenLine(tree, tok), "unguarded unreachable in production pipeline code (return a typed Refusal error instead)");
                    }
                }
            }
        }

        // Token-level AST-verified checks (comments & strings are separate token kinds!)
        var i: u32 = 0;
        while (i < num_tokens) : (i += 1) {
            if (excluded[i]) continue;
            const tag = tree.tokenTag(i);

            // Disallowed `@field(..., "raw")` bypass
            if (tag == .builtin and eq(tree.tokenSlice(i), "@field") and i + 4 < num_tokens and tree.tokenTag(i + 1) == .l_paren) {
                var depth: u32 = 1;
                var j = i + 2;
                while (j < num_tokens and depth > 0) : (j += 1) {
                    if (tree.tokenTag(j) == .l_paren) {
                        depth += 1;
                    } else if (tree.tokenTag(j) == .r_paren) {
                        depth -= 1;
                    } else if (depth == 1 and tree.tokenTag(j) == .string_literal and eq(tree.tokenSlice(j), "\"raw\"")) {
                        if (!isRawLeafHelperAllowed(filename)) {
                            try self.add(.disallowed_raw_access, filename, tokenLine(tree, i), "disallowed `@field(..., \"raw\")` bypass outside u_cache.zig");
                        }
                    }
                }
            }

            // Disallowed `.raw` / `elf.alignLeaf` access
            if (tag == .period and i + 1 < num_tokens and tree.tokenTag(i + 1) == .identifier) {
                const member = tree.tokenSlice(i + 1);
                if (eq(member, "raw")) {
                    if (!isRawLeafHelperAllowed(filename)) {
                        try self.add(.disallowed_raw_access, filename, tokenLine(tree, i + 1), "disallowed `.raw` assembler/byte-writer access outside u_cache.zig and allowlisted Phase 1 leaves");
                    }
                } else if (eq(member, "alignLeaf")) {
                    if (!isAlignLeafAllowed(filename)) {
                        try self.add(.disallowed_align_leaf_call, filename, tokenLine(tree, i + 1), "disallowed `elf.alignLeaf` call outside u_cache.zig and allowlisted Phase 1 leaves");
                    }
                }
            }

            if (!check_structural) continue;

            // Structural ban 1: fixed `[256]` array type
            if (tag == .l_bracket and i + 2 < num_tokens and
                tree.tokenTag(i + 1) == .number_literal and
                eq(tree.tokenSlice(i + 1), "256") and
                tree.tokenTag(i + 2) == .r_bracket)
            {
                try self.add(.banned_fixed_256_array, filename, tokenLine(tree, i), "banned fixed [256] array (must scale dynamically for >256 virtual registers)");
            }

            // Structural ban 2: `u256` type or `StaticBitSet(256)`
            if (tag == .identifier) {
                const slice = tree.tokenSlice(i);
                if (eq(slice, "u256")) {
                    try self.add(.banned_u256_mask, filename, tokenLine(tree, i), "banned u256 register bitmask (use DynamicBitSet / dynamic reg indexing)");
                } else if (eq(slice, "StaticBitSet") and i + 3 < num_tokens and
                    tree.tokenTag(i + 1) == .l_paren and
                    tree.tokenTag(i + 2) == .number_literal and
                    eq(tree.tokenSlice(i + 2), "256") and
                    tree.tokenTag(i + 3) == .r_paren)
                {
                    try self.add(.banned_u256_mask, filename, tokenLine(tree, i), "banned StaticBitSet(256) register bitmask");
                }
            }

            // Structural ban 3: `@as(u8, ...) * ...` byte-offset multiply
            if (tag == .builtin and eq(tree.tokenSlice(i), "@as") and i + 4 < num_tokens and
                tree.tokenTag(i + 1) == .l_paren and
                tree.tokenTag(i + 2) == .identifier and
                eq(tree.tokenSlice(i + 2), "u8") and
                tree.tokenTag(i + 3) == .comma)
            {
                // Find matching r_paren of @as(u8, expr)
                var depth: u32 = 1;
                var j = i + 2;
                while (j < num_tokens and depth > 0) : (j += 1) {
                    if (tree.tokenTag(j) == .l_paren) depth += 1 else if (tree.tokenTag(j) == .r_paren) depth -= 1;
                }
                if (j < num_tokens and (tree.tokenTag(j) == .asterisk or tree.tokenTag(j) == .asterisk_percent)) {
                    try self.add(.banned_u8_offset_mul, filename, tokenLine(tree, i), "banned @as(u8, ...) * ... byte-offset multiply (widen to usize/u32 before multiplying)");
                }
            }
        }
    }

    pub fn checkAll(self: *Checker, files: []const SourceFile) !void {
        var found_compile_zig = false;
        var found_u_compile_zig = false;

        for (files) |f| {
            if (!isAllowedFile(f.name)) {
                try self.add(.unlisted_file, f.name, 1, "unlisted file in aot/whole/ (not in 9-stratum DAG, Phase 1 leaf allowlist, carried infra, or test allowlist)");
            }
            if (std.mem.findScalar(u8, f.src, 0) != null) {
                try self.add(.parse_error, f.name, 1, "embedded NUL byte in source");
                continue;
            }
            var tree = try Ast.parse(self.arena, f.src, .{});
            defer tree.deinit(self.arena);
            if (tree.errors.len != 0) {
                try self.add(.parse_error, f.name, tokenLine(tree, tree.errors[0].token), "Zig syntax parse error");
                continue;
            }
            try self.checkImports(tree, f.name);
            try self.checkCompileDeclsAndCalls(tree, f.name, &found_compile_zig, &found_u_compile_zig);
            try self.checkCheckedAsmOpaque(tree, f.name);
            try self.checkRawAccessAndStructuralBans(tree, f.name);
        }

        if (!found_compile_zig) {
            try self.add(.missing_required_compile_decl, "compile.zig", 1, "missing required pub fn compile(...) in compile.zig");
        }
        if (!found_u_compile_zig) {
            try self.add(.missing_required_compile_decl, "u_compile.zig", 1, "missing required pub fn compile(...) in u_compile.zig");
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var target_dir: []const u8 = "aot/whole";
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    _ = args_it.next(); // argv[0]
    if (args_it.next()) |arg1| {
        target_dir = arg1;
    }

    var dir = try std.Io.Dir.cwd().openDir(init.io, target_dir, .{ .iterate = true });
    defer dir.close(init.io);

    var files: std.ArrayList(SourceFile) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.path, "reference/")) continue;
        const full_path = try std.mem.concat(gpa, u8, &.{ target_dir, "/", entry.path });
        const src = try std.Io.Dir.cwd().readFileAllocOptions(init.io, full_path, gpa, .limited(4 << 20), .@"1", 0);
        try files.append(gpa, .{
            .name = try gpa.dupe(u8, entry.path),
            .src = src,
        });
    }

    std.mem.sort(SourceFile, files.items, {}, struct {
        fn less(_: void, a: SourceFile, b: SourceFile) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);

    var checker = Checker{ .arena = gpa };
    try checker.checkAll(files.items);

    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();

    if (checker.violations.items.len == 0) {
        try out.writer.print("arch_gate: PASS ({d} files checked under {s})\n", .{ files.items.len, target_dir });
        try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
        return;
    }

    try out.writer.print("arch_gate: FAIL ({d} violations across {d} files under {s})\n", .{
        checker.violations.items.len,
        files.items.len,
        target_dir,
    });
    for (checker.violations.items) |v| {
        try out.writer.print("  {s}:{d}: [{s}] {s}\n", .{ v.file, v.line, @tagName(v.kind), v.detail });
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, out.written());
    std.process.exit(1);
}

// ---------------------------------------------------------------------------
// Positive & Negative AST Fixture Tests (zig test aot/check/arch_gate.zig)
// ---------------------------------------------------------------------------

fn validUnifiedFixture() []const SourceFile {
    return &.{
        .{
            .name = "compile.zig",
            .src =
            \\const std = @import("std");
            \\const diag = @import("../../src/diag.zig");
            \\const elf = @import("elf.zig");
            \\const u_compile = @import("u_compile.zig");
            \\pub fn compile() !void {
            \\    _ = std;
            \\    _ = diag;
            \\    _ = elf;
            \\    try u_compile.compile();
            \\}
            ,
        },
        .{
            .name = "elf.zig",
            .src =
            \\const x64 = @import("../../src/x64.zig");
            \\pub fn alignLeaf(a: *x64.Assembler) void { _ = a; }
            ,
        },
        .{
            .name = "u_cfg.zig",
            .src =
            \\const std = @import("std");
            \\pub const Cfg = struct { n: usize };
            ,
        },
        .{
            .name = "u_proof.zig",
            .src =
            \\const u_cfg = @import("u_cfg.zig");
            \\pub const Proof = struct { cfg: u_cfg.Cfg };
            ,
        },
        .{
            .name = "u_layout.zig",
            .src =
            \\const u_proof = @import("u_proof.zig");
            \\pub const Layout = struct { p: u_proof.Proof };
            ,
        },
        .{
            .name = "u_plan.zig",
            .src =
            \\const u_layout = @import("u_layout.zig");
            \\pub const Plan = struct { l: u_layout.Layout };
            ,
        },
        .{
            .name = "u_cache.zig",
            .src =
            \\const x64 = @import("../../src/x64.zig");
            \\const elf = @import("elf.zig");
            \\const cli_print_rt = @import("cli_print_rt.zig");
            \\const u_plan = @import("u_plan.zig");
            \\pub const CheckedAsm = opaque {};
            \\pub fn bridge(a: *x64.Assembler) void {
            \\    elf.alignLeaf(a);
            \\    cli_print_rt.raw(a);
            \\    _ = u_plan;
            \\}
            ,
        },
        .{
            .name = "u_avx2.zig",
            .src =
            \\const u_cache = @import("u_cache.zig");
            \\pub fn emitVadd(ca: *u_cache.CheckedAsm) void { _ = ca; }
            ,
        },
        .{
            .name = "u_rt.zig",
            .src =
            \\const u_cache = @import("u_cache.zig");
            \\const u_avx2 = @import("u_avx2.zig");
            \\pub fn emitRt(ca: *u_cache.CheckedAsm) void { u_avx2.emitVadd(ca); }
            ,
        },
        .{
            .name = "u_vec.zig",
            .src =
            \\const u_cache = @import("u_cache.zig");
            \\const u_avx2 = @import("u_avx2.zig");
            \\pub fn emitVec(ca: *u_cache.CheckedAsm) void { u_avx2.emitVadd(ca); }
            ,
        },
        .{
            .name = "u_emit.zig",
            .src =
            \\const u_rt = @import("u_rt.zig");
            \\const u_vec = @import("u_vec.zig");
            \\pub fn emitAll() void { _ = u_rt; _ = u_vec; }
            ,
        },
        .{
            .name = "u_compile.zig",
            .src =
            \\const u_emit = @import("u_emit.zig");
            \\pub fn compile() !void { u_emit.emitAll(); }
            ,
        },
        .{
            .name = "cli_print_rt.zig",
            .src =
            \\const x64 = @import("../../src/x64.zig");
            \\pub fn raw(a: *x64.Assembler) void { _ = a; }
            ,
        },
        .{
            .name = "dense_alloc_test.zig",
            .src =
            \\const x64 = @import("../../src/x64.zig");
            \\test "leaf" { _ = x64; unreachable; }
            ,
        },
        .{
            .name = "u_test.zig",
            .src =
            \\const x64 = @import("../../src/x64.zig");
            \\const u_compile = @import("u_compile.zig");
            \\test "unit" { _ = x64; _ = u_compile; }
            ,
        },
    };
}

fn hasViolation(violations: []const Violation, kind: ViolationKind) bool {
    for (violations) |v| {
        if (v.kind == kind) return true;
    }
    return false;
}

test "positive fixture: clean 9-stratum unified pipeline passes with zero violations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(validUnifiedFixture());
    try std.testing.expectEqual(@as(usize, 0), checker.violations.items.len);
}

test "negative fixture: second compiler arm in compile.zig and unauthorized compile decl fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    list.items[0] = .{
        .name = "compile.zig",
        .src =
        \\const u_compile = @import("u_compile.zig");
        \\const other = @import("other_arm.zig");
        \\pub fn compile() !void {
        \\    try u_compile.compile();
        \\    try other.compile();
        \\}
        ,
    };
    try list.append(arena.allocator(), .{
        .name = "other_arm.zig",
        .src = "pub fn compile() !void {}",
    });
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    try std.testing.expect(hasViolation(checker.violations.items, .compile_disallowed_import));
    try std.testing.expect(hasViolation(checker.violations.items, .compile_multiple_calls));
    try std.testing.expect(hasViolation(checker.violations.items, .unauthorized_compile_decl));
    try std.testing.expect(hasViolation(checker.violations.items, .unlisted_file));
}

test "negative fixture: raw x64.zig, machine_x64.zig, rt.raw, and elf.alignLeaf outside u_cache fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    // Replace u_avx2.zig and u_emit.zig with violating versions
    list.items[7] = .{
        .name = "u_avx2.zig",
        .src =
        \\const x64 = @import("../../src/x64.zig");
        \\const mx64 = @import("../machine_x64.zig");
        \\pub fn bad() void { _ = x64; _ = mx64; }
        ,
    };
    list.items[10] = .{
        .name = "u_emit.zig",
        .src =
        \\const elf = @import("elf.zig");
        \\const rt = @import("cli_print_rt.zig");
        \\pub fn bad(a: anytype) void {
        \\    elf.alignLeaf(a);
        \\    rt.raw(a);
        \\    _ = @field(a, "raw");
        \\}
        ,
    };
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    try std.testing.expect(hasViolation(checker.violations.items, .disallowed_raw_x64_import));
    try std.testing.expect(hasViolation(checker.violations.items, .disallowed_machine_x64_import));
    try std.testing.expect(hasViolation(checker.violations.items, .disallowed_raw_access));
    try std.testing.expect(hasViolation(checker.violations.items, .disallowed_align_leaf_call));
}

test "negative fixture: DAG inversion (u_cache importing u_avx2) and horizontal stratum-6 import fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    // Stratum 4 importing Stratum 5 (inversion!)
    list.items[6] = .{
        .name = "u_cache.zig",
        .src =
        \\const u_avx2 = @import("u_avx2.zig");
        \\pub fn bad() void { _ = u_avx2; }
        ,
    };
    // Stratum 6 horizontal import (u_vec importing u_rt!)
    list.items[9] = .{
        .name = "u_vec.zig",
        .src =
        \\const u_rt = @import("u_rt.zig");
        \\pub fn bad() void { _ = u_rt; }
        ,
    };
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    var dag_count: usize = 0;
    for (checker.violations.items) |v| {
        if (v.kind == .dag_violation) dag_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), dag_count);
}

test "negative fixture: [256] array, u256/StaticBitSet(256), u8 offset mul, and unguarded unreachable fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    list.items[2] = .{
        .name = "u_cfg.zig",
        .src =
        \\const std = @import("std");
        \\pub const Bad = struct {
        \\    regs: [256]u8,
        \\    mask: u256,
        \\    bs: std.StaticBitSet(256),
        \\    pub fn off(r: u8) u8 {
        \\        if (r == 99) unreachable;
        \\        return @as(u8, r) * 8;
        \\    }
        \\};
        ,
    };
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    try std.testing.expect(hasViolation(checker.violations.items, .banned_fixed_256_array));
    try std.testing.expect(hasViolation(checker.violations.items, .banned_u256_mask));
    try std.testing.expect(hasViolation(checker.violations.items, .banned_u8_offset_mul));
    try std.testing.expect(hasViolation(checker.violations.items, .banned_unreachable));
}

test "negative fixture: non-opaque CheckedAsm and disallowed stage import fail (M1)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    // Replace u_cache.zig with a non-opaque struct CheckedAsm
    list.items[6] = .{
        .name = "u_cache.zig",
        .src =
        \\const x64 = @import("../../src/x64.zig");
        \\pub const CheckedAsm = struct { a: x64.Assembler };
        ,
    };
    // Replace u_emit.zig with a disallowed external import (e.g. hidden second compiler outside aot/whole/)
    list.items[10] = .{
        .name = "u_emit.zig",
        .src =
        \\const secret = @import("../secret_compiler.zig");
        \\const leaf = @import("cli_print_rt.zig");
        \\pub fn emitAll() void { _ = secret; _ = leaf; }
        ,
    };
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    try std.testing.expect(hasViolation(checker.violations.items, .non_opaque_checked_asm));
    try std.testing.expect(hasViolation(checker.violations.items, .disallowed_stage_import));
}

test "positive nuance: unreachable inside comptime or test block is permitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(SourceFile) = .empty;
    try list.appendSlice(arena.allocator(), validUnifiedFixture());
    list.items[2] = .{
        .name = "u_cfg.zig",
        .src =
        \\pub const Cfg = struct {
        \\    n: usize,
        \\    comptime {
        \\        if (false) unreachable;
        \\    }
        \\};
        \\test "ok" {
        \\    if (false) unreachable;
        \\}
        ,
    };
    var checker = Checker{ .arena = arena.allocator() };
    try checker.checkAll(list.items);
    try std.testing.expectEqual(@as(usize, 0), checker.violations.items.len);
}
