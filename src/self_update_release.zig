//! CLI release lookup and verified staging (doc 97). No updater state or path
//! creation: archives can only write to the scratch handles the caller owns.
const std = @import("std");
const builtin = @import("builtin");
const pkg_http = @import("pkg_http.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ.Map;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Crc32 = std.hash.Crc32;
const flate = std.compress.flate;
const zip = std.zip;
const eql = std.mem.eql;

pub const Release = std.SemanticVersion;

const max_listing_bytes = 4 * 1024 * 1024;
const max_listing_pages = 32;
const max_sums_bytes = 64 * 1024;
const max_archive_bytes = 64 * 1024 * 1024;
const max_executable_bytes = 128 * 1024 * 1024;
// Also bound decompression of ignored tar payloads, padding, and trailers.
const max_tar_bytes = max_executable_bytes + 1024 * 1024;
const chunk_bytes = 16 * 1024;

/// `base` is compiled into the release CLI. Only its explicit test build may
/// supply a plaintext base, and such a base must address numeric loopback.
pub fn latest(gpa: Allocator, io: Io, env: *const Environ, base: []const u8) !Release {
    const origin = try Base.parse(base);
    var client = try origin.client(gpa, io, env);
    defer client.deinit();
    var body: Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    var result: Listing = .{};
    var remaining: usize = max_listing_bytes;
    var url_buf: [8192]u8 = undefined;
    for (0..max_listing_pages) |_| {
        const url = if (result.cursor_len == 0)
            try std.fmt.bufPrint(&url_buf, "{s}?limit=100", .{origin.url})
        else
            try std.fmt.bufPrint(&url_buf, "{s}?limit=100&cursor={s}", .{ origin.url, result.cursor[0..result.cursor_len] });
        body.clearRetainingCapacity();
        _ = try get(&client, origin, &body.writer, url, remaining, false);
        const bytes = body.written();
        remaining -= bytes.len;
        try parseListing(gpa, bytes, &result);
        if (result.cursor_len == 0) return result.best orelse error.NoStableRelease;
        if (remaining == 0) return error.ResponseTooLarge;
    }
    return error.ReleasePaginationLimit;
}

/// Both handles are distinct, private, newly created empty regular files.
/// `archive_file` must be readable and writable; `stage_file` must be writable.
/// On any error the caller must discard both scratch files, including any
/// partially extracted stage. No permissions or ownership are changed here.
pub fn stage(
    gpa: Allocator,
    io: Io,
    env: *const Environ,
    base: []const u8,
    release: Release,
    archive_file: Io.File,
    stage_file: Io.File,
) !void {
    if (release.pre != null or release.build != null) return error.InvalidReleaseVersion;
    const origin = try Base.parse(base);
    const platform = platformFor(builtin.cpu.arch, builtin.os.tag) orelse return error.UnsupportedReleasePlatform;
    const windows = builtin.os.tag == .windows;
    var asset_buf: [128]u8 = undefined;
    const asset = try std.fmt.bufPrint(&asset_buf, "mahina-v{f}-{s}.{s}", .{ release, platform, if (windows) "zip" else "tar.gz" });
    var url_buf: [8192]u8 = undefined;
    var client = try origin.client(gpa, io, env);
    defer client.deinit();
    const want = blk: {
        var sums: Io.Writer.Allocating = .init(gpa);
        defer sums.deinit();
        const url = try std.fmt.bufPrint(&url_buf, "{s}/download/v{f}/mahina-v{f}-SHA256SUMS", .{ origin.url, release, release });
        _ = try get(&client, origin, &sums.writer, url, max_sums_bytes, false);
        break :blk try checksum(sums.written(), asset);
    };
    {
        var buffer: [chunk_bytes]u8 = undefined;
        var output = archive_file.writer(io, &buffer);
        const url = try std.fmt.bufPrint(&url_buf, "{s}/download/v{f}/{s}", .{ origin.url, release, asset });
        const actual = try get(&client, origin, &output.interface, url, max_archive_bytes, true);
        if (!eql(u8, &want, &actual.sha256.?)) return error.ReleaseChecksumMismatch;
        try output.flush();
    }

    var input_buf: [chunk_bytes]u8 = undefined;
    var input = archive_file.reader(io, &input_buf);
    var output_buf: [chunk_bytes]u8 = undefined;
    var output = stage_file.writer(io, &output_buf);
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "mahina-{s}/mahina{s}", .{ platform, if (windows) ".exe" else "" });
    if (windows) try extractZip(gpa, &input, &output.interface, path) else try extractTarGz(gpa, &input.interface, &output.interface, path);
    try output.flush();
}

