//! Hostile-input, streaming-memory, and OOM tests for `src/pkg/archive.zig`.

const std = @import("std");
const archive = @import("archive.zig");
const mem_mod = @import("../mem.zig");

const valid_manifest =
    \\version = 1
    \\
    \\[package]
    \\name = "acme/demo"
    \\version = "1.2.3"
    \\mahina = "0.2.0"
    \\
;

const valid_init = "return { ok = true }\n";

fn gzipRaw(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
    errdefer out.deinit();

    const comp = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(comp);
    const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(comp_buf);

    comp.* = try std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, .fastest);
    try comp.writer.writeAll(raw);
    try comp.finish();
    return out.toOwnedSlice();
}

fn appendTarEntry(
    gpa: std.mem.Allocator,
    tar: *std.ArrayList(u8),
    hdr: *const [archive.tar_block_size]u8,
    payload: []const u8,
) !void {
    try tar.appendSlice(gpa, hdr);
    try tar.appendSlice(gpa, payload);
    const pad = (archive.tar_block_size - (payload.len % archive.tar_block_size)) % archive.tar_block_size;
    if (pad > 0) {
        try tar.appendNTimes(gpa, 0, pad);
    }
}

fn finishTar(gpa: std.mem.Allocator, tar: *std.ArrayList(u8)) !void {
    try tar.appendNTimes(gpa, 0, archive.tar_block_size * 2);
}

fn recalcChecksum(hdr: *[archive.tar_block_size]u8) void {
    @memset(hdr[148..156], ' ');
    var sum: u64 = 0;
    for (hdr) |b| sum += b;
    var v = sum;
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        hdr[148 + i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
    hdr[154] = 0;
    hdr[155] = ' ';
}

test "archive: valid minimal and rich packages unpack cleanly" {
    const gpa = std.testing.allocator;
    const bytes = try archive.buildTarGz(gpa, &.{
        .{ .path = "mahina.toml", .content = valid_manifest },
        .{ .path = "init.mah", .content = valid_init },
        .{ .path = "sub/helper.mah", .content = "return 42\n" },
        .{ .path = "foo.mah", .content = "return 'foo'\n" },
        .{ .path = "foo/bar.mah", .content = "return 'bar'\n" }, // allowed: no foo/init.mah
        .{ .path = "README.md", .content = "# demo\n" },
        .{ .path = "LICENSE", .content = "MIT\n" },
        .{ .path = "empty.mah", .content = "" },
    });
    defer gpa.free(bytes);

    const CollectSink = struct {
        gpa: std.mem.Allocator,
        files: std.StringHashMapUnmanaged([]u8) = .empty,
        cur_path: ?[]u8 = null,
        cur_buf: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            if (self.cur_path) |p| self.gpa.free(p);
            self.cur_buf.deinit(self.gpa);
            var it = self.files.iterator();
            while (it.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                self.gpa.free(e.value_ptr.*);
            }
            self.files.deinit(self.gpa);
        }

        fn sink(self: *@This()) archive.Sink {
            return .{
                .ctx = self,
                .onFileBegin = onBegin,
                .onFileChunk = onChunk,
                .onFileEnd = onEnd,
            };
        }

        fn onBegin(ctx: *anyopaque, path: []const u8, _: u64) archive.Sink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cur_path = try self.gpa.dupe(u8, path);
            self.cur_buf.clearRetainingCapacity();
        }

        fn onChunk(ctx: *anyopaque, chunk: []const u8) archive.Sink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.cur_buf.appendSlice(self.gpa, chunk);
        }

        fn onEnd(ctx: *anyopaque) archive.Sink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const p = self.cur_path.?;
            self.cur_path = null;
            errdefer self.gpa.free(p);
            const data = try self.cur_buf.toOwnedSlice(self.gpa);
            errdefer self.gpa.free(data);
            try self.files.put(self.gpa, p, data);
        }
    };

    var collector: CollectSink = .{ .gpa = gpa };
    defer collector.deinit();

    var fixed: std.Io.Reader = .fixed(bytes);
    var summary = try archive.unpack(gpa, &fixed, collector.sink());
    defer summary.deinit();

    try std.testing.expectEqual(@as(usize, 8), summary.files_count);
    try std.testing.expectEqualStrings("acme", summary.pkgManifest().package.?.name.?.namespace);
    try std.testing.expectEqualStrings("demo", summary.pkgManifest().package.?.name.?.name);
    try std.testing.expectEqualStrings(valid_init, collector.files.get("init.mah").?);
    try std.testing.expectEqualStrings("return 42\n", collector.files.get("sub/helper.mah").?);
    try std.testing.expectEqualStrings("", collector.files.get("empty.mah").?);
}

