//! Streaming Mahina package `.tar.gz` archive validator and unpacker
//! (doc 92 §7, gothab `docs/design/mahina-registry.md` "The archive").
//!
//! Pure streaming over `*std.Io.Reader`: zero filesystem or network I/O,
//! wasm32-freestanding clean (Rule Z-2). Peak heap is O(1) in file payload
//! size (the 64 KiB deflate window + path uniqueness tables + `mahina.toml`
//! capped at 256 KiB).
//!
//! Enforced rules (checked while streaming, before trusting anything):
//! - Single-member gzip only: verified CRC32 and ISIZE (Zig's `flate.Decompress`
//!   parses the gzip footer without comparing it, so we compute and verify both
//!   here) plus exact EOF on the packed stream (rejects multi-member gzip
//!   smuggling and trailing garbage).
//! - Hard ceilings:
//!   - packed `.tar.gz` <= 4 MiB (`max_packed_bytes`)
//!   - unpacked file payload sum <= 32 MiB (`max_unpacked_bytes`)
//!   - decompressed tar stream <= 32 MiB + (2000 + 32) * 1024 (`max_tar_stream_bytes`,
//!     bounds zero-block / trailer bombs)
//!   - file count <= 2,000 (`max_files`)
//!   - `mahina.toml` <= 256 KiB (`max_manifest_bytes`)
//! - Plain POSIX.1-1988 ustar headers only (`magic == "ustar\0"`,
//!   `version == "00"`), verified unsigned octal checksum, strict ASCII octal
//!   (no GNU base-256), regular files only (`typeflag` `'0'` or `'\0'`;
//!   rejects directories, symlinks, hardlinks, PAX `x`/`g`, GNU `L`/`K`, etc.),
//!   all-zero `linkname`, valid NUL-terminated UTF-8 `name`/`prefix` with no
//!   non-NUL trailing garbage, all-zero 512-byte padding, and a POSIX two-zero-
//!   block end-of-archive marker followed only by zero bytes to gzip EOF.
//! - Relative paths without leading/trailing `/` or `\` or `//`; every segment
//!   matches `[A-Za-z0-9_-][A-Za-z0-9._-]*`, does not end in `.`, and its stem
//!   before the first `.` is not a Windows reserved device name (`con`, `prn`,
//!   `aux`, `nul`, `com1`..`com9`, `lpt1`..`lpt9`, case-insensitive).
//! - Allowed files only: at root `mahina.toml`, `*.mah`, `README.md`, `README`,
//!   `LICENSE`, `LICENSE.md`, `LICENSE.txt`, `LICENCE`, `COPYING`; in
//!   subdirectories `*.mah` only.
//! - Required files: `mahina.toml` (parsed in `manifest.Mode.installed_package`)
//!   and `init.mah`.
//! - Case-insensitive (ASCII) path uniqueness, file-vs-directory prefix
//!   uniqueness, and (doc 92 §7) refusal of `x.mah` beside `x/init.mah` at
//!   root or in any subdirectory.

const std = @import("std");
const manifest = @import("manifest.zig");

/// Maximum compressed (`.tar.gz`) archive size: 4 MiB.
pub const max_packed_bytes: usize = 4 * 1024 * 1024;
/// Maximum total unpacked file payload size: 32 MiB.
pub const max_unpacked_bytes: u64 = 32 * 1024 * 1024;
/// Maximum number of files in an archive.
pub const max_files: usize = 2_000;
/// Maximum raw decompressed tar stream size (file payloads + headers + padding
/// + end-of-archive blocks). Bounds zero-block / trailer bombs.
pub const max_tar_stream_bytes: u64 = max_unpacked_bytes + (max_files + 32) * 1024;
/// Maximum `mahina.toml` size: 256 KiB.
pub const max_manifest_bytes: usize = 256 * 1024;
/// POSIX tar block size.
pub const tar_block_size: usize = 512;

/// Root-only non-`.mah` documentation/license files permitted in an archive.
pub const allowed_root_docs = [_][]const u8{
    "README.md",
    "README",
    "LICENSE",
    "LICENSE.md",
    "LICENSE.txt",
    "LICENCE",
    "COPYING",
};