const Base = struct {
    url: []const u8,
    loopback: bool,

    fn parse(raw: []const u8) !Base {
        for (raw) |c| if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidReleaseBase;
        const uri = std.Uri.parse(raw) catch return error.InvalidReleaseBase;
        const host = uri.host orelse return error.InvalidReleaseBase;
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null)
            return error.InvalidReleaseBase;
        const url = std.mem.trimEnd(u8, raw, "/");
        if (std.mem.startsWith(u8, raw, "https://")) return .{ .url = url, .loopback = false };
        if (std.mem.startsWith(u8, raw, "http://127.0.0.1:") and
            host == .percent_encoded and eql(u8, host.percent_encoded, "127.0.0.1") and
            uri.port != null and uri.port.? != 0)
            return .{ .url = url, .loopback = true };
        return error.InvalidReleaseBase;
    }

    fn client(self: Base, gpa: Allocator, io: Io, env: *const Environ) !pkg_http.Client {
        return pkg_http.Client.init(gpa, io, .{ .environ_map = if (self.loopback) null else env });
    }
};

fn get(client: *pkg_http.Client, base: Base, writer: *Io.Writer, url: []const u8, limit: usize, hash: bool) !pkg_http.Client.ResponseMeta {
    const meta = try client.getToWriter(writer, .{
        .url = url,
        .max_bytes = limit,
        .compute_sha256 = hash,
        .timeout_ms = if (hash) 240_000 else 30_000,
        // Never let the explicit plaintext fixture escape loopback via a redirect.
        .max_redirects = if (base.loopback) 0 else 10,
    });
    if (meta.status != .ok) return error.ReleaseHttpStatus;
    return meta;
}

fn platformFor(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag) ?[]const u8 {
    return switch (arch) {
        .x86_64 => switch (os) {
            .linux => "x86_64-linux",
            .macos => "x86_64-macos",
            .windows => "x86_64-windows",
            else => null,
        },
        .aarch64 => switch (os) {
            .linux => "aarch64-linux",
            .macos => "aarch64-macos",
            .windows => "aarch64-windows",
            else => null,
        },
        else => null,
    };
}

const Listing = struct {
    best: ?Release = null,
    cursor: [128]u8 = undefined,
    cursor_len: usize = 0,
};

/// Walk the listing without materializing the release notes or assets. Keep a
/// single reusable buffer for JSON strings requiring escape decoding.
fn parseListing(gpa: Allocator, bytes: []const u8, result: *Listing) !void {
    var scan: std.json.Scanner = .initCompleteInput(gpa, bytes);
    defer scan.deinit();
    var scratch: std.array_list.Managed(u8) = .init(gpa);
    defer scratch.deinit();
    const previous_len = result.cursor_len;
    result.cursor_len = 0;
    var found_releases = false;
    var found_cursor = false;
    if (try scan.next() != .object_begin) return error.InvalidReleaseListing;
    while (try scan.peekNextTokenType() == .string) {
        const key = try jsonString(&scan, &scratch);
        if (eql(u8, key, "releases")) {
            if (found_releases or try scan.next() != .array_begin) return error.InvalidReleaseListing;
            found_releases = true;
            while (try scan.peekNextTokenType() != .array_end) {
                if (try scan.next() != .object_begin) return error.InvalidReleaseListing;
                const candidate = (try parseRelease(&scan, &scratch)) orelse continue;
                if (result.best == null or candidate.order(result.best.?) == .gt) result.best = candidate;
            }
            if (try scan.next() != .array_end) return error.InvalidReleaseListing;
        } else if (eql(u8, key, "next_cursor")) {
            if (found_cursor) return error.InvalidReleaseListing;
            found_cursor = true;
            if (try scan.peekNextTokenType() == .null) {
                _ = try scan.next();
            } else {
                const cursor = try jsonString(&scan, &scratch);
                if (cursor.len == 0 or cursor.len > result.cursor.len) return error.InvalidReleaseCursor;
                // Gothab's cursor is a timestamp plus UUID. Only URL-unreserved
                // characters can enter the query, never a new URL argument.
                for (cursor) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.' and c != '~')
                    return error.InvalidReleaseCursor;
                if (eql(u8, cursor, result.cursor[0..previous_len])) return error.InvalidReleaseCursor;
                @memcpy(result.cursor[0..cursor.len], cursor);
                result.cursor_len = cursor.len;
            }
        } else try scan.skipValue();
    }
    if (!found_releases or try scan.next() != .object_end or try scan.next() != .end_of_document)
        return error.InvalidReleaseListing;
}

fn jsonString(scan: *std.json.Scanner, scratch: *std.array_list.Managed(u8)) ![]const u8 {
    if (try scan.peekNextTokenType() != .string) return error.InvalidReleaseListing;
    scratch.clearRetainingCapacity();
    return (try scan.allocNextIntoArrayListMax(scratch, .alloc_if_needed, max_listing_bytes)) orelse scratch.items;
}

fn parseRelease(scan: *std.json.Scanner, scratch: *std.array_list.Managed(u8)) !?Release {
    var saw_tag = false;
    var tag: ?Release = null;
    var draft: ?bool = null;
    var prerelease: ?bool = null;
    while (try scan.peekNextTokenType() == .string) {
        const key = try jsonString(scan, scratch);
        if (eql(u8, key, "tag_name")) {
            if (saw_tag) return error.InvalidReleaseListing;
            saw_tag = true;
            tag = stableTag(try jsonString(scan, scratch));
        } else if (eql(u8, key, "is_draft")) {
            if (draft != null) return error.InvalidReleaseListing;
            draft = try jsonBool(scan);
        } else if (eql(u8, key, "is_prerelease")) {
            if (prerelease != null) return error.InvalidReleaseListing;
            prerelease = try jsonBool(scan);
        } else try scan.skipValue();
    }
    if (try scan.next() != .object_end) return error.InvalidReleaseListing;
    return if (draft == false and prerelease == false) tag else null;
}

