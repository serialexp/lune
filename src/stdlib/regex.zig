//! Standard library `regex` module and `@regex` methods (doc 96 §1.6).
//!
//! Pure, deterministic linear-time-per-search regular expressions backed by
//! `src/regex.zig` (Phase 1 PikeVM; Phase 3 adds UTF-8 lazy DFA + reverse DFA
//! transparently).
//!
//! - Uses `vm.regex_cache` (off-heap LRU) for one-shot calls and program sharing.
//! - Charges deterministic GC pacing debt (`gc.Heap.newRegex`) identically on
//!   cache hit and miss.
//! - Calls `interp.noteUnicodeVersion(vm)` unconditionally whenever `i` / `(?i)`
//!   is active (compile or match); emits zero effects otherwise.
//! - Polls `vm.pollInterrupt()` periodically inside matching loops via `PollHook`.
//! - Supports `re:replace(s, fn)` via `native_act.Kind.regex_replace` (coroutine
//!   yield, keyframe capture/restore, debugger stepping, and `callValue` safe).
//! - Stores `re:matches(s, init)` state in a plain serializable table.

const std = @import("std");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const io = @import("../io.zig");
const native_act = @import("../native_act.zig");
const regwindow = @import("../regwindow.zig");
const string = @import("../string.zig");
const table = @import("../table.zig");
const value = @import("../value.zig");
const regex = @import("../regex.zig");
const regex_obj = @import("../regex_obj.zig");
const ByteBuf = @import("../bytebuf.zig").ByteBuf;

const Vm = interp.Vm;
const Value = value.Value;
const String = string.String;
const Table = table.Table;
const Regex = regex_obj.Regex;
const RegWindow = regwindow.RegWindow;

pub const methods_module = "@regex";

const ResultBuf = [regex.Limits.max_captures]Value;

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

fn copyOut(src: []const Value, out: []Value) usize {
    const w = @min(src.len, out.len);
    for (0..w) |i| out[i] = src[i];
    return w;
}

/// Bridge `Vm.pollInterrupt()` to the host-free `regex.PollHook`.
fn vmPollCheck(ctx: *anyopaque) regex.PollError!void {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    vm.pollInterrupt() catch |err| switch (err) {
        interp.Error.Interrupted => return error.Interrupted,
        interp.Error.DebugTerminated => return error.DebugTerminated,
        else => return error.Interrupted,
    };
}

inline fn searchOpts(vm: *Vm) regex.SearchOptions {
    return .{
        .poll = .{ .ctx = vm, .check = &vmPollCheck },
    };
}

fn mapSearchError(err: regex.SearchError) interp.Error {
    return switch (err) {
        error.OutOfMemory => interp.Error.OutOfMemory,
        error.Interrupted => interp.Error.Interrupted,
        error.DebugTerminated => interp.Error.DebugTerminated,
    };
}

fn raiseFmt(vm: *Vm, comptime fmt: []const u8, args: anytype) interp.Error {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch "regex error";
    return vm.raiseLocatedError(msg, 1);
}

fn raiseCompileError(vm: *Vm, diag: *const regex.CompileDiag, err: regex.CompileError) interp.Error {
    if (err == error.OutOfMemory) return interp.Error.OutOfMemory;
    const msg = if (diag.message().len > 0) diag.message() else @errorName(err);
    return raiseFmt(vm, "regex: {s}", .{msg});
}

fn strObjArg(vm: *Vm, args: []const Value, idx: usize) interp.Error!*String {
    if (idx >= args.len) return vm.badArg(idx + 1, "string", null);
    const v = args[idx];
    if (v.isHeap() and v.heapType() == .string) return String.fromHeader(v.asHeap());
    return vm.badArg(idx + 1, "string", v);
}

fn regexObjArg(vm: *Vm, args: []const Value, idx: usize) interp.Error!*Regex {
    if (idx >= args.len) return vm.badArg(idx + 1, "regex", null);
    const v = args[idx];
    if (v.isHeap() and v.heapType() == .regex) return Regex.fromHeader(v.asHeap());
    return vm.badArg(idx + 1, "regex", v);
}

/// Resolve argument `idx` as either a compiled `Regex` or a pattern `String`
/// (compiled via `vm.regex_cache`, returning a retained `*CompiledProgram`).
/// Caller MUST call `prog.release()`.
fn resolveProgram(vm: *Vm, args: []const Value, idx: usize, comptime require_regex_obj: bool) interp.Error!*regex.CompiledProgram {
    if (require_regex_obj) {
        const re = try regexObjArg(vm, args, idx);
        if (re.program.uses_case_folding) try interp.noteUnicodeVersion(vm);
        re.program.retain();
        return re.program;
    }
    if (idx >= args.len) return vm.badArg(idx + 1, "regex or string", null);
    const v = args[idx];
    if (v.isHeap() and v.heapType() == .regex) {
        const re = Regex.fromHeader(v.asHeap());
        if (re.program.uses_case_folding) try interp.noteUnicodeVersion(vm);
        re.program.retain();
        return re.program;
    }
    if (v.isHeap() and v.heapType() == .string) {
        const pat = String.fromHeader(v.asHeap());
        var diag = regex.CompileDiag{};
        const prog = vm.regex_cache.getOrCompile(vm.gpa, pat.bytes(), .{}, &diag) catch |e| {
            return raiseCompileError(vm, &diag, e);
        };
        errdefer prog.release();
        if (prog.uses_case_folding) try interp.noteUnicodeVersion(vm);
        return prog;
    }
    return vm.badArg(idx + 1, "regex or string", v);
}