/// Windows DOS device names reserved regardless of case or extension.
const windows_reserved_names = [_][]const u8{
    "con",  "prn",  "aux",  "nul",
    "com1", "com2", "com3", "com4",
    "com5", "com6", "com7", "com8",
    "com9", "lpt1", "lpt2", "lpt3",
    "lpt4", "lpt5", "lpt6", "lpt7",
    "lpt8", "lpt9",
};

pub const Error = error{
    ReadFailed,
    SinkFailed,
    ArchiveTooLarge,
    InvalidGzip,
    TrailingData,
    TarStreamTooLarge,
    TruncatedTar,
    NonZeroPadding,
    InvalidHeader,
    UnsupportedEntryType,
    InvalidPath,
    DisallowedFile,
    TooManyFiles,
    UnpackedTooLarge,
    ManifestTooLarge,
    DuplicatePath,
    FileDirConflict,
    ModuleFileDirConflict,
    MissingManifest,
    MissingEntrypoint,
    InvalidManifest,
} || std.mem.Allocator.Error;

/// Streaming file receiver for `unpack`.
///
/// `onFileEnd` is called only after all `size` bytes of the file have been
/// delivered via `onFileChunk`. If `unpack` returns an error mid-file, the
/// sink's own `deinit` must close any open handle and clean up partial files.
pub const Sink = struct {
    ctx: *anyopaque,
    onFileBegin: *const fn (ctx: *anyopaque, path: []const u8, size: u64) SinkError!void,
    onFileChunk: *const fn (ctx: *anyopaque, chunk: []const u8) SinkError!void,
    onFileEnd: *const fn (ctx: *anyopaque) SinkError!void,

    pub const SinkError = error{
        SinkFailed,
        OutOfMemory,
    };
};

pub const Summary = struct {
    files_count: usize,
    unpacked_bytes: u64,
    packed_bytes: usize,
    /// Parsed `mahina.toml` in `.installed_package` mode (guaranteed `.ok`).
    parsed_manifest: manifest.OwnedParsed,

    pub fn deinit(self: *Summary) void {
        self.parsed_manifest.deinit();
    }

    pub fn pkgManifest(self: *const Summary) *const manifest.Manifest {
        return &self.parsed_manifest.result.ok;
    }
};

/// Validate a `.tar.gz` archive from a streaming reader without unpacking.
pub fn validate(gpa: std.mem.Allocator, reader: *std.Io.Reader) Error!Summary {
    return unpack(gpa, reader, null);
}

/// Validate a `.tar.gz` archive from an in-memory byte slice.
pub fn validateSlice(gpa: std.mem.Allocator, bytes: []const u8) Error!Summary {
    var fixed: std.Io.Reader = .fixed(bytes);
    return unpack(gpa, &fixed, null);
}