fn jsonBool(scan: *std.json.Scanner) !bool {
    return switch (try scan.next()) {
        .true => true,
        .false => false,
        else => error.InvalidReleaseListing,
    };
}

fn stableTag(tag: []const u8) ?Release {
    // Three 64-bit decimal parts, two dots and the leading v.
    if (tag.len < 6 or tag.len > 1 + 3 * 20 + 2 or tag[0] != 'v') return null;
    // parseUnsigned used by SemanticVersion accepts underscores; asset tags
    // are canonical ASCII vX.Y.Z only and must round-trip through formatting.
    for (tag[1..]) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    return Release.parse(tag[1..]) catch null;
}

fn checksum(sums: []const u8, asset: []const u8) ![Sha256.digest_length]u8 {
    var found: ?[Sha256.digest_length]u8 = null;
    var lines = std.mem.splitScalar(u8, sums, '\n');
    const hex_len = 2 * Sha256.digest_length;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line.len <= hex_len + 2 or line[hex_len] != ' ' or
            (line[hex_len + 1] != ' ' and line[hex_len + 1] != '*')) return error.InvalidReleaseChecksum;
        if (!eql(u8, line[hex_len + 2 ..], asset)) continue;
        if (found != null) return error.DuplicateReleaseChecksum;
        var digest: [Sha256.digest_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, line[0..hex_len]) catch return error.InvalidReleaseChecksum;
        found = digest;
    }
    return found orelse error.MissingReleaseChecksum;
}

/// These release tars are GNU `tar --format=gnu` archives with short names;
/// accept plain ustar too, but not metadata that could alias a different path.
fn extractTarGz(gpa: Allocator, input: *Io.Reader, output: *Io.Writer, path: []const u8) !void {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var decomp: flate.Decompress = .init(input, .gzip, window);
    var tar: TarStream = .{ .reader = &decomp.reader };
    try tar.extract(output, path);
    const footer = decomp.container_metadata.gzip;
    if (footer.count != tar.bytes or footer.crc != tar.crc.final()) return error.InvalidReleaseArchive;
    try requireEof(input);
}

const TarStream = struct {
    reader: *Io.Reader,
    bytes: usize = 0,
    crc: Crc32 = .init(),

    const block_size = 512;

    fn read(self: *TarStream, buf: []u8) !usize {
        // Read at most one byte past the global bound, to distinguish exact EOF.
        const len = try self.reader.readSliceShort(buf[0..@min(buf.len, max_tar_bytes - self.bytes + 1)]);
        if (len > max_tar_bytes - self.bytes) return error.ReleaseArchiveTooLarge;
        self.bytes += len;
        self.crc.update(buf[0..len]);
        return len;
    }

    fn extract(self: *TarStream, output: *Io.Writer, path: []const u8) !void {
        var found = false;
        var header: [block_size]u8 = undefined;
        var scratch: [chunk_bytes]u8 = undefined;
        while (true) {
            if (try self.read(&header) != block_size) return error.InvalidReleaseArchive;
            if (std.mem.allEqual(u8, &header, 0)) break;
            const ustar = eql(u8, header[257..265], "ustar\x0000");
            if (!ustar and !eql(u8, header[257..265], "ustar  \x00")) return error.InvalidReleaseArchive;
            var computed: u32 = 8 * ' ';
            for (header[0..148]) |byte| computed += byte;
            for (header[156..]) |byte| computed += byte;
            if (try parseTarOctal(header[148..156]) != computed) return error.InvalidReleaseArchive;
            const name = try tarString(header[0..100]);
            const prefix = if (ustar) try tarString(header[345..500]) else "";
            const matches = if (prefix.len == 0) eql(u8, name, path) else path.len > prefix.len and eql(u8, prefix, path[0..prefix.len]) and
                path[prefix.len] == '/' and eql(u8, name, path[prefix.len + 1 ..]);
            const size = try parseTarOctal(header[124..136]);
            const tag = header[156];
            if (tag != 0 and tag != '0' and tag != '5') return error.UnsupportedReleaseArchiveEntry;
            if (tag == '5' and size != 0) return error.InvalidReleaseArchive;
            if (!std.mem.allEqual(u8, header[157..257], 0)) return error.InvalidReleaseArchive;
            if (matches) {
                if (found) return error.DuplicateReleaseExecutable;
                if (tag == '5' or size == 0) return error.InvalidReleaseExecutable;
                if (size > max_executable_bytes) return error.ReleaseExecutableTooLarge;
                found = true;
            }
            if (size > max_tar_bytes - self.bytes) return error.ReleaseArchiveTooLarge;
            var remaining: usize = @intCast(size);
            while (remaining > 0) {
                const block = scratch[0..@min(remaining, scratch.len)];
                if (try self.read(block) != block.len) return error.InvalidReleaseArchive;
                if (matches) try output.writeAll(block);
                remaining -= block.len;
            }
            const padding = scratch[0 .. (block_size - size % block_size) % block_size];
            if (try self.read(padding) != padding.len or !std.mem.allEqual(u8, padding, 0))
                return error.InvalidReleaseArchive;
        }
        // Require both end blocks and only zero padding until the gzip footer.
        if (try self.read(&header) != block_size or !std.mem.allEqual(u8, &header, 0))
            return error.InvalidReleaseArchive;
        while (true) {
            const len = try self.read(&scratch);
            if (!std.mem.allEqual(u8, scratch[0..len], 0)) return error.InvalidReleaseArchive;
            if (len == 0) break;
        }
        if (self.bytes % block_size != 0) return error.InvalidReleaseArchive;
        if (!found) return error.MissingReleaseExecutable;
    }
};