// ---------------------------------------------------------------------------
// UTF-8 code-point ↔ byte index helpers (doc 06 / doc 96 §1.5)
// ---------------------------------------------------------------------------

const InitPos = struct {
    byte: usize,
    /// 1-based code-point index corresponding to `byte`.
    cp: i64,
    out_of_range: bool = false,
};

/// Convert an optional Lua 1-based code-point `init` argument to `(byte, cp)`.
fn resolveInitPos(vm: *Vm, sobj: *const String, args: []const Value, idx: usize) interp.Error!InitPos {
    const cp_len: i64 = @intCast(sobj.cpLen());
    var init_cp: i64 = 1;
    if (idx < args.len and !args[idx].isNil()) {
        init_cp = try vm.optIntArg(args, idx, 1);
    }
    if (init_cp < 0) init_cp = cp_len + 1 + init_cp;
    if (init_cp < 1) init_cp = 1;
    if (init_cp > cp_len + 1) {
        return .{ .byte = sobj.len, .cp = init_cp, .out_of_range = true };
    }
    if (sobj.isAscii()) {
        return .{ .byte = @intCast(init_cp - 1), .cp = init_cp };
    }
    // Convert 1-based code-point index to byte offset in one linear scan.
    const bytes = sobj.bytes();
    const target_cp: usize = @intCast(init_cp - 1);
    var b: usize = 0;
    var c: usize = 0;
    while (c < target_cp and b < bytes.len) : (c += 1) {
        b += regex.pikevm.utf8StepLen(bytes, b);
    }
    return .{ .byte = b, .cp = init_cp };
}

/// Monotonic byte→1-based-code-point converter for O(N) total conversion across
/// a match or global iteration.
const CpCursor = struct {
    bytes: []const u8,
    is_ascii: bool,
    byte_pos: usize,
    cp_pos: i64, // 1-based

    fn init(sobj: *const String, byte_pos: usize, cp_pos: i64) CpCursor {
        return .{
            .bytes = sobj.bytes(),
            .is_ascii = sobj.isAscii(),
            .byte_pos = byte_pos,
            .cp_pos = cp_pos,
        };
    }

inline fn countUtf8Codepoints(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |b| {
        if ((b & 0xC0) != 0x80) n += 1;
    }
    return n;
}

    /// Return the 1-based code-point index for `target_byte`.
    /// When `target_byte >= self.byte_pos`, advances the cursor monotonically.
    fn cpAt(self: *CpCursor, target_byte: usize) i64 {
        if (self.is_ascii) {
            self.byte_pos = target_byte;
            self.cp_pos = @as(i64, @intCast(target_byte)) + 1;
            return self.cp_pos;
        }
        if (target_byte >= self.byte_pos) {
            const delta = countUtf8Codepoints(self.bytes[self.byte_pos..target_byte]);
            self.byte_pos = target_byte;
            self.cp_pos += @intCast(delta);
            return self.cp_pos;
        }
        // Backward query (e.g., nested capture inside full match): count
        // relative to cursor without disturbing monotonic cursor.
        const delta = countUtf8Codepoints(self.bytes[target_byte..self.byte_pos]);
        return self.cp_pos - @as(i64, @intCast(delta));
    }
};

/// Build a lean `Match` table (doc 96 §1.6) from `slots[0 .. 2*(C+1)]`.
/// `cur` starts at or before `slots[0]` and advances monotonically to `slots[1]`.
fn buildMatchTable(
    vm: *Vm,
    prog: *const regex.CompiledProgram,
    sobj: *const String,
    slots: []const usize,
    cur: *CpCursor,
) interp.Error!Value {
    const s = sobj.bytes();
    const m_start = slots[0];
    const m_end = slots[1];
    const start_cp = cur.cpAt(m_start);
    const end_cp_excl = cur.cpAt(m_end);
    const finish_cp = end_cp_excl - 1; // empty match at p -> finish = p - 1

    const mtbl_keys: u32 = if (prog.group_count == 0) 4 else if (prog.named_group_count == 0) 7 else 8;
    const mtbl = try vm.heap.newTableSized(mtbl_keys);
    try mtbl.set(vm.gpa, try vm.heap.internValue("start"), Value.int(start_cp));
    try mtbl.set(vm.gpa, try vm.heap.internValue("finish"), Value.int(finish_cp));
    try mtbl.set(vm.gpa, try vm.heap.internValue("text"), try vm.heap.internValue(s[m_start..m_end]));
    try mtbl.set(vm.gpa, try vm.heap.internValue("group_count"), Value.int(prog.group_count));

    if (prog.group_count > 0) {
        const groups_tbl = try vm.heap.newTable();
        const starts_tbl = try vm.heap.newTable();
        const finishes_tbl = try vm.heap.newTable();
        const named_tbl: ?*Table = if (prog.named_group_count > 0)
            try vm.heap.newTableSized(prog.named_group_count)
        else
            null;

        // Track a local cursor inside `[m_start, m_end]` so nested captures avoid
        // rescanning from byte 0.
        var cap_cur = CpCursor{
            .bytes = s,
            .is_ascii = sobj.isAscii(),
            .byte_pos = m_start,
            .cp_pos = start_cp,
        };

        var g: usize = 1;
        while (g <= prog.group_count) : (g += 1) {
            const gs = slots[g * 2];
            const ge = slots[g * 2 + 1];
            if (gs == regex.unset_slot or ge == regex.unset_slot) continue;
            const g_start_cp = cap_cur.cpAt(gs);
            const g_end_cp = cap_cur.cpAt(ge);
            const cap_val = try vm.heap.internValue(s[gs..ge]);
            const key = Value.int(@intCast(g));
            try groups_tbl.set(vm.gpa, key, cap_val);
            try starts_tbl.set(vm.gpa, key, Value.int(g_start_cp));
            try finishes_tbl.set(vm.gpa, key, Value.int(g_end_cp - 1));
            if (named_tbl) |nt| {
                if (prog.group_names[g - 1]) |name| {
                    try nt.set(vm.gpa, try vm.heap.internValue(name), cap_val);
                }
            }
        }

        try mtbl.set(vm.gpa, try vm.heap.internValue("groups"), Value.heap(&groups_tbl.header));
        try mtbl.set(vm.gpa, try vm.heap.internValue("starts"), Value.heap(&starts_tbl.header));
        try mtbl.set(vm.gpa, try vm.heap.internValue("finishes"), Value.heap(&finishes_tbl.header));
        if (named_tbl) |nt| {
            try mtbl.set(vm.gpa, try vm.heap.internValue("named"), Value.heap(&nt.header));
        }
    }

    return Value.heap(&mtbl.header);
}

