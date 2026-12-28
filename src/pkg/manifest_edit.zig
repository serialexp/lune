//! In-place edits to `mahina.toml`'s `[dependencies]` table (doc 92 §3).
//!
//! Adding, changing, or removing a dependency preserves comments, key order,
//! indentation, line endings (LF or CRLF), and every other byte of the file.

const std = @import("std");
const manifest = @import("manifest.zig");
const toml_lex = @import("toml_lex.zig");

pub const EditError = error{
    InvalidManifest,
    InvalidKey,
    BuiltinModuleName,
    InvalidValue,
    AlreadyExists,
    NotFound,
    OutOfMemory,
};

/// Add `key = "<value>"` to `[dependencies]`, creating the table at the end if
/// absent. Fails with `AlreadyExists` if `key` is already declared.
pub fn addDependency(
    a: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
    value: []const u8,
) EditError![]u8 {
    try validateKeyAndValue(key, value);
    var parsed = try manifest.parseOwnedWithLayout(a, source, .project);
    defer parsed.deinit();
    const layout = switch (parsed.result) {
        .ok => |r| r.deps_layout,
        .failed => return error.InvalidManifest,
    };

    if (layout.find(key) != null) return error.AlreadyExists;

    const eol = detectEol(source);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    if (layout.has_deps_table) {
        try out.ensureTotalCapacity(a, source.len + key.len + value.len + 16);
        try out.appendSlice(a, source[0..layout.insert_pos]);
        if (!layout.insert_has_eol) try out.appendSlice(a, eol);
        try appendEntry(&out, a, key, value, eol);
        try out.appendSlice(a, source[layout.insert_pos..]);
    } else {
        try out.ensureTotalCapacity(a, source.len + key.len + value.len + 32);
        try out.appendSlice(a, source);
        if (endsWithBlankLine(source)) {
            // Already has a trailing blank line; append header directly.
        } else if (source.len > 0 and source[source.len - 1] == '\n') {
            try out.appendSlice(a, eol);
        } else if (source.len > 0) {
            try out.appendSlice(a, eol);
            try out.appendSlice(a, eol);
        }
        try out.appendSlice(a, "[dependencies]");
        try out.appendSlice(a, eol);
        try appendEntry(&out, a, key, value, eol);
    }
    return out.toOwnedSlice(a);
}

/// Change the value of an existing dependency `key` in `[dependencies]`,
/// keeping its indentation, spacing around `=`, trailing comment, line ending,
/// and all other bytes of the file untouched.
pub fn changeDependency(
    a: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
    new_value: []const u8,
) EditError![]u8 {
    try validateKeyAndValue(key, new_value);
    var parsed = try manifest.parseOwnedWithLayout(a, source, .project);
    defer parsed.deinit();
    const layout = switch (parsed.result) {
        .ok => |r| r.deps_layout,
        .failed => return error.InvalidManifest,
    };

    const span = layout.find(key) orelse return error.NotFound;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, source.len + new_value.len + 4);
    try out.appendSlice(a, source[0..span.val_start]);
    try toml_lex.appendQuoted(&out, a, new_value);
    try out.appendSlice(a, source[span.val_end..]);
    return out.toOwnedSlice(a);
}

/// Remove an existing dependency `key` from `[dependencies]`, keeping all
/// other bytes (including comments on other lines, order, and line endings).
pub fn removeDependency(
    a: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
) EditError![]u8 {
    if (!manifest.isValidIdent(key)) return error.InvalidKey;
    var parsed = try manifest.parseOwnedWithLayout(a, source, .project);
    defer parsed.deinit();
    const layout = switch (parsed.result) {
        .ok => |r| r.deps_layout,
        .failed => return error.InvalidManifest,
    };

    const span = layout.find(key) orelse return error.NotFound;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, source.len - (span.line_end - span.line_start));
    try out.appendSlice(a, source[0..span.line_start]);
    try out.appendSlice(a, source[span.line_end..]);
    return out.toOwnedSlice(a);
}

fn validateKeyAndValue(key: []const u8, value: []const u8) EditError!void {
    if (!manifest.isValidIdent(key)) return error.InvalidKey;
    if (manifest.isBuiltinModule(key)) return error.BuiltinModuleName;
    if (manifest.parseDepValue(value) == null) return error.InvalidValue;
}

fn detectEol(source: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, source, "\r\n") != null) "\r\n" else "\n";
}

fn endsWithBlankLine(source: []const u8) bool {
    return std.mem.endsWith(u8, source, "\r\n\r\n") or std.mem.endsWith(u8, source, "\n\n");
}