/// Validate and stream-unpack a `.tar.gz` archive from `reader`.
///
/// If `sink` is non-null, every validated file (including `mahina.toml`) is
/// streamed through `sink` in fixed-size chunks. Callers must NOT expose
/// unpacked output until `unpack` returns a `Summary` (e.g. unpack into a
/// temporary directory and rename on success).
pub fn unpack(gpa: std.mem.Allocator, reader: *std.Io.Reader, sink: ?Sink) Error!Summary {
    // 4 KiB buffer for the packed byte-counter reader (>= 10 bytes required by
    // flate.Decompress for the gzip header).
    var packed_buf: [4096]u8 = undefined;
    var packed_counter = PackedCounter.init(reader, max_packed_bytes, &packed_buf);

    // Heap-allocate the 64 KiB deflate window so callers on small thread or
    // wasm stacks stay safe and peak heap stays flat O(1).
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);

    var decomp: std.compress.flate.Decompress = .init(&packed_counter.interface, .gzip, window);
    var tar: TarStream = .{
        .decomp = &decomp,
        .packed_counter = &packed_counter,
        .crc = .init(),
        .uncompressed_u32 = 0,
        .total_bytes = 0,
    };

    var seen_files: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_files.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen_files.deinit(gpa);
    }

    var seen_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_dirs.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen_dirs.deinit(gpa);
    }

    var manifest_bytes: ?[]u8 = null;
    defer if (manifest_bytes) |mb| gpa.free(mb);

    var files_count: usize = 0;
    var unpacked_bytes: u64 = 0;
    var has_init_mah = false;

    var header_buf: [tar_block_size]u8 = undefined;
    var scratch: [8192]u8 = undefined;
    var path_buf: [256]u8 = undefined;
    var lower_buf: [256]u8 = undefined;
    var probe_buf: [272]u8 = undefined;

    while (true) {
        const got_block = try tar.readExactOrEof(&header_buf);
        if (!got_block) {
            // Reached gzip EOF without the POSIX two-zero-block end marker.
            return error.TruncatedTar;
        }

        if (isAllZero(&header_buf)) {
            // Require the second 512-byte zero block and verify every remaining
            // decompressed byte up to gzip EOF is zero.
            try tar.readExact(&header_buf);
            if (!isAllZero(&header_buf)) return error.NonZeroPadding;

            while (true) {
                const n = try tar.readSome(&scratch);
                if (n == 0) break;
                if (!isAllZero(scratch[0..n])) return error.NonZeroPadding;
            }
            break;
        }

        const entry = try parseUstarHeader(&header_buf, &path_buf);
        try validateArchivePath(entry.path);

        files_count += 1;
        if (files_count > max_files) return error.TooManyFiles;

        // ASCII-lowercase path into stack buffer for uniqueness/conflict checks.
        const lower = asciiLowerSlice(entry.path, &lower_buf);

        if (seen_dirs.contains(lower)) return error.FileDirConflict;
        if (seen_files.contains(lower)) return error.DuplicatePath;

        // Check every proper directory prefix against seen_files, and record
        // new directory prefixes after checking.
        var slash_i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, lower, slash_i, '/')) |pos| {
            const dir = lower[0..pos];
            if (seen_files.contains(dir)) return error.FileDirConflict;
            if (!seen_dirs.contains(dir)) {
                const dir_copy = try gpa.dupe(u8, dir);
                errdefer gpa.free(dir_copy);
                try seen_dirs.put(gpa, dir_copy, {});
            }
            slash_i = pos + 1;
        }

        // Refuse `x.mah` beside `x/init.mah` (doc 92 §7), at root or in any
        // subdirectory, case-insensitively.
        if (std.mem.endsWith(u8, lower, "/init.mah")) {
            const dir_prefix = lower[0 .. lower.len - "/init.mah".len];
            @memcpy(probe_buf[0..dir_prefix.len], dir_prefix);
            @memcpy(probe_buf[dir_prefix.len .. dir_prefix.len + 4], ".mah");
            if (seen_files.contains(probe_buf[0 .. dir_prefix.len + 4])) {
                return error.ModuleFileDirConflict;
            }
        }
        if (std.mem.endsWith(u8, lower, ".mah")) {
            const stem = lower[0 .. lower.len - ".mah".len];
            @memcpy(probe_buf[0..stem.len], stem);
            @memcpy(probe_buf[stem.len .. stem.len + 9], "/init.mah");
            if (seen_files.contains(probe_buf[0 .. stem.len + 9])) {
                return error.ModuleFileDirConflict;
            }
        }

        {
            const lower_copy = try gpa.dupe(u8, lower);
            errdefer gpa.free(lower_copy);
            try seen_files.put(gpa, lower_copy, {});
        }

        unpacked_bytes = std.math.add(u64, unpacked_bytes, entry.size) catch return error.UnpackedTooLarge;
        if (unpacked_bytes > max_unpacked_bytes) return error.UnpackedTooLarge;

        const is_manifest = std.mem.eql(u8, entry.path, "mahina.toml");
        if (is_manifest) {
            if (entry.size > max_manifest_bytes) return error.ManifestTooLarge;
            const mb = try gpa.alloc(u8, @intCast(entry.size));
            errdefer gpa.free(mb);
            if (sink) |s| try s.onFileBegin(s.ctx, entry.path, entry.size);
            try tar.readExact(mb);
            if (sink) |s| {
                if (mb.len > 0) try s.onFileChunk(s.ctx, mb);
                try s.onFileEnd(s.ctx);
            }
            manifest_bytes = mb;
        } else {
            if (std.mem.eql(u8, entry.path, "init.mah")) {
                has_init_mah = true;
            }
            if (sink) |s| try s.onFileBegin(s.ctx, entry.path, entry.size);
            var remaining = entry.size;
            while (remaining > 0) {
                const want: usize = @intCast(@min(remaining, scratch.len));
                const n = try tar.readSome(scratch[0..want]);
                if (n == 0) return error.TruncatedTar;
                if (sink) |s| try s.onFileChunk(s.ctx, scratch[0..n]);
                remaining -= n;
            }
            if (sink) |s| try s.onFileEnd(s.ctx);
        }

        const pad: usize = @intCast((tar_block_size - (entry.size % tar_block_size)) % tar_block_size);
        if (pad > 0) {
            const pad_buf = scratch[0..pad];
            try tar.readExact(pad_buf);
            if (!isAllZero(pad_buf)) return error.NonZeroPadding;
        }
    }

    // `tar` reached clean gzip `.end`: verify CRC32 and ISIZE from the gzip
    // footer against what we actually decompressed (flate.Decompress does not
    // check them itself).
    if (decomp.state != .end) return error.InvalidGzip;
    const footer = decomp.container_metadata.gzip;
    if (tar.crc.final() != footer.crc or tar.uncompressed_u32 != footer.count) {
        return error.InvalidGzip;
    }

    // Verify exact EOF on the underlying compressed stream: reject any second
    // gzip member (even empty/all-zero) and any trailing non-gzip bytes, while
    // still reporting ArchiveTooLarge if the packed stream exceeded 4 MiB.
    if (packed_counter.exceeded) return error.ArchiveTooLarge;
    if (packed_counter.interface.bufferedLen() > 0) return error.TrailingData;
    _ = packed_counter.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => {
            // Exact EOF reached!
            const mb = manifest_bytes orelse return error.MissingManifest;
            if (!has_init_mah) return error.MissingEntrypoint;

            var parsed = try manifest.parseOwned(gpa, mb, .installed_package);
            errdefer parsed.deinit();
            if (parsed.result == .failed) {
                return error.InvalidManifest;
            }

            return .{
                .files_count = files_count,
                .unpacked_bytes = unpacked_bytes,
                .packed_bytes = packed_counter.bytes_read,
                .parsed_manifest = parsed,
            };
        },
        error.ReadFailed => {
            if (packed_counter.exceeded) return error.ArchiveTooLarge;
            return error.ReadFailed;
        },
    };
    return error.TrailingData;
}

