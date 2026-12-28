//! The `Regex` GC heap object and the VM's off-heap compiled-program LRU cache
//! (doc 96 §1.6).
//!
//! - `Regex` is an immutable GC object (`ObjectType.regex`, `type(re) == "userdata"`).
//!   It holds its interned `pattern: *String` (GC-traced by `gc.blacken`), its
//!   packed `flags: regex.Flags`, its GC pacing charge `charged: usize`, and a
//!   ref-counted pointer to `*regex.CompiledProgram` allocated on `vm.gpa`.
//! - `RegexCache` is an off-heap per-VM LRU cache (64 entries, 256 KiB compiled
//!   program cap) mapping `(pattern_bytes, flags)` to ref-counted
//!   `*regex.CompiledProgram`. Because cache entries are not GC objects, cache
//!   hits/misses/evictions never touch `GcHeader.id`, `next_obj_id`,
//!   `next_display_number`, GC pacing debt, or keyframe bytes.

const std = @import("std");
const object = @import("object.zig");
const string = @import("string.zig");
const regex = @import("regex.zig");

const GcHeader = object.GcHeader;
const String = string.String;

pub const Regex = struct {
    header: GcHeader,
    /// Original pattern source string (interned; traced by `gc.blacken`).
    pattern: *String,
    /// Explicit compilation flags passed to `regex.compile` (inline flags live
    /// inside `pattern` and are preserved on recompile).
    flags: regex.Flags,
    /// GC pacing units (`gc.stringUnits(program.program_bytes)`) charged to
    /// `heap.string_debt` when this object was created or restored, refunded in
    /// `gc.destroyObject`. Identical on cache hit and miss.
    charged: usize = 0,
    /// Ref-counted compiled NFA/DFA program owned on the VM's accounted allocator.
    program: *regex.CompiledProgram,

    /// Allocate a `Regex` heap object, retaining `program`. Raw allocation only —
    /// GC linking and pacing debt are `gc.Heap.newRegex`'s job.
    pub fn create(
        gpa: std.mem.Allocator,
        pattern: *String,
        flags: regex.Flags,
        program: *regex.CompiledProgram,
    ) std.mem.Allocator.Error!*Regex {
        const self = try gpa.create(Regex);
        program.retain();
        self.* = .{
            .header = GcHeader.init(.regex),
            .pattern = pattern,
            .flags = flags,
            .charged = 0,
            .program = program,
        };
        return self;
    }

    pub fn destroy(self: *Regex, gpa: std.mem.Allocator) void {
        self.program.release();
        gpa.destroy(self);
    }

    pub fn fromHeader(h: *GcHeader) *Regex {
        if (std.debug.runtime_safety) std.debug.assert(h.type == .regex);
        return @alignCast(@fieldParentPtr("header", h));
    }

    /// Deterministic display string (`regex(...)` with no pointer address) shared
    /// by `re:__tostring` and `io.zig`.
    pub fn writeDisplay(self: *const Regex, writer: anytype) !void {
        var fbuf: [3]u8 = undefined;
        const fstr = self.flags.toCanonical(&fbuf);
        try writer.writeAll("regex(");
        try writer.writeAll(self.pattern.bytes());
        if (fstr.len > 0) {
            try writer.writeAll(", ");
            try writer.writeAll(fstr);
        }
        try writer.writeAll(")");
    }

    pub fn appendDisplay(self: *const Regex, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
        var fbuf: [3]u8 = undefined;
        const fstr = self.flags.toCanonical(&fbuf);
        try out.appendSlice(gpa, "regex(");
        try out.appendSlice(gpa, self.pattern.bytes());
        if (fstr.len > 0) {
            try out.appendSlice(gpa, ", ");
            try out.appendSlice(gpa, fstr);
        }
        try out.append(gpa, ')');
    }
};