fn appendEntry(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    key: []const u8,
    value: []const u8,
    eol: []const u8,
) std.mem.Allocator.Error!void {
    try out.appendSlice(a, key);
    try out.appendSlice(a, " = ");
    try toml_lex.appendQuoted(out, a, value);
    try out.appendSlice(a, eol);
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn expectValidManifest(source: []const u8) !manifest.OwnedParsed {
    var owned = try manifest.parseOwned(testing.allocator, source, .project);
    errdefer owned.deinit();
    if (owned.result == .failed) {
        const f = owned.result.failed;
        std.debug.print("edited manifest failed at {d}:{d}: {s}\n---\n{s}\n---\n", .{ f.line, f.column, f.message, source });
        return error.UnexpectedFailure;
    }
    return owned;
}

test "manifest_edit: add when no [dependencies] table exists yet" {
    // Plain file with final newline.
    const src1 =
        \\# project config
        \\version = 1
        \\
        \\[runtime]
        \\cwd = "src"  # keep comment
        \\
    ;
    const out1 = try addDependency(testing.allocator, src1, "csv", "serialexp/csv@2.1");
    defer testing.allocator.free(out1);
    try testing.expectEqualStrings(
        \\# project config
        \\version = 1
        \\
        \\[runtime]
        \\cwd = "src"  # keep comment
        \\
        \\[dependencies]
        \\csv = "serialexp/csv@2.1"
        \\
    , out1);
    var m1 = try expectValidManifest(out1);
    defer m1.deinit();
    try testing.expectEqual(@as(usize, 1), m1.result.ok.dependencies.len);

    // No final newline and trailing comment.
    const src2 = "version = 1 # bare file";
    const out2 = try addDependency(testing.allocator, src2, "time", "std/time@1.0");
    defer testing.allocator.free(out2);
    try testing.expectEqualStrings("version = 1 # bare file\n\n[dependencies]\ntime = \"std/time@1.0\"\n", out2);
    var m2 = try expectValidManifest(out2);
    defer m2.deinit();
}

test "manifest_edit: add preserves order, comments, and inserts before following table comment" {
    const src =
        \\# header comment
        \\version = 1
        \\
        \\[dependencies]
        \\# core libs
        \\time = "std/time@1.0"  # clocks
        \\util = "path:../util"
        \\
        \\# runtime section comment
        \\[runtime]
        \\cwd = "."
        \\
    ;
    const out = try addDependency(testing.allocator, src, "csv", "serialexp/csv@2.1.4");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\# header comment
        \\version = 1
        \\
        \\[dependencies]
        \\# core libs
        \\time = "std/time@1.0"  # clocks
        \\util = "path:../util"
        \\csv = "serialexp/csv@2.1.4"
        \\
        \\# runtime section comment
        \\[runtime]
        \\cwd = "."
        \\
    , out);
    var m = try expectValidManifest(out);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 3), m.result.ok.dependencies.len);
}

test "manifest_edit: awkward files - table last without final newline, trailing comments, CRLF" {
    // [dependencies] last, no final newline, inline comment on last line.
    const no_nl = "version = 1\n\n[dependencies]\ntime = \"std/time@1.0\" # keep";
    const added = try addDependency(testing.allocator, no_nl, "csv", "serialexp/csv@2.1");
    defer testing.allocator.free(added);
    try testing.expectEqualStrings(
        "version = 1\n\n[dependencies]\ntime = \"std/time@1.0\" # keep\ncsv = \"serialexp/csv@2.1\"\n",
        added,
    );
    var m_nl = try expectValidManifest(added);
    defer m_nl.deinit();

    // Empty [dependencies] header at EOF with trailing comment and no newline.
    const empty_eof = "version = 1\n[dependencies] # empty";
    const added_empty = try addDependency(testing.allocator, empty_eof, "csv", "serialexp/csv@2.1");
    defer testing.allocator.free(added_empty);
    try testing.expectEqualStrings(
        "version = 1\n[dependencies] # empty\ncsv = \"serialexp/csv@2.1\"\n",
        added_empty,
    );
    var m_empty = try expectValidManifest(added_empty);
    defer m_empty.deinit();

    // Trailing comment line after entries stays at the end.
    const footer = "version = 1\n[dependencies]\ntime = \"std/time@1.0\"\n# trailing footer comment\n";
    const added_footer = try addDependency(testing.allocator, footer, "csv", "serialexp/csv@2.1");
    defer testing.allocator.free(added_footer);
    try testing.expectEqualStrings(
        "version = 1\n[dependencies]\ntime = \"std/time@1.0\"\ncsv = \"serialexp/csv@2.1\"\n# trailing footer comment\n",
        added_footer,
    );

    // CRLF file with no [dependencies], then add another dep, then change, then remove.
    const crlf = "version = 1\r\n[runtime]\r\ncwd = \"src\"\r\n";
    const c1 = try addDependency(testing.allocator, crlf, "time", "std/time@1.0");
    defer testing.allocator.free(c1);
    try testing.expectEqualStrings(
        "version = 1\r\n[runtime]\r\ncwd = \"src\"\r\n\r\n[dependencies]\r\ntime = \"std/time@1.0\"\r\n",
        c1,
    );
    const c2 = try addDependency(testing.allocator, c1, "csv", "serialexp/csv@2.1");
    defer testing.allocator.free(c2);
    try testing.expectEqualStrings(
        "version = 1\r\n[runtime]\r\ncwd = \"src\"\r\n\r\n[dependencies]\r\ntime = \"std/time@1.0\"\r\ncsv = \"serialexp/csv@2.1\"\r\n",
        c2,
    );
    var m_crlf = try expectValidManifest(c2);
    defer m_crlf.deinit();
}