// ---------------------------------------------------------------------------
// Core operations: compile / escape / is_regex / inspection
// ---------------------------------------------------------------------------

fn rCompile(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const pat = try strObjArg(vm, args, 0);
    var flags = regex.Flags{};
    if (args.len >= 2 and !args[1].isNil()) {
        const fstr = interp.strBytes(args[1]) orelse return vm.badArg(2, "string", args[1]);
        flags = regex.Flags.parse(fstr) catch {
            return raiseFmt(vm, "regex: invalid flags '{s}' (allowed: i, m, s)", .{fstr});
        };
    }
    var diag = regex.CompileDiag{};
    const prog = vm.regex_cache.getOrCompile(vm.gpa, pat.bytes(), flags, &diag) catch |e| {
        return raiseCompileError(vm, &diag, e);
    };
    defer prog.release();
    if (prog.uses_case_folding) try interp.noteUnicodeVersion(vm);
    const re = try vm.heap.newRegex(pat, flags, prog);
    return Value.heap(&re.header);
}

fn rEscape(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const s = try strObjArg(vm, args, 0);
    const escaped = try regex.escape(vm.gpa, s.bytes());
    defer vm.gpa.free(escaped);
    return try vm.heap.internValue(escaped);
}

fn rIsRegex(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = ctx;
    if (args.len == 0) return Value.boolean(false);
    return Value.boolean(args[0].isHeap() and args[0].heapType() == .regex);
}

fn mPattern(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const re = try regexObjArg(vm, args, 0);
    return Value.heap(&re.pattern.header);
}

fn mFlags(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const re = try regexObjArg(vm, args, 0);
    var fbuf: [3]u8 = undefined;
    return try vm.heap.internValue(re.flags.toCanonical(&fbuf));
}

fn mGroupCount(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const re = try regexObjArg(vm, args, 0);
    return Value.int(re.program.group_count);
}

fn mGroupNames(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const re = try regexObjArg(vm, args, 0);
    const tbl = try vm.heap.newTable();
    var out_idx: i64 = 1;
    for (re.program.group_names) |maybe_n| {
        if (maybe_n) |n| {
            try tbl.set(vm.gpa, Value.int(out_idx), try vm.heap.internValue(n));
            out_idx += 1;
        }
    }
    return Value.heap(&tbl.header);
}

fn mToString(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const re = try regexObjArg(vm, args, 0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    try re.appendDisplay(vm.gpa, &out);
    return try vm.heap.internValue(out.items);
}

// ---------------------------------------------------------------------------
// is_match / find / match
// ---------------------------------------------------------------------------

fn isMatchImpl(vm: *Vm, args: []const Value, comptime require_re: bool) interp.Error!Value {
    const prog = try resolveProgram(vm, args, 0, require_re);
    defer prog.release();
    const sobj = try strObjArg(vm, args, 1);
    const init_pos = try resolveInitPos(vm, sobj, args, 2);
    if (init_pos.out_of_range) return Value.boolean(false);
    const hit = regex.isMatch(vm.gpa, prog, sobj.bytes(), init_pos.byte, searchOpts(vm)) catch |e| return mapSearchError(e);
    return Value.boolean(hit);
}

fn rIsMatch(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return isMatchImpl(vmOf(ctx), args, false);
}
fn mIsMatch(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return isMatchImpl(vmOf(ctx), args, true);
}

fn findImpl(vm: *Vm, args: []const Value, comptime require_re: bool) interp.Error!Value {
    const prog = try resolveProgram(vm, args, 0, require_re);
    defer prog.release();
    const sobj = try strObjArg(vm, args, 1);
    const init_pos = try resolveInitPos(vm, sobj, args, 2);
    if (init_pos.out_of_range) return Value.nil();

    const num_slots = 2 * (@as(usize, prog.group_count) + 1);
    var slots_buf: [2 * (regex.Limits.max_captures + 1)]usize = undefined;
    const slots = slots_buf[0..num_slots];

    const hit = regex.findSlots(vm.gpa, prog, sobj.bytes(), init_pos.byte, slots, searchOpts(vm)) catch |e| return mapSearchError(e);
    if (!hit) return Value.nil();

    var cur = CpCursor.init(sobj, init_pos.byte, init_pos.cp);
    return try buildMatchTable(vm, prog, sobj, slots, &cur);
}

fn rFind(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return findImpl(vmOf(ctx), args, false);
}
fn mFind(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return findImpl(vmOf(ctx), args, true);
}

fn matchCore(vm: *Vm, args: []const Value, comptime require_re: bool, buf: *ResultBuf) interp.Error!usize {
    const prog = try resolveProgram(vm, args, 0, require_re);
    defer prog.release();
    const sobj = try strObjArg(vm, args, 1);
    const init_pos = try resolveInitPos(vm, sobj, args, 2);
    if (init_pos.out_of_range) {
        buf[0] = Value.nil();
        return 1;
    }

    const num_slots = 2 * (@as(usize, prog.group_count) + 1);
    var slots_buf: [2 * (regex.Limits.max_captures + 1)]usize = undefined;
    const slots = slots_buf[0..num_slots];

    const hit = regex.findSlots(vm.gpa, prog, sobj.bytes(), init_pos.byte, slots, searchOpts(vm)) catch |e| return mapSearchError(e);
    if (!hit) {
        buf[0] = Value.nil();
        return 1;
    }

    const s = sobj.bytes();
    if (prog.group_count == 0) {
        buf[0] = try vm.heap.internValue(s[slots[0]..slots[1]]);
        return 1;
    }
    var g: usize = 1;
    while (g <= prog.group_count) : (g += 1) {
        const gs = slots[g * 2];
        const ge = slots[g * 2 + 1];
        if (gs == regex.unset_slot or ge == regex.unset_slot) {
            buf[g - 1] = Value.nil();
        } else {
            buf[g - 1] = try vm.heap.internValue(s[gs..ge]);
        }
    }
    return prog.group_count;
}

fn rMatch1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var buf: ResultBuf = undefined;
    _ = try matchCore(vmOf(ctx), args, false, &buf);
    return buf[0];
}
fn rMatchN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: ResultBuf = undefined;
    const n = try matchCore(vmOf(ctx), args, false, &buf);
    return copyOut(buf[0..n], out);
}
fn mMatch1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var buf: ResultBuf = undefined;
    _ = try matchCore(vmOf(ctx), args, true, &buf);
    return buf[0];
}
fn mMatchN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: ResultBuf = undefined;
    const n = try matchCore(vmOf(ctx), args, true, &buf);
    return copyOut(buf[0..n], out);
}