// ---------------------------------------------------------------------------
// Packed byte-counting reader
// ---------------------------------------------------------------------------

const PackedCounter = struct {
    raw: *std.Io.Reader,
    max_bytes: usize,
    bytes_read: usize = 0,
    exceeded: bool = false,
    io_failed: bool = false,
    interface: std.Io.Reader,

    fn init(raw: *std.Io.Reader, max_bytes: usize, buffer: []u8) PackedCounter {
        return .{
            .raw = raw,
            .max_bytes = max_bytes,
            .interface = .{
                .vtable = &.{
                    .stream = stream,
                    .discard = discard,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const pc: *PackedCounter = @fieldParentPtr("interface", r);
        if (pc.exceeded or pc.io_failed) return error.ReadFailed;
        const avail = pc.max_bytes - pc.bytes_read;
        const cap: std.Io.Limit = .limited(avail + 1);
        const n = pc.raw.stream(w, limit.min(cap)) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.WriteFailed => return error.WriteFailed,
            error.ReadFailed => {
                pc.io_failed = true;
                return error.ReadFailed;
            },
        };
        pc.bytes_read += n;
        if (pc.bytes_read > pc.max_bytes) {
            pc.exceeded = true;
            return error.ReadFailed;
        }
        return n;
    }

    fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        const pc: *PackedCounter = @fieldParentPtr("interface", r);
        if (pc.exceeded or pc.io_failed) return error.ReadFailed;
        const avail = pc.max_bytes - pc.bytes_read;
        const cap: std.Io.Limit = .limited(avail + 1);
        const n = pc.raw.discard(limit.min(cap)) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => {
                pc.io_failed = true;
                return error.ReadFailed;
            },
        };
        pc.bytes_read += n;
        if (pc.bytes_read > pc.max_bytes) {
            pc.exceeded = true;
            return error.ReadFailed;
        }
        return n;
    }
};