test "archive: long path split across ustar prefix and name, and typeflag NUL" {
    const gpa = std.testing.allocator;
    const long_path = "a_very_long_directory_segment_0123456789/another_segment_0123456789/" ++
        "third_segment_0123456789/fourth_segment_0123456789/leaf_module.mah";
    try std.testing.expect(long_path.len > 100);

    var tar: std.ArrayList(u8) = .empty;
    defer tar.deinit(gpa);

    const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, 0); // NUL typeflag
    try appendTarEntry(gpa, &tar, &h1, valid_manifest);
    const h2 = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
    try appendTarEntry(gpa, &tar, &h2, valid_init);
    const h3 = try archive.makeUstarHeader(long_path, 9, '0');
    try appendTarEntry(gpa, &tar, &h3, "return 1\n");
    try finishTar(gpa, &tar);

    const gz = try gzipRaw(gpa, tar.items);
    defer gpa.free(gz);

    var summary = try archive.validateSlice(gpa, gz);
    defer summary.deinit();
    try std.testing.expectEqual(@as(usize, 3), summary.files_count);
}

test "archive: rejects gzip corruption, bad CRC32, bad ISIZE, truncation, and trailing/multi-member data" {
    const gpa = std.testing.allocator;
    const good = try archive.buildTarGz(gpa, &.{
        .{ .path = "mahina.toml", .content = valid_manifest },
        .{ .path = "init.mah", .content = valid_init },
    });
    defer gpa.free(good);

    // Bad gzip magic
    try std.testing.expectError(error.InvalidGzip, archive.validateSlice(gpa, "not gzip data at all"));

    // Corrupted CRC32 (bytes [len-8..len-4])
    {
        const bad_crc = try gpa.dupe(u8, good);
        defer gpa.free(bad_crc);
        bad_crc[bad_crc.len - 8] ^= 0xff;
        try std.testing.expectError(error.InvalidGzip, archive.validateSlice(gpa, bad_crc));
    }

    // Corrupted ISIZE (bytes [len-4..len])
    {
        const bad_isize = try gpa.dupe(u8, good);
        defer gpa.free(bad_isize);
        bad_isize[bad_isize.len - 4] ^= 0x01;
        try std.testing.expectError(error.InvalidGzip, archive.validateSlice(gpa, bad_isize));
    }

    // Truncated gzip footer
    try std.testing.expectError(error.InvalidGzip, archive.validateSlice(gpa, good[0 .. good.len - 3]));

    // Trailing garbage byte
    {
        var with_trail: std.ArrayList(u8) = .empty;
        defer with_trail.deinit(gpa);
        try with_trail.appendSlice(gpa, good);
        try with_trail.append(gpa, 0x00);
        try std.testing.expectError(error.TrailingData, archive.validateSlice(gpa, with_trail.items));
    }

    // Multi-member gzip smuggling (two valid gzip members concatenated)
    {
        var multi: std.ArrayList(u8) = .empty;
        defer multi.deinit(gpa);
        try multi.appendSlice(gpa, good);
        try multi.appendSlice(gpa, good);
        try std.testing.expectError(error.TrailingData, archive.validateSlice(gpa, multi.items));
    }
}