// ---------------------------------------------------------------------------
// matches iterator (serializable state table, keyframe-safe)
// ---------------------------------------------------------------------------

// State table fields:
//   [1] = Regex or pattern String
//   [2] = subject String
//   [3] = next_byte (int)
//   [4] = next_cp (int, 1-based)
//   [5] = prev_nonempty_end (int, -1 if none)
//   [6] = done (boolean)

fn matchesCore(vm: *Vm, args: []const Value, comptime require_re: bool, out: *[3]Value) interp.Error!usize {
    // Validate & compile up front (and noteUnicodeVersion if case-insensitive).
    const prog = try resolveProgram(vm, args, 0, require_re);
    prog.release();
    const sobj = try strObjArg(vm, args, 1);
    const init_pos = try resolveInitPos(vm, sobj, args, 2);

    const state = try vm.heap.newTable();
    try state.set(vm.gpa, Value.int(1), args[0]);
    try state.set(vm.gpa, Value.int(2), Value.heap(&sobj.header));
    try state.set(vm.gpa, Value.int(3), Value.int(@intCast(init_pos.byte)));
    try state.set(vm.gpa, Value.int(4), Value.int(init_pos.cp));
    try state.set(vm.gpa, Value.int(5), Value.int(-1));
    try state.set(vm.gpa, Value.int(6), Value.boolean(init_pos.out_of_range));

    out[0] = vm.libNative(.regex_matches_iter);
    out[1] = Value.heap(&state.header);
    out[2] = Value.nil();
    return 3;
}

fn rMatches1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var out: [3]Value = undefined;
    _ = try matchesCore(vmOf(ctx), args, false, &out);
    return out[0];
}
fn rMatchesN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: [3]Value = undefined;
    _ = try matchesCore(vmOf(ctx), args, false, &buf);
    return copyOut(&buf, out);
}
fn mMatches1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var out: [3]Value = undefined;
    _ = try matchesCore(vmOf(ctx), args, true, &out);
    return out[0];
}
fn mMatchesN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: [3]Value = undefined;
    _ = try matchesCore(vmOf(ctx), args, true, &buf);
    return copyOut(&buf, out);
}

fn matchesIter(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    if (args.len == 0 or !args[0].isHeap() or args[0].heapType() != .table) return Value.nil();
    const state = Table.fromHeader(args[0].asHeap());

    const done_v = state.get(Value.int(6));
    if (done_v.tag == .boolean and done_v.asBool()) return Value.nil();

    const pat_val = state.get(Value.int(1));
    const subj_val = state.get(Value.int(2));
    const next_byte_v = state.get(Value.int(3));
    const next_cp_v = state.get(Value.int(4));
    const prev_end_v = state.get(Value.int(5));

    if (!subj_val.isHeap() or subj_val.heapType() != .string) return Value.nil();
    if (next_byte_v.tag != .int or next_cp_v.tag != .int or prev_end_v.tag != .int) return Value.nil();

    const pat_arg = [_]Value{pat_val};
    const prog = try resolveProgram(vm, &pat_arg, 0, false);
    defer prog.release();
    const sobj = String.fromHeader(subj_val.asHeap());

    var ic = regex.IterCursor{
        .next_byte = @intCast(@max(0, next_byte_v.asInt())),
        .prev_nonempty_end = if (prev_end_v.asInt() < 0) std.math.maxInt(usize) else @intCast(prev_end_v.asInt()),
        .done = false,
    };
    const start_byte = ic.next_byte;
    const start_cp = next_cp_v.asInt();

    const num_slots = 2 * (@as(usize, prog.group_count) + 1);
    var slots_buf: [2 * (regex.Limits.max_captures + 1)]usize = undefined;
    const slots = slots_buf[0..num_slots];

    const hit = regex.findNext(vm.gpa, prog, sobj.bytes(), &ic, slots, searchOpts(vm)) catch |e| return mapSearchError(e);
    if (!hit) {
        try state.set(vm.gpa, Value.int(6), Value.boolean(true));
        return Value.nil();
    }

    var cur = CpCursor.init(sobj, start_byte, start_cp);
    const match_tbl = try buildMatchTable(vm, prog, sobj, slots, &cur);
    const next_cp = cur.cpAt(ic.next_byte);

    try state.set(vm.gpa, Value.int(3), Value.int(@intCast(ic.next_byte)));
    try state.set(vm.gpa, Value.int(4), Value.int(next_cp));
    try state.set(
        vm.gpa,
        Value.int(5),
        Value.int(if (ic.prev_nonempty_end == std.math.maxInt(usize)) -1 else @intCast(ic.prev_nonempty_end)),
    );
    try state.set(vm.gpa, Value.int(6), Value.boolean(ic.done));
    return match_tbl;
}