// ---------------------------------------------------------------------------
// Decompressed tar stream reader (tracks CRC32, ISIZE, and tar stream cap)
// ---------------------------------------------------------------------------

const TarStream = struct {
    decomp: *std.compress.flate.Decompress,
    packed_counter: *PackedCounter,
    crc: std.hash.Crc32,
    uncompressed_u32: u32,
    total_bytes: u64,

    fn readSome(self: *TarStream, dst: []u8) Error!usize {
        if (dst.len == 0) return 0;
        const n = self.decomp.reader.readSliceShort(dst) catch |err| switch (err) {
            error.ReadFailed => return self.mapDecompFailure(),
        };
        if (n == 0) return 0;
        self.total_bytes += n;
        if (self.total_bytes > max_tar_stream_bytes) return error.TarStreamTooLarge;
        self.crc.update(dst[0..n]);
        self.uncompressed_u32 +%= @truncate(n);
        return n;
    }

    /// Reads exactly `dst.len` bytes. Returns `false` ONLY on clean EOF at
    /// byte 0; partial read before EOF returns `error.TruncatedTar`.
    fn readExactOrEof(self: *TarStream, dst: []u8) Error!bool {
        var filled: usize = 0;
        while (filled < dst.len) {
            const n = try self.readSome(dst[filled..]);
            if (n == 0) {
                return if (filled == 0) false else error.TruncatedTar;
            }
            filled += n;
        }
        return true;
    }

    fn readExact(self: *TarStream, dst: []u8) Error!void {
        if (!try self.readExactOrEof(dst)) return error.TruncatedTar;
    }

    fn mapDecompFailure(self: *const TarStream) Error {
        if (self.packed_counter.exceeded) return error.ArchiveTooLarge;
        if (self.packed_counter.io_failed) return error.ReadFailed;
        return error.InvalidGzip;
    }
};

// ---------------------------------------------------------------------------
// POSIX.1-1988 ustar header & path validation
// ---------------------------------------------------------------------------

const UstarEntry = struct {
    path: []const u8,
    size: u64,
};

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn parseUstarOctal(field: []const u8) Error!u64 {
    var i: usize = 0;
    while (i < field.len and field[i] == ' ') : (i += 1) {}
    const digits_start = i;
    while (i < field.len and field[i] >= '0' and field[i] <= '7') : (i += 1) {}
    const digits = field[digits_start..i];
    if (digits.len == 0) return error.InvalidHeader;
    for (field[i..]) |b| {
        if (b != 0 and b != ' ') return error.InvalidHeader;
    }
    var value: u64 = 0;
    for (digits) |d| {
        value = std.math.mul(u64, value, 8) catch return error.InvalidHeader;
        value = std.math.add(u64, value, d - '0') catch return error.InvalidHeader;
    }
    return value;
}

fn parseUstarStr(field: []const u8) Error![]const u8 {
    const slice = if (std.mem.indexOfScalar(u8, field, 0)) |pos| blk: {
        for (field[pos..]) |b| {
            if (b != 0) return error.InvalidHeader;
        }
        break :blk field[0..pos];
    } else field;
    if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidHeader;
    return slice;
}