fn tarString(field: []const u8) ![]const u8 {
    for (field, 0..) |c, i| if (c == 0) {
        if (!std.mem.allEqual(u8, field[i..], 0)) return error.InvalidReleaseArchive;
        return field[0..i];
    };
    return field;
}

fn parseTarOctal(field: []const u8) !u64 {
    var value: u64 = 0;
    var digits = false;
    for (field, 0..) |c, i| switch (c) {
        '0'...'7' => {
            digits = true;
            value = value * 8 + (c - '0');
        },
        0, ' ' => {
            if (!digits and c == ' ') continue;
            for (field[i..]) |tail| if (tail != 0 and tail != ' ') return error.InvalidReleaseArchive;
            break;
        },
        else => return error.InvalidReleaseArchive,
    };
    return if (digits) value else error.InvalidReleaseArchive;
}

/// The release maker writes a single-disk ZIP32 (`zip -X`). Read the directory
/// using std's header layouts; std.zip.Entry.extractTo doesn't limit input to
/// the compressed extent, compare the full local name, or validate CRC/EOF.
fn extractZip(gpa: Allocator, input: *Io.File.Reader, output: *Io.Writer, path: []const u8) !void {
    const archive_len = try input.getSize();
    if (archive_len > max_archive_bytes) return error.ReleaseArchiveTooLarge;
    const end = try zip.EndRecord.findFile(input);
    if (end.need_zip64() or end.disk_number != 0 or end.central_directory_disk_number != 0 or
        end.record_count_disk != end.record_count_total) return error.UnsupportedReleaseZip;
    const central_start: u64 = end.central_directory_offset;
    const central_end = central_start + end.central_directory_size;
    if (central_end + @sizeOf(zip.EndRecord) + end.comment_len != archive_len) return error.InvalidReleaseArchive;

    const reader = &input.interface;
    var pos = central_start;
    var selected: ?zip.CentralDirectoryFileHeader = null;
    for (0..end.record_count_total) |_| {
        if (pos + @sizeOf(zip.CentralDirectoryFileHeader) > central_end) return error.InvalidReleaseArchive;
        try input.seekTo(pos);
        const header = try reader.takeStruct(zip.CentralDirectoryFileHeader, .little);
        if (!eql(u8, &header.signature, &zip.central_file_header_sig)) return error.InvalidReleaseArchive;
        pos += @sizeOf(zip.CentralDirectoryFileHeader) + @as(u64, header.filename_len) + header.extra_len + header.comment_len;
        if (pos > central_end) return error.InvalidReleaseArchive;
        if (header.filename_len != path.len or !eql(u8, try reader.take(path.len), path)) continue;
        if (selected != null) return error.DuplicateReleaseExecutable;
        selected = header;
    }
    if (pos != central_end) return error.InvalidReleaseArchive;
    const entry = selected orelse return error.MissingReleaseExecutable;
    if (entry.uncompressed_size == 0) return error.InvalidReleaseExecutable;
    if (entry.uncompressed_size > max_executable_bytes) return error.ReleaseExecutableTooLarge;
    const attributes = entry.external_file_attributes;
    const file_type = (attributes >> 16) & 0o170000;
    if ((attributes & 0x18) != 0 or (file_type != 0 and file_type != 0o100000)) return error.InvalidReleaseExecutable;
    const flags: u16 = @bitCast(entry.flags);
    // Compression level (bits 1/2), data descriptor (bit 3), UTF-8 (bit 11).
    const allowed_flags: u16 = 0x080e;
    if (flags & ~allowed_flags != 0 or entry.disk_number != 0) return error.UnsupportedReleaseZip;
    const has_descriptor = flags & 8 != 0;
    if (@as(u64, entry.local_file_header_offset) + @sizeOf(zip.LocalFileHeader) > central_start)
        return error.InvalidReleaseArchive;
    try input.seekTo(entry.local_file_header_offset);
    const local = try reader.takeStruct(zip.LocalFileHeader, .little);
    if (!eql(u8, &local.signature, &zip.local_file_header_sig) or local.filename_len != path.len or
        local.version_needed_to_extract != entry.version_needed_to_extract or
        @as(u16, @bitCast(local.flags)) != flags or local.compression_method != entry.compression_method or
        !zipFieldMatches(local.crc32, entry.crc32, has_descriptor) or
        !zipFieldMatches(local.compressed_size, entry.compressed_size, has_descriptor) or
        !zipFieldMatches(local.uncompressed_size, entry.uncompressed_size, has_descriptor)) return error.InvalidReleaseArchive;
    const data_pos = @as(u64, entry.local_file_header_offset) + @sizeOf(zip.LocalFileHeader) + local.filename_len + local.extra_len;
    const data_end = data_pos + entry.compressed_size;
    if (data_end > central_start or !eql(u8, try reader.take(path.len), path)) return error.InvalidReleaseArchive;
    try input.seekTo(data_pos);
    var packed_buf: [chunk_bytes]u8 = undefined;
    var compressed = reader.limited(.limited(entry.compressed_size), &packed_buf);
    const crc = switch (entry.compression_method) {
        .store => blk: {
            if (entry.compressed_size != entry.uncompressed_size) return error.InvalidReleaseArchive;
            break :blk try zipPayload(&compressed.interface, output, entry.uncompressed_size);
        },
        .deflate => blk: {
            const window = try gpa.alloc(u8, flate.max_window_len);
            defer gpa.free(window);
            var decomp: flate.Decompress = .init(&compressed.interface, .raw, window);
            break :blk try zipPayload(&decomp.reader, output, entry.uncompressed_size);
        },
        else => return error.UnsupportedReleaseZip,
    };
    if (compressed.remaining != .nothing or compressed.interface.bufferedLen() != 0 or crc != entry.crc32)
        return error.InvalidReleaseArchive;
    if (has_descriptor) try zipDescriptor(input, data_end, central_start, entry);
}