// ---------------------------------------------------------------------------
// replace (string template + resumable function activation)
// ---------------------------------------------------------------------------

/// Validate a replacement template up front (so invalid `$99`, unknown `$name`,
/// or malformed `$` fails loudly even when there are 0 matches).
fn validateReplTemplate(vm: *Vm, prog: *const regex.CompiledProgram, repl: []const u8) interp.Error!void {
    var i: usize = 0;
    while (i < repl.len) {
        if (repl[i] != '$') {
            i += 1;
            continue;
        }
        i += 1;
        if (i >= repl.len) {
            return raiseFmt(vm, "regex.replace: trailing '$' in replacement template", .{});
        }
        if (repl[i] == '$') {
            i += 1;
            continue;
        }
        if (repl[i] == '{') {
            const close = std.mem.indexOfScalarPos(u8, repl, i + 1, '}') orelse {
                return raiseFmt(vm, "regex.replace: unclosed '${{...}}' in replacement template", .{});
            };
            const inner = repl[i + 1 .. close];
            if (inner.len == 0) {
                return raiseFmt(vm, "regex.replace: empty '${{}}' in replacement template", .{});
            }
            if (inner[0] >= '0' and inner[0] <= '9') {
                const n = std.fmt.parseInt(usize, inner, 10) catch {
                    return raiseFmt(vm, "regex.replace: invalid group reference '${{{s}}}'", .{inner});
                };
                if (n > prog.group_count) {
                    return raiseFmt(vm, "regex.replace: group index {d} out of range (max {d})", .{ n, prog.group_count });
                }
            } else {
                if (prog.findGroupByName(inner) == null) {
                    return raiseFmt(vm, "regex.replace: unknown group name '{s}'", .{inner});
                }
            }
            i = close + 1;
        } else if (repl[i] >= '0' and repl[i] <= '9') {
            const start = i;
            while (i < repl.len and repl[i] >= '0' and repl[i] <= '9') i += 1;
            const n = std.fmt.parseInt(usize, repl[start..i], 10) catch {
                return raiseFmt(vm, "regex.replace: invalid group reference '${s}'", .{repl[start..i]});
            };
            if (n > prog.group_count) {
                return raiseFmt(vm, "regex.replace: group index {d} out of range (max {d})", .{ n, prog.group_count });
            }
        } else if ((repl[i] >= 'A' and repl[i] <= 'Z') or (repl[i] >= 'a' and repl[i] <= 'z') or repl[i] == '_') {
            const start = i;
            while (i < repl.len and regex.types.isAsciiWord(repl[i])) i += 1;
            const name = repl[start..i];
            if (prog.findGroupByName(name) == null) {
                return raiseFmt(vm, "regex.replace: unknown group name '{s}'", .{name});
            }
        } else {
            return raiseFmt(vm, "regex.replace: invalid escape '${c}' in replacement template", .{repl[i]});
        }
    }
}

/// Expand a pre-validated `$`-template into `out` using `slots`.
fn expandReplTemplate(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prog: *const regex.CompiledProgram,
    subject: []const u8,
    repl: []const u8,
    slots: []const usize,
) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < repl.len) {
        const next_dollar = std.mem.indexOfScalarPos(u8, repl, i, '$') orelse {
            try out.appendSlice(gpa, repl[i..]);
            return;
        };
        try out.appendSlice(gpa, repl[i..next_dollar]);
        i = next_dollar + 1;
        if (repl[i] == '$') {
            try out.append(gpa, '$');
            i += 1;
            continue;
        }
        var group_idx: usize = 0;
        if (repl[i] == '{') {
            const close = std.mem.indexOfScalarPos(u8, repl, i + 1, '}').?;
            const inner = repl[i + 1 .. close];
            if (inner[0] >= '0' and inner[0] <= '9') {
                group_idx = std.fmt.parseInt(usize, inner, 10) catch unreachable;
            } else {
                group_idx = prog.findGroupByName(inner).?;
            }
            i = close + 1;
        } else if (repl[i] >= '0' and repl[i] <= '9') {
            const start = i;
            while (i < repl.len and repl[i] >= '0' and repl[i] <= '9') i += 1;
            group_idx = std.fmt.parseInt(usize, repl[start..i], 10) catch unreachable;
        } else {
            const start = i;
            while (i < repl.len and regex.types.isAsciiWord(repl[i])) i += 1;
            group_idx = prog.findGroupByName(repl[start..i]).?;
        }
        const gs = slots[group_idx * 2];
        const ge = slots[group_idx * 2 + 1];
        if (gs != regex.unset_slot and ge != regex.unset_slot) {
            try out.appendSlice(gpa, subject[gs..ge]);
        }
    }
}