test "manifest_edit: change preserves exact spacing, comments, and CRLF" {
    const src =
        "version = 1\r\n" ++
        "[dependencies]\r\n" ++
        "  time   =   \"std/time@1.0\"   # pinned for reason\r\n" ++
        "csv = \"serialexp/csv@2.1\" # last without newline";

    const out1 = try changeDependency(testing.allocator, src, "time", "std/time@1.2.3");
    defer testing.allocator.free(out1);
    try testing.expectEqualStrings(
        "version = 1\r\n" ++
            "[dependencies]\r\n" ++
            "  time   =   \"std/time@1.2.3\"   # pinned for reason\r\n" ++
            "csv = \"serialexp/csv@2.1\" # last without newline",
        out1,
    );

    const out2 = try changeDependency(testing.allocator, out1, "csv", "path:../csv-fork");
    defer testing.allocator.free(out2);
    try testing.expectEqualStrings(
        "version = 1\r\n" ++
            "[dependencies]\r\n" ++
            "  time   =   \"std/time@1.2.3\"   # pinned for reason\r\n" ++
            "csv = \"path:../csv-fork\" # last without newline",
        out2,
    );
    var m = try expectValidManifest(out2);
    defer m.deinit();
}

test "manifest_edit: remove keeps surrounding comments and handles no trailing newline" {
    const src =
        \\version = 1
        \\
        \\[dependencies]
        \\# keep above
        \\a = "std/a@1.0" # removed with line
        \\# keep between
        \\b = "std/b@1.0"
        \\c = "std/c@1.0"
    ;
    // Remove middle entry.
    const r1 = try removeDependency(testing.allocator, src, "a");
    defer testing.allocator.free(r1);
    try testing.expectEqualStrings(
        \\version = 1
        \\
        \\[dependencies]
        \\# keep above
        \\# keep between
        \\b = "std/b@1.0"
        \\c = "std/c@1.0"
    , r1);

    // Remove last entry (which has no trailing newline).
    const r2 = try removeDependency(testing.allocator, r1, "c");
    defer testing.allocator.free(r2);
    try testing.expectEqualStrings(
        "version = 1\n\n[dependencies]\n# keep above\n# keep between\nb = \"std/b@1.0\"\n",
        r2,
    );
    var m = try expectValidManifest(r2);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.result.ok.dependencies.len);
    try testing.expectEqualStrings("b", m.result.ok.dependencies[0].key);
}

test "manifest_edit: ignores [dependencies] text inside comments and multiline strings/arrays" {
    const src =
        \\version = 1
        \\# [dependencies]
        \\[runtime]
        \\package_path = [
        \\  "./?.mah",
        \\  # [dependencies]
        \\  "[dependencies]",
        \\]
        \\
    ;
    const out = try addDependency(testing.allocator, src, "csv", "serialexp/csv@1.0");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.endsWith(u8, out, "\n[dependencies]\ncsv = \"serialexp/csv@1.0\"\n"));
    var m = try expectValidManifest(out);
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.result.ok.dependencies.len);
}

test "manifest_edit: refuses invalid keys, built-ins, bad values, duplicates, and missing keys" {
    const src = "version = 1\n[dependencies]\ncsv = \"serialexp/csv@2.1\"\n";
    try testing.expectError(error.InvalidKey, addDependency(testing.allocator, src, "Bad_Key", "std/a@1.0"));
    try testing.expectError(error.BuiltinModuleName, addDependency(testing.allocator, src, "json", "serialexp/json@1.0"));
    try testing.expectError(error.BuiltinModuleName, addDependency(testing.allocator, src, "string", "serialexp/str@1.0"));
    try testing.expectError(error.InvalidValue, addDependency(testing.allocator, src, "a", "not-a-spec"));
    try testing.expectError(error.AlreadyExists, addDependency(testing.allocator, src, "csv", "serialexp/csv@2.2"));
    try testing.expectError(error.NotFound, changeDependency(testing.allocator, src, "missing", "std/a@1.0"));
    try testing.expectError(error.NotFound, removeDependency(testing.allocator, src, "missing"));
    try testing.expectError(error.InvalidManifest, addDependency(testing.allocator, "[bogus]\n", "a", "std/a@1.0"));
}