fn parseUstarHeader(block: *const [tar_block_size]u8, path_buf: *[256]u8) Error!UstarEntry {
    // Strict POSIX.1-1988 ustar magic & version — rejects GNU ("ustar ") and v7.
    if (!std.mem.eql(u8, block[257..263], "ustar\x00") or !std.mem.eql(u8, block[263..265], "00")) {
        return error.InvalidHeader;
    }

    // Verify unsigned header checksum with chksum field [148..156] treated as spaces.
    const declared_sum = try parseUstarOctal(block[148..156]);
    var computed_sum: u64 = 0;
    for (block, 0..) |b, idx| {
        computed_sum += if (idx >= 148 and idx < 156) @as(u64, ' ') else @as(u64, b);
    }
    if (declared_sum != computed_sum) return error.InvalidHeader;

    // Regular files only: POSIX ustar typeflag '0' or '\0'.
    const typeflag = block[156];
    if (typeflag != '0' and typeflag != 0) return error.UnsupportedEntryType;

    // Regular files must not carry a linkname.
    if (!isAllZero(block[157..257])) return error.InvalidHeader;

    const size = try parseUstarOctal(block[124..136]);
    const name = try parseUstarStr(block[0..100]);
    const prefix = try parseUstarStr(block[345..500]);

    if (name.len == 0) return error.InvalidHeader;

    const path: []const u8 = if (prefix.len == 0) blk: {
        @memcpy(path_buf[0..name.len], name);
        break :blk path_buf[0..name.len];
    } else blk: {
        if (prefix[0] == '/' or prefix[prefix.len - 1] == '/' or
            name[0] == '/' or name[name.len - 1] == '/')
        {
            return error.InvalidPath;
        }
        @memcpy(path_buf[0..prefix.len], prefix);
        path_buf[prefix.len] = '/';
        @memcpy(path_buf[prefix.len + 1 .. prefix.len + 1 + name.len], name);
        break :blk path_buf[0 .. prefix.len + 1 + name.len];
    };

    return .{ .path = path, .size = size };
}

/// Validate a single archive path against every path and allowlist rule.
pub fn validateArchivePath(path: []const u8) Error!void {
    if (path.len == 0) return error.InvalidPath;
    if (path[0] == '/' or path[path.len - 1] == '/') return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return error.InvalidPath;

    var seg_count: usize = 0;
    var last_seg: []const u8 = "";
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return error.InvalidPath;
        const first = seg[0];
        if (!(std.ascii.isAlphanumeric(first) or first == '_' or first == '-')) {
            return error.InvalidPath;
        }
        for (seg) |b| {
            if (!(std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == '-')) {
                return error.InvalidPath;
            }
        }
        if (seg[seg.len - 1] == '.') return error.InvalidPath;

        // Windows reserves DOS device names regardless of case or extension
        // (matching the stem before the first dot).
        const dot_idx = std.mem.indexOfScalar(u8, seg, '.') orelse seg.len;
        const stem = seg[0..dot_idx];
        if (isWindowsReserved(stem)) return error.InvalidPath;

        seg_count += 1;
        last_seg = seg;
    }

    const allowed = if (seg_count == 1)
        std.mem.eql(u8, last_seg, "mahina.toml") or
            std.mem.endsWith(u8, last_seg, ".mah") or
            isAllowedRootDoc(last_seg)
    else
        std.mem.endsWith(u8, last_seg, ".mah");

    if (!allowed) return error.DisallowedFile;
}

pub fn isAllowedRootDoc(name: []const u8) bool {
    for (allowed_root_docs) |doc| {
        if (std.mem.eql(u8, name, doc)) return true;
    }
    return false;
}

fn isWindowsReserved(stem: []const u8) bool {
    if (stem.len < 3 or stem.len > 4) return false;
    var low: [4]u8 = undefined;
    for (stem, 0..) |b, i| low[i] = std.ascii.toLower(b);
    const s = low[0..stem.len];
    for (windows_reserved_names) |res| {
        if (std.mem.eql(u8, s, res)) return true;
    }
    return false;
}

fn asciiLowerSlice(src: []const u8, buf: []u8) []const u8 {
    for (src, 0..) |b, i| buf[i] = std.ascii.toLower(b);
    return buf[0..src.len];
}

// ---------------------------------------------------------------------------
// Deterministic POSIX.1-1988 ustar `.tar.gz` builder (tests & local registry)
// ---------------------------------------------------------------------------

pub const BuildEntry = struct {
    path: []const u8,
    content: []const u8,
};