fn appendReplFnResult(vm: *Vm, out: *std.ArrayList(u8), matched_text: []const u8, answer: Value) interp.Error!void {
    switch (answer.tag) {
        .nil => try out.appendSlice(vm.gpa, matched_text),
        .boolean => {
            if (!answer.asBool()) {
                try out.appendSlice(vm.gpa, matched_text);
            } else {
                return raiseFmt(vm, "regex.replace: invalid replacement value (a boolean)", .{});
            }
        },
        .int => {
            var buf: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{answer.asInt()}) catch unreachable;
            try out.appendSlice(vm.gpa, s);
        },
        .float => {
            var buf: [io.float_text_max]u8 = undefined;
            try out.appendSlice(vm.gpa, io.formatFloat(&buf, answer.asFloat()));
        },
        .heap_ref => {
            if (answer.heapType() == .string) {
                try out.appendSlice(vm.gpa, String.fromHeader(answer.asHeap()).bytes());
            } else {
                return raiseFmt(vm, "regex.replace: invalid replacement value (a {s})", .{answer.typeName()});
            }
        },
        .row_view => return raiseFmt(vm, "regex.replace: invalid replacement value (a table)", .{}),
    }
}

/// Resumable state for function `regex.replace` / `re:replace` (7 integer words
/// stored alongside the `ByteBuf` in `native_act.Kind.regex_replace`'s 8 words).
const ReplaceState = struct {
    copy_byte: usize = 0,
    next_byte: usize = 0,
    next_cp: i64 = 1,
    prev_nonempty_end: i64 = -1,
    count: i64 = 0,
    limit: i64 = -1, // -1 = unlimited
    pending_end: i64 = -1,

    const word_count = 7;
    comptime {
        std.debug.assert(word_count <= native_act.max_words);
    }

    fn toWords(self: ReplaceState) [native_act.max_words]i64 {
        var w: [native_act.max_words]i64 = @splat(0);
        w[0] = @intCast(self.copy_byte);
        w[1] = @intCast(self.next_byte);
        w[2] = self.next_cp;
        w[3] = self.prev_nonempty_end;
        w[4] = self.count;
        w[5] = self.limit;
        w[6] = self.pending_end;
        return w;
    }

    fn fromWords(w: *const [native_act.max_words]i64) ReplaceState {
        return .{
            .copy_byte = @intCast(w[0]),
            .next_byte = @intCast(w[1]),
            .next_cp = w[2],
            .prev_nonempty_end = w[3],
            .count = w[4],
            .limit = w[5],
            .pending_end = w[6],
        };
    }

    fn store(self: ReplaceState, regs: RegWindow, at: usize) void {
        const w = self.toWords();
        for (w[0..word_count], at..) |x, r| regs.setInt(r, x);
    }

    fn load(regs: RegWindow, at: usize) ReplaceState {
        var w: [native_act.max_words]i64 = @splat(0);
        for (w[0..word_count], at..) |*x, r| x.* = regs.get(r).asInt();
        return fromWords(&w);
    }
};

/// Advance function-replacement loop from `st`. Returns a `Match` table `Value`
/// when `repl(match)` needs to be called, or `null` when done (tail appended).
fn replaceFnLoop(
    vm: *Vm,
    prog: *regex.CompiledProgram,
    sobj: *const String,
    out: *std.ArrayList(u8),
    st: *ReplaceState,
    answer: ?Value,
) interp.Error!?Value {
    const s = sobj.bytes();
    var cur = CpCursor.init(sobj, st.next_byte, st.next_cp);

    if (answer) |ans| {
        std.debug.assert(st.pending_end >= 0);
        const m_start = st.copy_byte;
        const m_end: usize = @intCast(st.pending_end);
        st.pending_end = -1;
        try appendReplFnResult(vm, out, s[m_start..m_end], ans);
        st.copy_byte = m_end;
        if (m_start == m_end) {
            st.prev_nonempty_end = -1;
            if (m_end >= s.len) {
                try out.appendSlice(vm.gpa, s[st.copy_byte..]);
                return null;
            }
            st.next_byte = m_end + regex.pikevm.utf8StepLen(s, m_end);
            st.next_cp = cur.cpAt(st.next_byte);
        } else {
            st.next_byte = m_end;
            st.next_cp = cur.cpAt(m_end);
            st.prev_nonempty_end = @intCast(m_end);
        }
    }

    const num_slots = 2 * (@as(usize, prog.group_count) + 1);
    var slots_buf: [2 * (regex.Limits.max_captures + 1)]usize = undefined;
    const slots = slots_buf[0..num_slots];

    if (st.limit < 0 or st.count < st.limit) {
        var ic = regex.IterCursor{
            .next_byte = st.next_byte,
            .prev_nonempty_end = if (st.prev_nonempty_end < 0) std.math.maxInt(usize) else @intCast(st.prev_nonempty_end),
            .done = false,
        };
        const hit = regex.findNext(vm.gpa, prog, s, &ic, slots, searchOpts(vm)) catch |e| return mapSearchError(e);
        if (hit) {
            const m_start = slots[0];
            const m_end = slots[1];
            try out.appendSlice(vm.gpa, s[st.copy_byte..m_start]);
            const match_tbl = try buildMatchTable(vm, prog, sobj, slots, &cur);
            st.copy_byte = m_start;
            st.next_byte = m_start;
            st.next_cp = cur.cpAt(m_start);
            st.count += 1;
            st.pending_end = @intCast(m_end);
            return match_tbl;
        }
    }

    try out.appendSlice(vm.gpa, s[st.copy_byte..]);
    return null;
}