fn zipFieldMatches(local: u32, central: u32, descriptor: bool) bool {
    return local == central or (descriptor and local == 0);
}

fn zipDescriptor(input: *Io.File.Reader, offset: u64, end: u64, entry: zip.CentralDirectoryFileHeader) !void {
    if (offset + 12 > end) return error.InvalidReleaseArchive;
    try input.seekTo(offset);
    const reader = &input.interface;
    const first = try reader.takeInt(u32, .little);
    const second = try reader.takeInt(u32, .little);
    const third = try reader.takeInt(u32, .little);
    if (first == entry.crc32 and second == entry.compressed_size and third == entry.uncompressed_size) return;
    if (first != 0x08074b50 or second != entry.crc32 or third != entry.compressed_size or
        offset + 16 > end or try reader.takeInt(u32, .little) != entry.uncompressed_size) return error.InvalidReleaseArchive;
}

fn zipPayload(input: *Io.Reader, output: *Io.Writer, size: usize) !u32 {
    var crc: Crc32 = .init();
    var scratch: [chunk_bytes]u8 = undefined;
    var remaining = size;
    while (remaining > 0) {
        const bytes = scratch[0..@min(remaining, scratch.len)];
        try input.readSliceAll(bytes);
        crc.update(bytes);
        try output.writeAll(bytes);
        remaining -= bytes.len;
    }
    try requireEof(input);
    return crc.final();
}

fn requireEof(input: *Io.Reader) !void {
    _ = input.takeByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => |e| return e,
    };
    return error.InvalidReleaseArchive;
}

const testing = std.testing;

test "release listing counts only stable canonical tags and ignores nested fields" {
    var result: Listing = .{};
    try parseListing(testing.allocator,
        \\{"next_cursor":"-1.aaa", "releases":[
        \\{"is_prerelease":false,"tag\u005fname":"v2.9.0","is_draft":false},
        \\{"tag_name":"v2.10.1","is_draft":false,"is_prerelease":false},
        \\{"tag_name":"v99.0.0","is_draft":true,"is_prerelease":false},
        \\{"tag_name":"v98.0.0","is_draft":false,"is_prerelease":true},
        \\{"tag_name":"v97.0.0+build","is_draft":false,"is_prerelease":false},
        \\{"tag_name":"v96.0.0-rc.1","is_draft":false,"is_prerelease":false},
        \\{"tag_name":"v095.0.0","is_draft":false,"is_prerelease":false},
        \\{"tag_name":"v9_4.0.0","is_draft":false,"is_prerelease":false},
        \\{"tag_name":"v93.0.0","is_prerelease":false},
        \\{"body":{"tag_name":"v92.0.0","is_draft":false,"is_prerelease":false}}
        \\]}
    , &result);
    try testing.expectEqual(Release{ .major = 2, .minor = 10, .patch = 1 }, result.best.?);
    try testing.expectEqualStrings("-1.aaa", result.cursor[0..result.cursor_len]);
    try parseListing(testing.allocator, "{\"releases\":[]}", &result);
    try testing.expectEqual(0, result.cursor_len);
    try testing.expectError(error.InvalidReleaseCursor, parseListing(testing.allocator, "{\"releases\":[],\"next_cursor\":\"a&x=2\"}", &result));
    try testing.expectError(error.InvalidReleaseListing, parseListing(testing.allocator, "{\"releases\":[1]}", &result));
    try testing.expectError(error.InvalidReleaseListing, parseListing(testing.allocator, "{\"releases\":[{\"tag_name\":\"v5.0.0\",\"tag_name\":\"v4.0.0\"}]}", &result));
}