/// Build a canonical POSIX.1-1988 ustar `.tar.gz` archive containing `entries`
/// using fast compression (convenient for tests). Caller owns the returned slice.
pub fn buildTarGz(gpa: std.mem.Allocator, entries: []const BuildEntry) (std.mem.Allocator.Error || error{ InvalidPath, WriteFailed })![]u8 {
    return buildTarGzWithOptions(gpa, entries, .fastest);
}

/// Build a canonical POSIX.1-1988 ustar `.tar.gz` archive containing `entries`
/// with explicit deflate options (e.g. `.default` for `mahina publish`).
/// Uses fixed ustar metadata (mode 0644, uid/gid 0, mtime 0, no uname/gname)
/// and a deterministic single-member gzip header (mtime 0, os=Unix).
/// Caller owns the returned slice.
pub fn buildTarGzWithOptions(
    gpa: std.mem.Allocator,
    entries: []const BuildEntry,
    compress_opts: std.compress.flate.Compress.Options,
) (std.mem.Allocator.Error || error{ InvalidPath, WriteFailed })![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
    errdefer out.deinit();

    const comp = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(comp);
    const comp_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(comp_buf);

    comp.* = std.compress.flate.Compress.init(&out.writer, comp_buf, .gzip, compress_opts) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
    };

    const zero_block: [tar_block_size]u8 = @splat(0);
    for (entries) |entry| {
        const hdr = try makeUstarHeader(entry.path, entry.content.len, '0');
        comp.writer.writeAll(&hdr) catch return error.WriteFailed;
        comp.writer.writeAll(entry.content) catch return error.WriteFailed;
        const pad = (tar_block_size - (entry.content.len % tar_block_size)) % tar_block_size;
        if (pad > 0) {
            comp.writer.writeAll(zero_block[0..pad]) catch return error.WriteFailed;
        }
    }
    // Two 512-byte zero blocks terminate the POSIX tar stream.
    comp.writer.writeAll(&zero_block) catch return error.WriteFailed;
    comp.writer.writeAll(&zero_block) catch return error.WriteFailed;
    comp.finish() catch return error.WriteFailed;

    return out.toOwnedSlice();
}

/// Build a single 512-byte POSIX.1-1988 ustar header block.
/// Splits paths > 100 bytes across `prefix` (<= 155) and `name` (<= 100).
pub fn makeUstarHeader(path: []const u8, size: u64, typeflag: u8) error{InvalidPath}![tar_block_size]u8 {
    var hdr: [tar_block_size]u8 = @splat(0);

    var prefix: []const u8 = "";
    var name: []const u8 = path;
    if (path.len > 100) {
        // Find a '/' split point with prefix <= 155 and name <= 100.
        var split_at: ?usize = null;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, i, '/')) |pos| {
            if (pos > 0 and pos <= 155 and path.len - pos - 1 > 0 and path.len - pos - 1 <= 100) {
                split_at = pos;
                break;
            }
            i = pos + 1;
        }
        const pos = split_at orelse return error.InvalidPath;
        prefix = path[0..pos];
        name = path[pos + 1 ..];
    }

    @memcpy(hdr[0..name.len], name);
    @memcpy(hdr[100..108], "0000644\x00");
    @memcpy(hdr[108..116], "0000000\x00");
    @memcpy(hdr[116..124], "0000000\x00");
    writeOctal(hdr[124..135], size);
    hdr[135] = 0;
    @memcpy(hdr[136..148], "00000000000\x00");
    @memset(hdr[148..156], ' ');
    hdr[156] = typeflag;
    @memcpy(hdr[257..263], "ustar\x00");
    @memcpy(hdr[263..265], "00");
    @memcpy(hdr[345 .. 345 + prefix.len], prefix);

    var sum: u64 = 0;
    for (hdr) |b| sum += b;
    writeOctal(hdr[148..154], sum);
    hdr[154] = 0;
    hdr[155] = ' ';
    return hdr;
}

fn writeOctal(dst: []u8, value: u64) void {
    var v = value;
    var i: usize = dst.len;
    while (i > 0) {
        i -= 1;
        dst[i] = '0' + @as(u8, @intCast(v & 7));
        v >>= 3;
    }
}