fn replaceCore(vm: *Vm, args: []const Value, comptime require_re: bool, buf: *[2]Value) anyerror!usize {
    const prog = try resolveProgram(vm, args, 0, require_re);
    defer prog.release();
    const sobj = try strObjArg(vm, args, 1);
    if (args.len < 3) return vm.badArg(3, "string or function", null);
    const repl = args[2];
    const is_fn = repl.isHeap() and (repl.heapType() == .function or repl.heapType() == .native);
    const repl_str: ?[]const u8 = if (!is_fn) (interp.strBytes(repl) orelse return vm.badArg(3, "string or function", repl)) else null;

    var limit: i64 = -1;
    if (args.len >= 4 and !args[3].isNil()) {
        limit = try vm.optIntArg(args, 3, 0);
        if (limit < 0) return vm.badArgReason(4, "limit must be non-negative");
    }

    if (repl_str) |tmpl| {
        try validateReplTemplate(vm, prog, tmpl);
    }

    if (limit == 0) {
        buf[0] = Value.heap(&sobj.header);
        buf[1] = Value.int(0);
        return 2;
    }

    const s = sobj.bytes();

    if (is_fn) {
        // Check if there is at least one match before activating.
        var ic = regex.IterCursor.init(0);
        var slots_buf: [2]usize = undefined;
        const hit = regex.findNext(vm.gpa, prog, s, &ic, &slots_buf, searchOpts(vm)) catch |e| return mapSearchError(e);
        if (!hit) {
            buf[0] = Value.heap(&sobj.header);
            buf[1] = Value.int(0);
            return 2;
        }
        // Escalate into a resumable `regex_replace` activation from byte 0.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(vm.gpa);
        const bb = try vm.heap.newByteBuf(out);
        out = .empty;
        const st = ReplaceState{ .limit = limit };
        vm.act_seed = .{
            .kind = .regex_replace,
            .words = st.toWords(),
            .values = .{ Value.heap(&bb.header), Value.nil(), Value.nil() },
        };
        return error.ActivateNative;
    }

    // String template replacement in one linear pass.
    const tmpl = repl_str.?;
    const out = &vm.heap.str_scratch;
    out.clearRetainingCapacity();

    const num_slots = 2 * (@as(usize, prog.group_count) + 1);
    var slots_buf: [2 * (regex.Limits.max_captures + 1)]usize = undefined;
    const slots = slots_buf[0..num_slots];

    var ic = regex.IterCursor.init(0);
    var copy_byte: usize = 0;
    var count: i64 = 0;
    while (limit < 0 or count < limit) {
        const hit = regex.findNext(vm.gpa, prog, s, &ic, slots, searchOpts(vm)) catch |e| return mapSearchError(e);
        if (!hit) break;
        const m_start = slots[0];
        const m_end = slots[1];
        try out.appendSlice(vm.gpa, s[copy_byte..m_start]);
        try expandReplTemplate(vm.gpa, out, prog, s, tmpl, slots);
        copy_byte = m_end;
        count += 1;
    }
    try out.appendSlice(vm.gpa, s[copy_byte..]);

    buf[0] = try vm.heap.internValue(out.items);
    buf[1] = Value.int(count);
    return 2;
}

/// One step of `regex_replace`'s resumable activation (doc 96 §1.6 / doc 68 §7.4).
pub fn replaceStep(vm: *Vm, regs: RegWindow) interp.Error!native_act.Next {
    const at = native_act.wordReg(.regex_replace);
    const c = native_act.callReg(.regex_replace);
    var st: ReplaceState = undefined;
    var answer: ?Value = null;
    if (regs.get(at).isNil()) {
        const seed = vm.takeActSeed();
        std.debug.assert(seed.kind == .regex_replace);
        st = ReplaceState.fromWords(&seed.words);
        regs.set(at, seed.values[0]);
    } else {
        st = ReplaceState.load(regs, at + 1);
        answer = regs.get(c);
    }

    const bb = ByteBuf.fromHeader(regs.get(at).asHeap());
    const pat_arg = [_]Value{regs.get(0)};
    const prog = try resolveProgram(vm, &pat_arg, 0, false);
    defer prog.release();
    const sobj = String.fromHeader(regs.get(1).asHeap());
    const repl = regs.get(2);

    const match_opt = try replaceFnLoop(vm, prog, sobj, &bb.list, &st, answer);
    vm.heap.chargeByteBuf(bb);
    if (match_opt) |match_tbl| {
        st.store(regs, at + 1);
        regs.set(c, repl);
        regs.set(c + 1, match_tbl);
        return .call;
    }
    const result = try vm.heap.internValue(bb.bytes());
    regs.set(c, result);
    regs.setInt(c + 1, st.count);
    return .done;
}