test "archive: rejects tar truncation and non-zero padding/trailing blocks" {
    const gpa = std.testing.allocator;

    // Missing two-zero-block EOF trailer
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try appendTarEntry(gpa, &tar, &h1, valid_manifest);
        const h2 = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        try appendTarEntry(gpa, &tar, &h2, valid_init);
        // Only ONE zero block instead of two
        try tar.appendNTimes(gpa, 0, archive.tar_block_size);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.TruncatedTar, archive.validateSlice(gpa, gz));
    }

    // Truncated mid-payload
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try tar.appendSlice(gpa, &h1);
        try tar.appendSlice(gpa, valid_manifest[0..5]);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.TruncatedTar, archive.validateSlice(gpa, gz));
    }

    // Non-zero byte in file padding
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try appendTarEntry(gpa, &tar, &h1, valid_manifest);
        tar.items[tar.items.len - 1] = 0x42; // corrupt last padding byte
        const h2 = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        try appendTarEntry(gpa, &tar, &h2, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.NonZeroPadding, archive.validateSlice(gpa, gz));
    }

    // Non-zero byte after the two-zero-block EOF trailer
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try appendTarEntry(gpa, &tar, &h1, valid_manifest);
        const h2 = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        try appendTarEntry(gpa, &tar, &h2, valid_init);
        try finishTar(gpa, &tar);
        try tar.append(gpa, 0x01);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.NonZeroPadding, archive.validateSlice(gpa, gz));
    }
}

test "archive: rejects non-ustar headers, bad checksum, base-256, linkname, and non-regular entry types" {
    const gpa = std.testing.allocator;

    // GNU tar magic ("ustar  \0")
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        var hdr = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        @memcpy(hdr[257..265], "ustar  \x00");
        recalcChecksum(&hdr);
        try appendTarEntry(gpa, &tar, &hdr, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidHeader, archive.validateSlice(gpa, gz));
    }

    // Bad header checksum
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        var hdr = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        hdr[148] = '7';
        try appendTarEntry(gpa, &tar, &hdr, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidHeader, archive.validateSlice(gpa, gz));
    }

    // GNU base-256 size (high bit 0x80)
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        var hdr = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        @memset(hdr[124..136], 0);
        hdr[124] = 0x80;
        hdr[135] = @intCast(valid_init.len);
        recalcChecksum(&hdr);
        try appendTarEntry(gpa, &tar, &hdr, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidHeader, archive.validateSlice(gpa, gz));
    }

    // Non-NUL garbage after NUL in name
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        var hdr = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        hdr[50] = 'X';
        recalcChecksum(&hdr);
        try appendTarEntry(gpa, &tar, &hdr, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidHeader, archive.validateSlice(gpa, gz));
    }

    // Non-empty linkname on regular file
    {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        var hdr = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        @memcpy(hdr[157..163], "target");
        recalcChecksum(&hdr);
        try appendTarEntry(gpa, &tar, &hdr, valid_init);
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidHeader, archive.validateSlice(gpa, gz));
    }

    // Unsupported entry types: dir, symlink, hardlink, PAX x/g, GNU L/K, FIFO
    const bad_types = [_]u8{ '5', '2', '1', 'x', 'g', 'L', 'K', '6' };
    for (bad_types) |tf| {
        var tar: std.ArrayList(u8) = .empty;
        defer tar.deinit(gpa);
        const hdr = try archive.makeUstarHeader("sub", 0, tf);
        try appendTarEntry(gpa, &tar, &hdr, "");
        try finishTar(gpa, &tar);
        const gz = try gzipRaw(gpa, tar.items);
        defer gpa.free(gz);
        try std.testing.expectError(error.UnsupportedEntryType, archive.validateSlice(gpa, gz));
    }
}

test "archive: rejects path escapes, Windows reserved names, and disallowed files" {
    const gpa = std.testing.allocator;

    const invalid_paths = [_][]const u8{
        "/abs.mah",
        "sub/",
        "../escape.mah",
        "sub/../escape.mah",
        "./init.mah",
        "a//b.mah",
        "a\\b.mah",
        ".hidden.mah",
        "bad.",
        "sub/bad./a.mah",
        "space name.mah",
        "con.mah",
        "NUL.mah",
        "sub/COM1.mah",
        "lpt9/a.mah",
        "Aux/init.mah",
    };
    for (invalid_paths) |bad_path| {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = bad_path, .content = "return 1\n" },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidPath, archive.validateSlice(gpa, gz));
    }

    const disallowed_paths = [_][]const u8{
        "foo.lua",
        "sub/README.md",
        "sub/mahina.toml",
        "data.json",
        "wrapper/mahina.toml",
        "INIT.MAH",
    };
    for (disallowed_paths) |bad_path| {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = bad_path, .content = "x" },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.DisallowedFile, archive.validateSlice(gpa, gz));
    }
}