/// Off-heap per-VM LRU cache of compiled regex programs (doc 96 §1.6).
/// Unobservable to GC, heap IDs, GC pacing, and keyframes.
pub const RegexCache = struct {
    pub const max_entries: usize = 64;
    pub const max_program_bytes: usize = 256 * 1024;
    /// Total transient DFA cache cap across cached programs (doc 96 §1.6).
    pub const max_transient_dfa_bytes: usize = 2 * 1024 * 1024;

    const Entry = struct {
        hash: u64,
        flags_byte: u8,
        pattern: []u8,
        program: *regex.CompiledProgram,
    };

    entries: std.ArrayList(Entry) = .empty,
    total_program_bytes: usize = 0,

    pub fn deinit(self: *RegexCache, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| {
            gpa.free(e.pattern);
            e.program.release();
        }
        self.entries.deinit(gpa);
        self.total_program_bytes = 0;
    }

    fn keyHash(pattern: []const u8, flags_byte: u8) u64 {
        var h = std.hash.Wyhash.init(flags_byte);
        h.update(pattern);
        return h.final();
    }

    /// Return a retained `*CompiledProgram` for `(pattern, flags)` (caller MUST
    /// call `prog.release()`). Cache hits promote the entry to MRU; misses compile
    /// and cache if `program_bytes <= max_program_bytes`.
    pub fn getOrCompile(
        self: *RegexCache,
        gpa: std.mem.Allocator,
        pattern: []const u8,
        flags: regex.Flags,
        diag: ?*regex.CompileDiag,
    ) regex.CompileError!*regex.CompiledProgram {
        const fb = flags.toByte();
        const h = keyHash(pattern, fb);

        for (self.entries.items, 0..) |e, idx| {
            if (e.hash == h and e.flags_byte == fb and std.mem.eql(u8, e.pattern, pattern)) {
                // Move to MRU slot (index 0).
                if (idx > 0) {
                    const hit = self.entries.items[idx];
                    std.mem.copyBackwards(Entry, self.entries.items[1 .. idx + 1], self.entries.items[0..idx]);
                    self.entries.items[0] = hit;
                }
                e.program.retain();
                self.enforceTransientDfaBudget();
                return e.program;
            }
        }

        const prog = try regex.compile(gpa, pattern, flags, diag);
        // Only cache programs that fit inside the cache byte budget.
        if (prog.program_bytes <= max_program_bytes) {
            self.insert(gpa, h, fb, pattern, prog) catch {
                // Caching is an unobservable optimization; ignore OOM on cache insert.
            };
        }
        self.enforceTransientDfaBudget();
        return prog;
    }

    /// Reclaim transient DFA tables from least-recently-used cached programs if
    /// aggregate transient DFA memory exceeds `max_transient_dfa_bytes` (2 MiB).
    pub fn enforceTransientDfaBudget(self: *RegexCache) void {
        var total: usize = 0;
        for (self.entries.items) |e| {
            total += e.program.transientDfaBytes();
        }
        if (total <= max_transient_dfa_bytes) return;
        var i: usize = self.entries.items.len;
        while (i > 0 and total > max_transient_dfa_bytes) {
            i -= 1;
            const p = self.entries.items[i].program;
            const before = p.transientDfaBytes();
            if (before > 0) {
                p.clearDfaCache();
                const after = p.transientDfaBytes();
                total -= (before -| after);
            }
        }
    }

    fn insert(
        self: *RegexCache,
        gpa: std.mem.Allocator,
        hash: u64,
        flags_byte: u8,
        pattern: []const u8,
        prog: *regex.CompiledProgram,
    ) std.mem.Allocator.Error!void {
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= max_entries or
                self.total_program_bytes + prog.program_bytes > max_program_bytes))
        {
            const evicted = self.entries.pop().?;
            self.total_program_bytes -= evicted.program.program_bytes;
            gpa.free(evicted.pattern);
            evicted.program.release();
        }
        const key_copy = try gpa.dupe(u8, pattern);
        errdefer gpa.free(key_copy);
        try self.entries.ensureUnusedCapacity(gpa, 1);
        prog.retain();
        self.entries.insertAssumeCapacity(0, .{
            .hash = hash,
            .flags_byte = flags_byte,
            .pattern = key_copy,
            .program = prog,
        });
        self.total_program_bytes += prog.program_bytes;
    }
};