test "release checksum requires one exact GNU checksum record" {
    const hex = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    const name = "mahina-v1.2.3-x86_64-linux.tar.gz";
    const other = "mahina-v1.2.3-aarch64-linux.tar.gz";
    const digest = try checksum(hex ++ "  " ++ other ++ "\n" ++ hex ++ " *" ++ name ++ "\r\n", name);
    for (0..4) |i| try testing.expectEqualSlices(u8, &.{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef }, digest[i * 8 ..][0..8]);
    try testing.expectError(error.MissingReleaseChecksum, checksum(hex ++ "  " ++ name ++ ".sig\n", name));
    try testing.expectError(error.InvalidReleaseChecksum, checksum("Z" ++ hex[1..] ++ "  " ++ name, name));
    try testing.expectError(error.DuplicateReleaseChecksum, checksum(hex ++ "  " ++ name ++ "\n" ++ hex ++ " *" ++ name, name));
}

test "release origin rejects non-loopback HTTP and URL credentials" {
    try testing.expect((try Base.parse("http://127.0.0.1:65535/")).loopback);
    try testing.expectEqualStrings("https://example.test/releases", (try Base.parse("https://example.test/releases/")).url);
    for ([_][]const u8{ "http://localhost:1234", "http://127.0.0.1.evil.test:1234", "http://127.0.0.1:90@evil.test", "https://user@x.test", "https://x.test/a?b=c", "https://x.test/#b", "ftp://x.test" }) |url| {
        try testing.expectError(error.InvalidReleaseBase, Base.parse(url));
    }
}

fn testDeflateStore(writer: *Io.Writer, data: []const u8) !void {
    try writer.writeAll(&.{1}); // BFINAL=1, BTYPE=stored.
    const len: u16 = @intCast(data.len);
    try writer.writeInt(u16, len, .little);
    try writer.writeInt(u16, ~len, .little);
    try writer.writeAll(data);
}

fn testGzip(buffer: []u8, data: []const u8) ![]u8 {
    var writer: Io.Writer = .fixed(buffer);
    try writer.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3 });
    try testDeflateStore(&writer, data);
    try writer.writeInt(u32, Crc32.hash(data), .little);
    try writer.writeInt(u32, @intCast(data.len), .little);
    return writer.buffered();
}

const TestTarExtra = enum { none, duplicate, link };

fn testTar(buffer: []u8, path: []const u8, payload: []const u8, extra: TestTarExtra) ![]u8 {
    var writer: Io.Writer = .fixed(buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer };
    try tar.writeFileBytes("../../outside", "ignored", .{});
    if (extra == .link) {
        try tar.writeLink(path, "../../outside", .{});
    } else {
        try tar.writeFileBytes(path, payload, .{});
        if (extra == .duplicate) try tar.writeFileBytes(path, payload, .{});
    }
    try tar.finishPedantically();
    return writer.buffered();
}

test "release tar stages one exact plain member and validates the full gzip" {
    const path = "mahina-x86_64-linux/mahina";
    var tar_buf: [4096]u8 = undefined;
    var gzip_buf: [4200]u8 = undefined;
    var result: [32]u8 = undefined;
    for ([_][]const u8{ "other/path", path }) |entry| {
        const tar = try testTar(&tar_buf, entry, "program", .none);
        const gzip = try testGzip(&gzip_buf, tar);
        var input: Io.Reader = .fixed(gzip);
        var output: Io.Writer = .fixed(&result);
        if (!eql(u8, entry, path)) {
            try testing.expectError(error.MissingReleaseExecutable, extractTarGz(testing.allocator, &input, &output, path));
            try testing.expectEqual(0, output.buffered().len);
            continue;
        }
        try extractTarGz(testing.allocator, &input, &output, path);
        try testing.expectEqualStrings("program", output.buffered());
        gzip[gzip.len - 1] ^= 1;
        input = .fixed(gzip);
        output = .fixed(&result);
        try testing.expectError(error.InvalidReleaseArchive, extractTarGz(testing.allocator, &input, &output, path));
        gzip[gzip.len - 1] ^= 1;
        gzip_buf[gzip.len] = 99;
        input = .fixed(gzip_buf[0 .. gzip.len + 1]);
        output = .fixed(&result);
        try testing.expectError(error.InvalidReleaseArchive, extractTarGz(testing.allocator, &input, &output, path));
    }
    for ([_]TestTarExtra{ .duplicate, .link }, [_]anyerror{ error.DuplicateReleaseExecutable, error.UnsupportedReleaseArchiveEntry }) |kind, err| {
        const tar = try testTar(&tar_buf, path, "program", kind);
        var input: Io.Reader = .fixed(try testGzip(&gzip_buf, tar));
        var output: Io.Writer = .fixed(&result);
        try testing.expectError(err, extractTarGz(testing.allocator, &input, &output, path));
    }
}

const TestZipOptions = struct {
    compressed: bool = true,
    descriptor: bool = false,
    duplicate: bool = false,
    local_name: ?[]const u8 = null,
    attributes: u32 = 0o100755 << 16,
    corrupt_crc: bool = false,
    extra_compressed_byte: bool = false,
    output_size: ?u32 = null,
};