test "archive: rejects case-insensitive duplicates, file/dir conflicts, and x.mah beside x/init.mah" {
    const gpa = std.testing.allocator;

    // Duplicate differing only in case
    {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = "Init.mah", .content = valid_init },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.DuplicatePath, archive.validateSlice(gpa, gz));
    }

    // File vs dir conflict (both orders, case-insensitive)
    {
        const gz1 = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = "README", .content = "hi" },
            .{ .path = "readme/a.mah", .content = "return 1\n" },
        });
        defer gpa.free(gz1);
        try std.testing.expectError(error.FileDirConflict, archive.validateSlice(gpa, gz1));

        const gz2 = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = "readme/a.mah", .content = "return 1\n" },
            .{ .path = "README", .content = "hi" },
        });
        defer gpa.free(gz2);
        try std.testing.expectError(error.FileDirConflict, archive.validateSlice(gpa, gz2));
    }

    // x.mah beside x/init.mah (root, nested, init/init.mah, case-insensitive, both orders)
    const conflicts = [_][2][]const u8{
        .{ "foo.mah", "foo/init.mah" },
        .{ "foo/init.mah", "foo.mah" },
        .{ "a/b/foo.mah", "a/b/foo/init.mah" },
        .{ "a/b/foo/init.mah", "a/b/foo.mah" },
        .{ "Foo.mah", "foo/init.mah" },
        .{ "Sub/Bar.mah", "sub/bar/init.mah" },
    };
    for (conflicts) |pair| {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = pair[0], .content = "return 1\n" },
            .{ .path = pair[1], .content = "return 2\n" },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.ModuleFileDirConflict, archive.validateSlice(gpa, gz));
    }

    // init.mah beside init/init.mah (both orders)
    {
        const gz1 = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init.mah", .content = valid_init },
            .{ .path = "init/init.mah", .content = "return 2\n" },
        });
        defer gpa.free(gz1);
        try std.testing.expectError(error.ModuleFileDirConflict, archive.validateSlice(gpa, gz1));

        const gz2 = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
            .{ .path = "init/init.mah", .content = "return 2\n" },
            .{ .path = "init.mah", .content = valid_init },
        });
        defer gpa.free(gz2);
        try std.testing.expectError(error.ModuleFileDirConflict, archive.validateSlice(gpa, gz2));
    }
}

test "archive: rejects missing required files and invalid installed_package manifests" {
    const gpa = std.testing.allocator;

    // Missing mahina.toml
    {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "init.mah", .content = valid_init },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.MissingManifest, archive.validateSlice(gpa, gz));
    }

    // Missing init.mah
    {
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = valid_manifest },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.MissingEntrypoint, archive.validateSlice(gpa, gz));
    }

    // Invalid manifest (path dep forbidden in installed_package mode)
    {
        const bad_manifest =
            \\version = 1
            \\[package]
            \\name = "acme/demo"
            \\version = "1.2.3"
            \\mahina = "0.2.0"
            \\[dependencies]
            \\local = "path:../local"
            \\
        ;
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = bad_manifest },
            .{ .path = "init.mah", .content = valid_init },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.InvalidManifest, archive.validateSlice(gpa, gz));
    }

    // Manifest too large (> 256 KiB)
    {
        const big_manifest = try gpa.alloc(u8, archive.max_manifest_bytes + 1);
        defer gpa.free(big_manifest);
        @memset(big_manifest, ' ');
        const gz = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = big_manifest },
            .{ .path = "init.mah", .content = valid_init },
        });
        defer gpa.free(gz);
        try std.testing.expectError(error.ManifestTooLarge, archive.validateSlice(gpa, gz));
    }
}

