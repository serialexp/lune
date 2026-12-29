//! Shared archive corpus test (doc 92 §7/§9; gothab `mahina-registry.md`).
//!
//! Runs every fixture in `tests/archive/accepted/` and `tests/archive/refused/`
//! (shared verbatim with gothab's `gothab-packages/tests/fixtures/mahina/archives`)
//! through `mahina.pkg.archive.validateSlice`.

const std = @import("std");
const mahina = @import("mahina");
const corpus_options = @import("archive_corpus_options");

const archive = mahina.pkg.archive;
const Io = std.Io;
const Dir = Io.Dir;

fn runDir(dir_path: []const u8, expect_ok: bool) !usize {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var dir = try Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".tar.gz")) continue;

        const bytes = try dir.readFileAlloc(io, entry.name, gpa, .limited(archive.max_packed_bytes + 64 * 1024));
        defer gpa.free(bytes);

        if (expect_ok) {
            var summary = archive.validateSlice(gpa, bytes) catch |err| {
                std.debug.print("archive corpus FAIL: expected accepted fixture '{s}' to pass, got {s}\n", .{
                    entry.name, @errorName(err),
                });
                return err;
            };
            summary.deinit();
        } else {
            if (archive.validateSlice(gpa, bytes)) |summary_val| {
                var s = summary_val;
                s.deinit();
                std.debug.print("archive corpus FAIL: expected refused fixture '{s}' to fail, but it passed\n", .{
                    entry.name,
                });
                return error.ExpectedRefusal;
            } else |_| {}
        }
        count += 1;
    }
    return count;
}

test "archive corpus: shared gothab accepted and refused fixtures" {
    const gpa = std.testing.allocator;

    const accepted_dir = try std.fs.path.join(gpa, &.{ corpus_options.dir, "accepted" });
    defer gpa.free(accepted_dir);
    const accepted_count = try runDir(accepted_dir, true);
    try std.testing.expect(accepted_count >= 2);

    const refused_dir = try std.fs.path.join(gpa, &.{ corpus_options.dir, "refused" });
    defer gpa.free(refused_dir);
    const refused_count = try runDir(refused_dir, false);
    try std.testing.expect(refused_count >= 12);
}