fn testZip(buffer: []u8, name: []const u8, data: []const u8, opts: TestZipOptions) ![]u8 {
    var writer: Io.Writer = .fixed(buffer);
    const crc = Crc32.hash(data) ^ @as(u32, @intFromBool(opts.corrupt_crc));
    const method: zip.CompressionMethod = if (opts.compressed) .deflate else .store;
    const flags: u16 = if (opts.descriptor) 8 else 0;
    const packed_len: u32 = @intCast(data.len + @as(usize, if (opts.compressed) 5 else 0) + @intFromBool(opts.extra_compressed_byte));
    const size = opts.output_size orelse @as(u32, @intCast(data.len));
    const local_name = opts.local_name orelse name;
    try writer.writeStruct(zip.LocalFileHeader{
        .signature = zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = @bitCast(flags),
        .compression_method = method,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = if (opts.descriptor) 0 else crc,
        .compressed_size = if (opts.descriptor) 0 else packed_len,
        .uncompressed_size = if (opts.descriptor) 0 else size,
        .filename_len = @intCast(local_name.len),
        .extra_len = 0,
    }, .little);
    try writer.writeAll(local_name);
    if (opts.compressed) try testDeflateStore(&writer, data) else try writer.writeAll(data);
    if (opts.extra_compressed_byte) try writer.writeAll(&.{0});
    if (opts.descriptor) {
        try writer.writeInt(u32, 0x08074b50, .little);
        try writer.writeInt(u32, crc, .little);
        try writer.writeInt(u32, packed_len, .little);
        try writer.writeInt(u32, size, .little);
    }
    const central: u32 = @intCast(writer.buffered().len);
    const entries: u16 = if (opts.duplicate) 2 else 1;
    for (0..entries) |_| {
        try writer.writeStruct(zip.CentralDirectoryFileHeader{
            .signature = zip.central_file_header_sig,
            .version_made_by = 0x0314,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = crc,
            .compressed_size = packed_len,
            .uncompressed_size = size,
            .filename_len = @intCast(name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = opts.attributes,
            .local_file_header_offset = 0,
        }, .little);
        try writer.writeAll(name);
    }
    try writer.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = entries,
        .record_count_total = entries,
        .central_directory_size = @as(u32, @intCast(writer.buffered().len)) - central,
        .central_directory_offset = central,
        .comment_len = 0,
    }, .little);
    return writer.buffered();
}

test "release ZIP enforces exact name, single regular member, extent, CRC and limits" {
    const path = "mahina-x86_64-windows/mahina.exe";
    const cases = [_]struct { opts: TestZipOptions, err: ?anyerror = null }{
        .{ .opts = .{} },
        .{ .opts = .{ .compressed = false } },
        .{ .opts = .{ .descriptor = true } },
        .{ .opts = .{ .duplicate = true }, .err = error.DuplicateReleaseExecutable },
        .{ .opts = .{ .local_name = "mahina-x86_64-windows/MAHINA.EXE" }, .err = error.InvalidReleaseArchive },
        .{ .opts = .{ .attributes = 0o120777 << 16 }, .err = error.InvalidReleaseExecutable },
        .{ .opts = .{ .corrupt_crc = true }, .err = error.InvalidReleaseArchive },
        .{ .opts = .{ .extra_compressed_byte = true }, .err = error.InvalidReleaseArchive },
        .{ .opts = .{ .output_size = 6 }, .err = error.InvalidReleaseArchive },
        .{ .opts = .{ .output_size = 8 }, .err = error.EndOfStream },
        .{ .opts = .{ .output_size = max_executable_bytes + 1 }, .err = error.ReleaseExecutableTooLarge },
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        var zip_buf: [512]u8 = undefined;
        const bytes = try testZip(&zip_buf, path, "program", case.opts);
        const file = try tmp.dir.createFile(testing.io, "fixture.zip", .{ .read = true });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, bytes);
        var input_buf: [chunk_bytes]u8 = undefined;
        var input = file.reader(testing.io, &input_buf);
        var result: [32]u8 = undefined;
        var output: Io.Writer = .fixed(&result);
        if (case.err) |err| {
            try testing.expectError(err, extractZip(testing.allocator, &input, &output, path));
        } else {
            try extractZip(testing.allocator, &input, &output, path);
            try testing.expectEqualStrings("program", output.buffered());
        }
    }
}