test "archive: enforces packed size, unpacked size, file count, and zero-block bomb limits" {
    const gpa = std.testing.allocator;

    // 1. Packed > 4 MiB: build a valid > 4 MiB gzip stream via Compress.Raw
    // (stored blocks = ~1:1 size, fast and valid deflate) so Decompress consumes
    // > 4 MiB of packed bytes and trips PackedCounter -> ArchiveTooLarge.
    {
        var packed_out: std.Io.Writer.Allocating = try .initCapacity(gpa, archive.max_packed_bytes + 4096);
        defer packed_out.deinit();
        var raw_buf: [8192]u8 = undefined;
        var raw_comp = try std.compress.flate.Compress.Raw.init(&packed_out.writer, &raw_buf, .gzip);
        const zeros: [4096]u8 = @splat(0);
        // Write enough zeros (~4.1 MiB) so packed stored blocks exceed 4 MiB.
        var written: usize = 0;
        while (written < archive.max_packed_bytes + 8192) : (written += zeros.len) {
            try raw_comp.writer.writeAll(&zeros);
        }
        try raw_comp.finish();
        try std.testing.expect(packed_out.writer.end > archive.max_packed_bytes);
        try std.testing.expectError(error.ArchiveTooLarge, archive.validateSlice(gpa, packed_out.written()));
    }

    // 2. Unpacked payload > 32 MiB (highly compressible zeros -> tiny packed archive)
    {
        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
        defer out.deinit();
        const comp = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(comp);
        const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(comp_buf);
        comp.* = try std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, .fastest);

        const h1 = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try comp.writer.writeAll(&h1);
        try comp.writer.writeAll(valid_manifest);
        const pad1 = (archive.tar_block_size - (valid_manifest.len % archive.tar_block_size)) % archive.tar_block_size;
        try comp.writer.splatByteAll(0, pad1);

        const big_size: u64 = archive.max_unpacked_bytes + 1;
        const h2 = try archive.makeUstarHeader("big.mah", big_size, '0');
        try comp.writer.writeAll(&h2);
        // Header alone exceeds max_unpacked_bytes; archive rejects before reading payload!
        try comp.writer.splatByteAll(0, 1024);
        try comp.finish();

        try std.testing.expectError(error.UnpackedTooLarge, archive.validateSlice(gpa, out.written()));
    }

    // 3. Too many files (> 2,000)
    {
        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
        defer out.deinit();
        const comp = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(comp);
        const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(comp_buf);
        comp.* = try std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, .fastest);

        const h_m = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try comp.writer.writeAll(&h_m);
        try comp.writer.writeAll(valid_manifest);
        try comp.writer.splatByteAll(0, (archive.tar_block_size - (valid_manifest.len % archive.tar_block_size)) % archive.tar_block_size);

        var name_buf: [32]u8 = undefined;
        for (0..archive.max_files) |i| {
            const name = std.fmt.bufPrint(&name_buf, "f{d}.mah", .{i}) catch unreachable;
            const h = try archive.makeUstarHeader(name, 0, '0');
            try comp.writer.writeAll(&h);
        }
        try comp.writer.splatByteAll(0, archive.tar_block_size * 2);
        try comp.finish();

        try std.testing.expectError(error.TooManyFiles, archive.validateSlice(gpa, out.written()));
    }

    // 4. Zero-block trailer bomb (> max_tar_stream_bytes of all-zero trailer)
    {
        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
        defer out.deinit();
        const comp = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(comp);
        const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(comp_buf);
        comp.* = try std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, .fastest);

        const h_m = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try comp.writer.writeAll(&h_m);
        try comp.writer.writeAll(valid_manifest);
        try comp.writer.splatByteAll(0, (archive.tar_block_size - (valid_manifest.len % archive.tar_block_size)) % archive.tar_block_size);

        const h_i = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        try comp.writer.writeAll(&h_i);
        try comp.writer.writeAll(valid_init);
        try comp.writer.splatByteAll(0, (archive.tar_block_size - (valid_init.len % archive.tar_block_size)) % archive.tar_block_size);

        // Stream ~35 MiB of zeros after the entries (compresses to ~35 KiB).
        var zeros_written: u64 = 0;
        while (zeros_written <= archive.max_tar_stream_bytes + 4096) : (zeros_written += 65536) {
            try comp.writer.splatByteAll(0, 65536);
        }
        try comp.finish();
        try std.testing.expect(out.writer.end < 256 * 1024);

        try std.testing.expectError(error.TarStreamTooLarge, archive.validateSlice(gpa, out.written()));
    }
}