/// Sync fallback when `regex.replace` with a function replacement is called from Zig (`Vm.callValue`).
pub fn replaceSync(vm: *Vm, seed: native_act.Seed, args: []const Value, results_out: []Value) interp.Error!usize {
    std.debug.assert(seed.kind == .regex_replace);
    var st = ReplaceState.fromWords(&seed.words);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.gpa);
    try out.appendSlice(vm.gpa, ByteBuf.fromHeader(seed.values[0].asHeap()).bytes());

    const pat_arg = [_]Value{args[0]};
    const prog = try resolveProgram(vm, &pat_arg, 0, false);
    defer prog.release();
    const sobj = String.fromHeader(args[1].asHeap());
    const repl = args[2];

    var answer: ?Value = null;
    while (try replaceFnLoop(vm, prog, sobj, &out, &st, answer)) |match_tbl| {
        var r: [1]Value = .{Value.nil()};
        const call_args = [_]Value{match_tbl};
        const n = try vm.callValue(repl, &call_args, r[0..1]);
        answer = if (n >= 1) r[0] else Value.nil();
    }
    const result: [2]Value = .{ try vm.heap.internValue(out.items), Value.int(st.count) };
    return copyOut(&result, results_out);
}

fn rReplace1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var buf: [2]Value = undefined;
    _ = try replaceCore(vmOf(ctx), args, false, &buf);
    return buf[0];
}
fn rReplaceN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: [2]Value = undefined;
    const n = try replaceCore(vmOf(ctx), args, false, &buf);
    return copyOut(buf[0..n], out);
}
fn mReplace1(ctx: *anyopaque, args: []const Value) anyerror!Value {
    var buf: [2]Value = undefined;
    _ = try replaceCore(vmOf(ctx), args, true, &buf);
    return buf[0];
}
fn mReplaceN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    var buf: [2]Value = undefined;
    const n = try replaceCore(vmOf(ctx), args, true, &buf);
    return copyOut(buf[0..n], out);
}

// ---------------------------------------------------------------------------
// split
// ---------------------------------------------------------------------------

fn splitImpl(vm: *Vm, args: []const Value, comptime require_re: bool) interp.Error!Value {
    const prog = try resolveProgram(vm, args, 0, require_re);
    defer prog.release();
    const sobj = try strObjArg(vm, args, 1);

    var limit: ?i64 = null;
    if (args.len >= 3 and !args[2].isNil()) {
        const l = try vm.optIntArg(args, 2, 1);
        if (l < 1) return vm.badArgReason(3, "limit must be a positive integer");
        limit = l;
    }

    const tbl = try vm.heap.newTable();
    const s = sobj.bytes();
    var out_idx: i64 = 1;
    var last_end: usize = 0;

    if (limit == null or limit.? > 1) {
        var ic = regex.IterCursor.init(0);
        var slots: [2]usize = undefined;
        while (limit == null or out_idx < limit.?) {
            const hit = regex.findNext(vm.gpa, prog, s, &ic, &slots, searchOpts(vm)) catch |e| return mapSearchError(e);
            if (!hit) break;
            try tbl.set(vm.gpa, Value.int(out_idx), try vm.heap.internValue(s[last_end..slots[0]]));
            out_idx += 1;
            last_end = slots[1];
        }
    }
    try tbl.set(vm.gpa, Value.int(out_idx), try vm.heap.internValue(s[last_end..]));
    return Value.heap(&tbl.header);
}

fn rSplit(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return splitImpl(vmOf(ctx), args, false);
}
fn mSplit(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return splitImpl(vmOf(ctx), args, true);
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

pub const natives = [_]function.BaseNative{
    // Top-level `regex.*` module functions
    .{ .name = "regex.compile", .module = "regex", .field = "compile", .func = &rCompile },
    .{ .name = "regex.escape", .module = "regex", .field = "escape", .func = &rEscape },
    .{ .name = "regex.is_regex", .module = "regex", .field = "is_regex", .func = &rIsRegex },
    .{ .name = "regex.is_match", .module = "regex", .field = "is_match", .func = &rIsMatch },
    .{ .name = "regex.find", .module = "regex", .field = "find", .func = &rFind },
    .{ .name = "regex.match", .module = "regex", .field = "match", .func = &rMatch1, .multi = &rMatchN },
    .{ .name = "regex.matches", .module = "regex", .field = "matches", .func = &rMatches1, .multi = &rMatchesN },
    .{ .name = "regex.replace", .module = "regex", .field = "replace", .func = &rReplace1, .multi = &rReplaceN },
    .{ .name = "regex.split", .module = "regex", .field = "split", .func = &rSplit },

    // `@regex` compiled-object methods (installed on `vm.regex_methods`)
    .{ .name = "regex:is_match", .module = methods_module, .field = "is_match", .func = &mIsMatch },
    .{ .name = "regex:find", .module = methods_module, .field = "find", .func = &mFind },
    .{ .name = "regex:match", .module = methods_module, .field = "match", .func = &mMatch1, .multi = &mMatchN },
    .{ .name = "regex:matches", .module = methods_module, .field = "matches", .func = &mMatches1, .multi = &mMatchesN },
    .{ .name = "regex:replace", .module = methods_module, .field = "replace", .func = &mReplace1, .multi = &mReplaceN },
    .{ .name = "regex:split", .module = methods_module, .field = "split", .func = &mSplit },
    .{ .name = "regex:pattern", .module = methods_module, .field = "pattern", .func = &mPattern },
    .{ .name = "regex:flags", .module = methods_module, .field = "flags", .func = &mFlags },
    .{ .name = "regex:group_count", .module = methods_module, .field = "group_count", .func = &mGroupCount },
    .{ .name = "regex:group_names", .module = methods_module, .field = "group_names", .func = &mGroupNames },

    // Hidden library natives (rebound by keyframeser, not user-visible globals)
    .{ .name = "@regex_matches_iter", .func = &matchesIter, .manual = true, .slot = .regex_matches_iter },
    .{ .name = "@regex_tostring", .func = &mToString, .manual = true, .slot = .regex_tostring },
};