const TestReleaseServer = struct {
    asset_url: []const u8,
    sums: []const u8,
    corrupt_sums: []const u8,
    asset: []const u8,

    const oversized_sums: [max_sums_bytes + 1]u8 = @splat(' ');

    fn handle(ctx: *anyopaque, _: Allocator, req: pkg_http.TestRequest) pkg_http.TestResponse {
        const self: *const TestReleaseServer = @ptrCast(@alignCast(ctx));
        if (req.authorization != null or !eql(u8, req.method, "GET")) return .{ .status_line = "400 Bad Request" };
        if (eql(u8, req.target, "/releases?limit=100")) return .{ .body =
        \\{"releases":[{"tag_name":"v1.9.0","is_draft":false,"is_prerelease":false}],"next_cursor":"1.abc"}
        };
        if (eql(u8, req.target, "/releases?limit=100&cursor=1.abc")) return .{ .body =
        \\{"releases":[{"tag_name":"v1.10.0","is_draft":false,"is_prerelease":false}]}
        };
        if (eql(u8, req.target, "/redirect?limit=100")) return .{ .status_line = "302 Found", .location = "http://192.0.2.1/" };
        if (!eql(u8, req.accept_encoding orelse "", "identity")) return .{ .status_line = "400 Bad Request" };
        if (eql(u8, req.target, "/oversized/download/v1.10.0/mahina-v1.10.0-SHA256SUMS")) {
            return .{ .body = &oversized_sums };
        }
        const corrupt = std.mem.startsWith(u8, req.target, "/corrupt/");
        const target = if (corrupt) req.target["/corrupt".len..] else req.target;
        if (eql(u8, target, "/releases/download/v1.10.0/mahina-v1.10.0-SHA256SUMS"))
            return .{ .body = if (corrupt) self.corrupt_sums else self.sums };
        if (eql(u8, target, self.asset_url)) return .{ .body = self.asset };
        return .{ .status_line = "404 Not Found" };
    }
};

test "release HTTP selects across pages and stages only after archive digest matches" {
    const gpa = testing.allocator;
    const io = testing.io;
    var env: Environ = .init(gpa);
    defer env.deinit();
    const platform = platformFor(builtin.cpu.arch, builtin.os.tag) orelse return error.SkipZigTest;
    const windows = builtin.os.tag == .windows;
    const payload = "staged program";
    var asset_name_buf: [128]u8 = undefined;
    const asset_name = try std.fmt.bufPrint(&asset_name_buf, "mahina-v1.10.0-{s}.{s}", .{ platform, if (windows) "zip" else "tar.gz" });
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "mahina-{s}/mahina{s}", .{ platform, if (windows) ".exe" else "" });
    var asset_buf: [4200]u8 = undefined;
    var tar_buf: [4096]u8 = undefined;
    const asset = if (windows) try testZip(&asset_buf, path, payload, .{}) else try testGzip(&asset_buf, try testTar(&tar_buf, path, payload, .none));
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(asset, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    var sums_buf: [256]u8 = undefined;
    const sums = try std.fmt.bufPrint(&sums_buf, "{s}  {s}\n", .{ &hex, asset_name });
    var url_buf: [256]u8 = undefined;
    const asset_url = try std.fmt.bufPrint(&url_buf, "/releases/download/v1.10.0/{s}", .{asset_name});
    var corrupt_sums_buf: [256]u8 = undefined;
    @memcpy(corrupt_sums_buf[0..sums.len], sums);
    corrupt_sums_buf[0] = if (sums[0] == '0') '1' else '0';
    var fixture: TestReleaseServer = .{
        .asset_url = asset_url,
        .sums = sums,
        .corrupt_sums = corrupt_sums_buf[0..sums.len],
        .asset = asset,
    };
    const server = try pkg_http.LoopbackTestServer.start(gpa, io, &fixture, TestReleaseServer.handle);
    defer server.stop();
    const origin = try server.originAlloc(gpa);
    defer gpa.free(origin);
    var base_buf: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "{s}/releases", .{origin});
    var redirect_buf: [128]u8 = undefined;
    const redirect = try std.fmt.bufPrint(&redirect_buf, "{s}/redirect", .{origin});
    try testing.expectError(error.TooManyRedirects, latest(gpa, io, &env, redirect));
    const release = try latest(gpa, io, &env, base);
    try testing.expectEqual(Release{ .major = 1, .minor = 10, .patch = 0 }, release);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var corrupt_base_buf: [128]u8 = undefined;
    const corrupt_base = try std.fmt.bufPrint(&corrupt_base_buf, "{s}/corrupt/releases", .{origin});
    var oversized_base_buf: [128]u8 = undefined;
    const oversized_base = try std.fmt.bufPrint(&oversized_base_buf, "{s}/oversized", .{origin});
    for ([_][]const u8{ base, corrupt_base, oversized_base }, [_]?anyerror{ null, error.ReleaseChecksumMismatch, error.ResponseTooLarge }) |endpoint, expected| {
        const archive = try tmp.dir.createFile(io, "archive", .{ .read = true });
        defer archive.close(io);
        const staged = try tmp.dir.createFile(io, "staged", .{ .read = true });
        defer staged.close(io);
        if (expected) |err| {
            try testing.expectError(err, stage(gpa, io, &env, endpoint, release, archive, staged));
            try testing.expectEqual(0, try staged.length(io));
            if (err == error.ResponseTooLarge) try testing.expectEqual(0, try archive.length(io));
        } else {
            try stage(gpa, io, &env, endpoint, release, archive, staged);
            var buf: [32]u8 = undefined;
            var staged_reader = staged.reader(io, &buf);
            try testing.expectEqualStrings(payload, try staged_reader.interface.take(payload.len));
            try requireEof(&staged_reader.interface);
        }
    }
}