test "archive: streaming peak heap stays O(1) on 12 MiB unpacked archive" {
    const gpa = std.testing.allocator;

    // Build a valid archive with a 12 MiB compressible `.mah` payload.
    const big_size: usize = 12 * 1024 * 1024;
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
    defer out.deinit();
    {
        const comp = try gpa.create(std.compress.flate.Compress);
        defer gpa.destroy(comp);
        const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(comp_buf);
        comp.* = try std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, .fastest);

        const h_m = try archive.makeUstarHeader("mahina.toml", valid_manifest.len, '0');
        try comp.writer.writeAll(&h_m);
        try comp.writer.writeAll(valid_manifest);
        try comp.writer.splatByteAll(0, (archive.tar_block_size - (valid_manifest.len % archive.tar_block_size)) % archive.tar_block_size);

        const h_i = try archive.makeUstarHeader("init.mah", valid_init.len, '0');
        try comp.writer.writeAll(&h_i);
        try comp.writer.writeAll(valid_init);
        try comp.writer.splatByteAll(0, (archive.tar_block_size - (valid_init.len % archive.tar_block_size)) % archive.tar_block_size);

        const h_b = try archive.makeUstarHeader("big.mah", big_size, '0');
        try comp.writer.writeAll(&h_b);
        var rem = big_size;
        while (rem > 0) {
            const n = @min(rem, 65536);
            try comp.writer.splatByteAll(' ', n);
            rem -= n;
        }
        // big_size is a multiple of 512, so pad == 0.
        try comp.writer.splatByteAll(0, archive.tar_block_size * 2);
        try comp.finish();
    }

    const CountingSink = struct {
        bytes: u64 = 0,
        files: usize = 0,

        fn onBegin(ctx: *anyopaque, _: []const u8, _: u64) archive.Sink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.files += 1;
        }
        fn onChunk(ctx: *anyopaque, chunk: []const u8) archive.Sink.SinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bytes += chunk.len;
        }
        fn onEnd(_: *anyopaque) archive.Sink.SinkError!void {}
    };

    var tracker = mem_mod.TrackingAllocator.init(gpa);
    var sink_state: CountingSink = .{};
    const sink: archive.Sink = .{
        .ctx = &sink_state,
        .onFileBegin = CountingSink.onBegin,
        .onFileChunk = CountingSink.onChunk,
        .onFileEnd = CountingSink.onEnd,
    };

    var fixed: std.Io.Reader = .fixed(out.written());
    var summary = try archive.unpack(tracker.allocator(), &fixed, sink);
    summary.deinit();

    try std.testing.expectEqual(@as(usize, 3), sink_state.files);
    try std.testing.expectEqual(@as(u64, valid_manifest.len + valid_init.len + big_size), sink_state.bytes);
    // Peak heap must remain O(1) (~64 KiB deflate window + small maps), well under 512 KiB.
    try std.testing.expect(tracker.stats.peak_bytes < 512 * 1024);
    try std.testing.expectEqual(@as(usize, 0), tracker.stats.live_bytes);
}

test "archive: allocation failures leak nothing" {
    const base_gpa = std.testing.allocator;
    const bytes = try archive.buildTarGz(base_gpa, &.{
        .{ .path = "mahina.toml", .content = valid_manifest },
        .{ .path = "init.mah", .content = valid_init },
        .{ .path = "sub/a.mah", .content = "return 1\n" },
        .{ .path = "sub/nested/b.mah", .content = "return 2\n" },
        .{ .path = "README.md", .content = "# hi\n" },
    });
    defer base_gpa.free(bytes);

    const Runner = struct {
        fn run(alloc: std.mem.Allocator, data: []const u8) !void {
            var summary = try archive.validateSlice(alloc, data);
            summary.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(base_gpa, Runner.run, .{bytes});
}
